// SPDX-License-Identifier: GPL-2.0-or-later
package com.kernarium.andarium.ime;

import android.content.ClipData;
import android.content.ClipDescription;
import android.content.ClipboardManager;
import android.graphics.Color;
import android.inputmethodservice.InputMethodService;
import android.net.LocalServerSocket;
import android.net.LocalSocket;
import android.os.Build;
import android.os.Handler;
import android.os.Looper;
import android.os.PersistableBundle;
import android.os.SystemClock;
import android.text.InputType;
import android.util.DisplayMetrics;
import android.util.Log;
import android.view.KeyEvent;
import android.view.View;
import android.view.ViewGroup;
import android.view.inputmethod.EditorInfo;
import android.view.inputmethod.InputConnection;
import android.widget.FrameLayout;

import org.json.JSONException;
import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.BufferedWriter;
import java.io.IOException;
import java.io.InputStreamReader;
import java.io.OutputStreamWriter;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.LinkedBlockingQueue;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Bridge IME that delegates on-screen text entry to the iOS host keyboard in Andarium.
 *
 * Uses two abstract Unix domain sockets reachable from the host over Andarium's built-in ADB vsock
 * channel without extra Android permissions or SELinux changes:
 *   - localabstract:andarium_ime_events (Android -> iOS, newline-delimited JSON)
 *   - localabstract:andarium_ime_cmd    (iOS -> Android, newline-delimited JSON)
 */
public final class AndariumImeService extends InputMethodService {
    private static final String TAG = "AndariumIme";
    private static final String EVENTS_SOCKET = "andarium_ime_events";
    private static final String COMMAND_SOCKET = "andarium_ime_cmd";
    private static final int PROTOCOL_VERSION = 1;
    private static final int CONTEXT_CHARS = 64;
    private static final int MAX_CLIPBOARD_CHARS = 65536;
    private static final long CLIPBOARD_ECHO_WINDOW_MS = 3000L;

    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final AtomicBoolean running = new AtomicBoolean(false);
    private final Object eventClientLock = new Object();

    private volatile LocalServerSocket eventsServer;
    private volatile LocalServerSocket commandServer;
    private LocalSocket activeEventClient;
    private Thread activeEventWriterThread;
    private volatile LinkedBlockingQueue<String> activeEventQueue;
    private volatile LocalSocket activeCommandClient;

    private Thread eventServerThread;
    private Thread commandServerThread;

    private View spacerView;
    private int spacerHeightPx = 0;

    private boolean inputViewActive = false;
    private int inputSeq = 0;
    private EditorInfo currentEditorInfo;
    private volatile String lastShowPayload;

    private ClipboardManager clipboardManager;
    private ClipboardManager.OnPrimaryClipChangedListener clipboardListener;
    private String lastHostClipboard;
    private long lastHostClipboardAtMs = 0L;

    @Override
    public void onCreate() {
        super.onCreate();
        running.set(true);
        startServers();
        startClipboardObserver();
    }

    @Override
    public void onDestroy() {
        running.set(false);
        stopClipboardObserver();
        stopServers();
        super.onDestroy();
    }

    @Override
    public boolean onEvaluateFullscreenMode() {
        return false;
    }

    @Override
    public View onCreateInputView() {
        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.TRANSPARENT);
        View spacer = new View(this);
        spacer.setBackgroundColor(Color.TRANSPARENT);
        spacer.setClickable(false);
        spacer.setFocusable(false);
        spacer.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
        FrameLayout.LayoutParams params = new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                spacerHeightPx
        );
        root.addView(spacer, params);
        this.spacerView = spacer;
        return root;
    }

    @Override
    public void onComputeInsets(Insets outInsets) {
        super.onComputeInsets(outInsets);
        outInsets.contentTopInsets = 0;
        outInsets.visibleTopInsets = 0;
        outInsets.touchableInsets = Insets.TOUCHABLE_INSETS_REGION;
        outInsets.touchableRegion.setEmpty();
    }

    @Override
    public void onStartInputView(EditorInfo info, boolean restarting) {
        super.onStartInputView(info, restarting);
        currentEditorInfo = info;
        inputViewActive = true;
        inputSeq += 1;
        String payload = buildShowEvent(info, inputSeq);
        lastShowPayload = payload;
        enqueueEvent(payload);
    }

    @Override
    public void onFinishInputView(boolean finishingInput) {
        super.onFinishInputView(finishingInput);
        if (inputViewActive) {
            inputViewActive = false;
            lastShowPayload = null;
            inputSeq += 1;
            enqueueEvent(buildHideEvent(inputSeq));
        }
    }

    @Override
    public void onWindowHidden() {
        super.onWindowHidden();
        if (inputViewActive) {
            inputViewActive = false;
            lastShowPayload = null;
            inputSeq += 1;
            enqueueEvent(buildHideEvent(inputSeq));
        }
    }

    @Override
    public void onUpdateSelection(
            int oldSelStart, int oldSelEnd,
            int newSelStart, int newSelEnd,
            int candidatesStart, int candidatesEnd) {
        super.onUpdateSelection(oldSelStart, oldSelEnd, newSelStart, newSelEnd, candidatesStart, candidatesEnd);
        if (!inputViewActive) {
            return;
        }
        EditorInfo info = currentEditorInfo;
        boolean sensitive = isSensitiveInput(info);
        InputConnection ic = getCurrentInputConnection();
        String before = "";
        String after = "";
        if (!sensitive && ic != null) {
            CharSequence b = ic.getTextBeforeCursor(CONTEXT_CHARS, 0);
            CharSequence a = ic.getTextAfterCursor(CONTEXT_CHARS, 0);
            before = b != null ? b.toString() : "";
            after = a != null ? a.toString() : "";
        }
        try {
            JSONObject obj = new JSONObject();
            obj.put("type", "selection");
            obj.put("seq", inputSeq);
            obj.put("selStart", newSelStart);
            obj.put("selEnd", newSelEnd);
            obj.put("textBefore", before);
            obj.put("textAfter", after);
            enqueueEvent(obj.toString());
        } catch (JSONException ignored) {
        }
    }

    private String buildShowEvent(EditorInfo info, int seq) {
        int inputType = info != null ? info.inputType : InputType.TYPE_CLASS_TEXT;
        int imeOptions = info != null ? info.imeOptions : EditorInfo.IME_ACTION_NONE;
        String pkg = info != null && info.packageName != null ? info.packageName : "";
        int selStart = info != null ? info.initialSelStart : 0;
        int selEnd = info != null ? info.initialSelEnd : 0;
        boolean sensitive = isSensitiveInput(info);
        String before = "";
        String after = "";
        InputConnection ic = getCurrentInputConnection();
        if (!sensitive && ic != null) {
            CharSequence b = ic.getTextBeforeCursor(CONTEXT_CHARS, 0);
            CharSequence a = ic.getTextAfterCursor(CONTEXT_CHARS, 0);
            before = b != null ? b.toString() : "";
            after = a != null ? a.toString() : "";
        }
        try {
            JSONObject obj = new JSONObject();
            obj.put("type", "show");
            obj.put("seq", seq);
            obj.put("inputType", inputType);
            obj.put("imeOptions", imeOptions);
            obj.put("packageName", pkg);
            obj.put("selStart", selStart);
            obj.put("selEnd", selEnd);
            obj.put("textBefore", before);
            obj.put("textAfter", after);
            return obj.toString();
        } catch (JSONException e) {
            return "{\"type\":\"show\",\"seq\":" + seq + "}";
        }
    }

    private String buildHideEvent(int seq) {
        return "{\"type\":\"hide\",\"seq\":" + seq + "}";
    }

    private static boolean isSensitiveInput(EditorInfo info) {
        if (info == null) {
            return false;
        }
        int cls = info.inputType & InputType.TYPE_MASK_CLASS;
        int variation = info.inputType & InputType.TYPE_MASK_VARIATION;
        if (cls == InputType.TYPE_CLASS_TEXT) {
            return variation == InputType.TYPE_TEXT_VARIATION_PASSWORD
                    || variation == InputType.TYPE_TEXT_VARIATION_WEB_PASSWORD
                    || variation == InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD;
        }
        if (cls == InputType.TYPE_CLASS_NUMBER) {
            return variation == InputType.TYPE_NUMBER_VARIATION_PASSWORD;
        }
        return false;
    }

    private void enqueueEvent(String jsonLine) {
        if (jsonLine == null) {
            return;
        }
        LinkedBlockingQueue<String> queue = activeEventQueue;
        if (queue == null) {
            return;
        }
        while (!queue.offer(jsonLine)) {
            queue.poll();
        }
    }

    private void setSpacerHeight(int requestedPx) {
        DisplayMetrics dm = getResources().getDisplayMetrics();
        int maxPx = dm != null && dm.heightPixels > 0 ? (dm.heightPixels * 70) / 100 : 2000;
        int clamped = Math.max(0, Math.min(requestedPx, maxPx));
        if (spacerHeightPx == clamped) {
            return;
        }
        spacerHeightPx = clamped;
        if (spacerView != null) {
            ViewGroup.LayoutParams lp = spacerView.getLayoutParams();
            if (lp != null) {
                lp.height = clamped;
                spacerView.setLayoutParams(lp);
            }
            spacerView.requestLayout();
        }
    }

    private void handleCommand(JSONObject cmd) {
        String type = cmd.optString("type", "");
        InputConnection ic = getCurrentInputConnection();
        switch (type) {
            case "composing": {
                if (ic == null) return;
                String text = cmd.optString("text", "");
                int cursor = cmd.optInt("cursor", 1);
                ic.setComposingText(text, cursor);
                break;
            }
            case "commit": {
                if (ic == null) return;
                String text = cmd.optString("text", "");
                ic.commitText(text, 1);
                break;
            }
            case "finishComposing": {
                if (ic == null) return;
                ic.finishComposingText();
                break;
            }
            case "delete": {
                if (ic == null) return;
                int before = Math.max(0, cmd.optInt("before", 1));
                int after = Math.max(0, cmd.optInt("after", 0));
                if (before == 1 && after == 0) {
                    CharSequence selected = ic.getSelectedText(0);
                    if (selected != null && selected.length() > 0) {
                        ic.commitText("", 1);
                        return;
                    }
                    boolean rawMode = currentEditorInfo != null
                            && currentEditorInfo.inputType == InputType.TYPE_NULL;
                    CharSequence prev = rawMode ? null : ic.getTextBeforeCursor(1, 0);
                    if (rawMode || prev == null || prev.length() == 0) {
                        sendDownUpKeyEvents(KeyEvent.KEYCODE_DEL);
                    } else {
                        ic.deleteSurroundingTextInCodePoints(1, 0);
                    }
                } else {
                    ic.deleteSurroundingText(before, after);
                }
                break;
            }
            case "replace": {
                if (ic == null) return;
                int before = Math.max(0, cmd.optInt("before", 0));
                int after = Math.max(0, cmd.optInt("after", 0));
                String text = cmd.optString("text", "");
                ic.beginBatchEdit();
                try {
                    if (before > 0 || after > 0) {
                        ic.deleteSurroundingText(before, after);
                    }
                    ic.commitText(text, 1);
                } finally {
                    ic.endBatchEdit();
                }
                break;
            }
            case "action": {
                if (ic == null) return;
                int action = cmd.optInt("imeAction", EditorInfo.IME_ACTION_UNSPECIFIED);
                EditorInfo info = currentEditorInfo;
                boolean multiline = info != null
                        && (info.inputType & InputType.TYPE_MASK_CLASS) == InputType.TYPE_CLASS_TEXT
                        && (info.inputType & InputType.TYPE_TEXT_FLAG_MULTI_LINE) != 0;
                boolean noEnterAction = info != null
                        && (info.imeOptions & EditorInfo.IME_FLAG_NO_ENTER_ACTION) != 0;
                if (multiline && (noEnterAction
                        || action == EditorInfo.IME_ACTION_NONE
                        || action == EditorInfo.IME_ACTION_UNSPECIFIED)) {
                    ic.commitText("\n", 1);
                    return;
                }
                if (action != EditorInfo.IME_ACTION_NONE
                        && action != EditorInfo.IME_ACTION_UNSPECIFIED) {
                    if (ic.performEditorAction(action)) {
                        return;
                    }
                }
                if (!sendDefaultEditorAction(true)) {
                    sendDownUpKeyEvents(KeyEvent.KEYCODE_ENTER);
                }
                break;
            }
            case "key": {
                int keyCode = cmd.optInt("keyCode", 0);
                if (keyCode > 0) {
                    sendDownUpKeyEvents(keyCode);
                }
                break;
            }
            case "moveCursor": {
                int delta = cmd.optInt("delta", 0);
                int steps = Math.min(Math.abs(delta), 64);
                int keyCode = delta < 0 ? KeyEvent.KEYCODE_DPAD_LEFT : KeyEvent.KEYCODE_DPAD_RIGHT;
                for (int i = 0; i < steps; i++) {
                    sendDownUpKeyEvents(keyCode);
                }
                break;
            }
            case "height": {
                setSpacerHeight(cmd.optInt("px", 0));
                break;
            }
            case "hide": {
                setSpacerHeight(0);
                requestHideSelf(0);
                break;
            }
            case "clipboard": {
                String text = cmd.optString("text", "");
                if (!text.isEmpty() && clipboardManager != null) {
                    lastHostClipboard = text;
                    lastHostClipboardAtMs = SystemClock.uptimeMillis();
                    clipboardManager.setPrimaryClip(ClipData.newPlainText("Andarium", text));
                }
                break;
            }
            case "ping":
            default:
                break;
        }
    }

    private void startClipboardObserver() {
        try {
            clipboardManager = (ClipboardManager) getSystemService(CLIPBOARD_SERVICE);
            if (clipboardManager == null) {
                return;
            }
            clipboardListener = () -> {
                try {
                    ClipData clip = clipboardManager.getPrimaryClip();
                    if (clip == null || clip.getItemCount() == 0) {
                        return;
                    }
                    ClipDescription desc = clip.getDescription();
                    if (desc != null && Build.VERSION.SDK_INT >= 33) {
                        PersistableBundle extras = desc.getExtras();
                        if (extras != null && extras.getBoolean(ClipDescription.EXTRA_IS_SENSITIVE, false)) {
                            return;
                        }
                    }
                    CharSequence cs = clip.getItemAt(0).coerceToText(AndariumImeService.this);
                    if (cs == null || cs.length() == 0 || cs.length() > MAX_CLIPBOARD_CHARS) {
                        return;
                    }
                    String text = cs.toString();
                    long now = SystemClock.uptimeMillis();
                    if (text.equals(lastHostClipboard) && (now - lastHostClipboardAtMs) < CLIPBOARD_ECHO_WINDOW_MS) {
                        return;
                    }
                    JSONObject obj = new JSONObject();
                    obj.put("type", "clipboard");
                    obj.put("text", text);
                    enqueueEvent(obj.toString());
                } catch (Throwable t) {
                    Log.w(TAG, "clipboard read skipped: " + t.getMessage());
                }
            };
            clipboardManager.addPrimaryClipChangedListener(clipboardListener);
        } catch (Throwable t) {
            Log.w(TAG, "clipboard observer unavailable: " + t.getMessage());
        }
    }

    private void stopClipboardObserver() {
        if (clipboardManager != null && clipboardListener != null) {
            try {
                clipboardManager.removePrimaryClipChangedListener(clipboardListener);
            } catch (Throwable ignored) {
            }
        }
        clipboardListener = null;
        clipboardManager = null;
    }

    private void startServers() {
        eventServerThread = new Thread(this::runEventServer, "andarium-ime-events");
        eventServerThread.setDaemon(true);
        eventServerThread.start();

        commandServerThread = new Thread(this::runCommandServer, "andarium-ime-cmd");
        commandServerThread.setDaemon(true);
        commandServerThread.start();
    }

    private void stopServers() {
        LocalSocket eventClient;
        Thread eventWriter;
        synchronized (eventClientLock) {
            eventClient = activeEventClient;
            eventWriter = activeEventWriterThread;
            activeEventClient = null;
            activeEventWriterThread = null;
            activeEventQueue = null;
        }
        if (eventWriter != null) {
            eventWriter.interrupt();
        }
        closeQuietly(eventClient);
        closeQuietly(activeCommandClient);
        closeQuietly(eventsServer);
        closeQuietly(commandServer);
        activeCommandClient = null;
        eventsServer = null;
        commandServer = null;
        if (eventServerThread != null) {
            eventServerThread.interrupt();
        }
        if (commandServerThread != null) {
            commandServerThread.interrupt();
        }
    }

    private void runEventServer() {
        try {
            LocalServerSocket server = new LocalServerSocket(EVENTS_SOCKET);
            eventsServer = server;
            while (running.get()) {
                LocalSocket client = server.accept();
                LinkedBlockingQueue<String> clientQueue = new LinkedBlockingQueue<>(128);
                Thread writerThread = new Thread(
                        () -> runEventClient(client, clientQueue),
                        "andarium-ime-events-writer");
                writerThread.setDaemon(true);
                LocalSocket previousClient;
                Thread previousWriter;
                synchronized (eventClientLock) {
                    if (!running.get()) {
                        closeQuietly(client);
                        break;
                    }
                    previousClient = activeEventClient;
                    previousWriter = activeEventWriterThread;
                    activeEventClient = client;
                    activeEventWriterThread = writerThread;
                    activeEventQueue = clientQueue;
                }
                if (previousWriter != null) {
                    previousWriter.interrupt();
                }
                closeQuietly(previousClient);
                writerThread.start();
            }
        } catch (IOException e) {
            if (running.get()) {
                Log.e(TAG, "event server stopped: " + e.getMessage());
            }
        }
    }

    private void runEventClient(LocalSocket client, LinkedBlockingQueue<String> clientQueue) {
        try (BufferedWriter writer = new BufferedWriter(
                new OutputStreamWriter(client.getOutputStream(), StandardCharsets.UTF_8))) {
            writer.write("{\"type\":\"ready\",\"version\":" + PROTOCOL_VERSION + "}\n");
            String initialShow = lastShowPayload;
            if (initialShow != null) {
                writer.write(initialShow);
                writer.write('\n');
            }
            writer.flush();
            while (running.get() && isActiveEventClient(client)) {
                String line = clientQueue.take();
                if (!running.get() || !isActiveEventClient(client)) {
                    break;
                }
                if (initialShow != null) {
                    boolean duplicate = initialShow.equals(line);
                    initialShow = null;
                    if (duplicate) {
                        continue;
                    }
                }
                writer.write(line);
                writer.write('\n');
                writer.flush();
            }
        } catch (IOException | InterruptedException ignored) {
        } finally {
            closeQuietly(client);
            synchronized (eventClientLock) {
                if (activeEventClient == client) {
                    activeEventClient = null;
                    activeEventWriterThread = null;
                    activeEventQueue = null;
                }
            }
        }
    }

    private boolean isActiveEventClient(LocalSocket client) {
        synchronized (eventClientLock) {
            return activeEventClient == client;
        }
    }

    private void runCommandServer() {
        try {
            LocalServerSocket server = new LocalServerSocket(COMMAND_SOCKET);
            commandServer = server;
            while (running.get()) {
                LocalSocket client = server.accept();
                closeQuietly(activeCommandClient);
                activeCommandClient = client;
                try (BufferedReader reader = new BufferedReader(
                        new InputStreamReader(client.getInputStream(), StandardCharsets.UTF_8))) {
                    String line;
                    while (running.get() && activeCommandClient == client && (line = reader.readLine()) != null) {
                        if (line.isEmpty()) {
                            continue;
                        }
                        try {
                            final JSONObject cmd = new JSONObject(line);
                            mainHandler.post(() -> handleCommand(cmd));
                        } catch (JSONException e) {
                            Log.w(TAG, "malformed command: " + e.getMessage());
                        }
                    }
                } catch (IOException ignored) {
                } finally {
                    closeQuietly(client);
                    if (activeCommandClient == client) {
                        activeCommandClient = null;
                    }
                    mainHandler.post(() -> setSpacerHeight(0));
                }
            }
        } catch (IOException e) {
            if (running.get()) {
                Log.e(TAG, "command server stopped: " + e.getMessage());
            }
        }
    }

    private static void closeQuietly(LocalSocket socket) {
        if (socket != null) {
            try {
                socket.close();
            } catch (IOException ignored) {
            }
        }
    }

    private static void closeQuietly(LocalServerSocket socket) {
        if (socket != null) {
            try {
                socket.close();
            } catch (IOException ignored) {
            }
        }
    }
}
