// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CoreGraphics
import Foundation
import Observation
import UIKit

/// Manages the lifecycle, APK provisioning, and dual-stream ADB bridge to the
/// Android IME (`com.kernarium.andarium.ime`) so Android text inputs use the
/// native iOS keyboard and share the clipboard.
@Observable
final class IosKeyboardBridge {
    private(set) var status: IosKeyboardStatus = .off {
        didSet {
            if status != oldValue {
                statusDidChange?(status)
            }
        }
    }
    /// True while Android's bridge IME has an active editor and wants the iOS keyboard shown.
    private(set) var isKeyboardRequested = false
    private(set) var activeSeq = 0
    private(set) var activeTraits = IosKeyboardInputTraits()
    private(set) var activeContext = EditorContext()

    struct EditorContext: Equatable {
        var seq: Int = 0
        var textBefore: String = ""
        var textAfter: String = ""
        var selStart: Int = 0
        var selEnd: Int = 0
    }

    /// Invoked whenever `isKeyboardRequested` changes so the model can update `guestHasKeys`.
    @ObservationIgnored var activeDidChange: ((Bool) -> Void)?
    /// Invoked whenever `status` changes so the model can mirror it to Settings.
    @ObservationIgnored var statusDidChange: ((IosKeyboardStatus) -> Void)?
    /// Provides the current guest display view and framebuffer pixel size for keyboard height sync.
    @ObservationIgnored var guestDisplayMetrics: (() -> (viewFrame: CGRect, pixelSize: CGSize)?)?
    /// Provides the current boot's ADB identity and guest run clock.
    @ObservationIgnored var adbContext: (() -> (identity: AdbKeyStore.Identity, clock: GuestRunClock)?)?

    @ObservationIgnored private var enabled = false
    @ObservationIgnored private var running = false
    @ObservationIgnored private var booted = false
    @ObservationIgnored private var foreground = false
    @ObservationIgnored private var overlayBlocking = false

    @ObservationIgnored private var previousAndroidIme: String?
    @ObservationIgnored private var provisionedBootGeneration = 0
    @ObservationIgnored private var bootGeneration = 0
    @ObservationIgnored private var setupTask: Task<Void, Never>?
    @ObservationIgnored private var worker: IosKeyboardStreamWorker?
    @ObservationIgnored private var lastSentHeightPx = -1

    /// Updates all runtime conditions at once; starts, stops, or tears down the bridge accordingly.
    func update(
        enabled: Bool,
        running: Bool,
        booted: Bool,
        foreground: Bool,
        overlayBlocking: Bool
    ) {
        let wasEnabled = self.enabled
        let wasBooted = self.booted
        let wasRunning = self.running

        self.enabled = enabled
        self.running = running
        self.booted = booted
        self.foreground = foreground
        self.overlayBlocking = overlayBlocking

        if !running || (!booted && wasBooted) {
            bootGeneration += 1
            tearDownWorker()
            setupTask?.cancel()
            setupTask = nil
            setKeyboardRequested(false)
            lastSentHeightPx = -1
            status = enabled ? .waitingForBoot : .off
            return
        }

        if !enabled {
            tearDownWorker()
            setupTask?.cancel()
            setupTask = nil
            setKeyboardRequested(false)
            lastSentHeightPx = -1
            status = .off
            if wasEnabled && wasRunning && booted {
                restorePreviousImeAsync()
            }
            return
        }

        if !booted {
            status = .waitingForBoot
            return
        }

        if !foreground || overlayBlocking {
            if isKeyboardRequested {
                send(.height(px: 0))
                setKeyboardRequested(false)
            }
            if !foreground {
                tearDownWorker()
            }
            return
        }

        // Enabled, running, booted, foreground, and no overlay blocking.
        if provisionedBootGeneration != bootGeneration {
            startProvisionAndConnect()
        } else if worker == nil {
            startWorker()
        }
    }

    /// Called when an overlay (Settings, SMS bar, sheet, alert) opens over Android.
    func dismissForOverlay() {
        guard isKeyboardRequested else { return }
        send(.height(px: 0))
        send(.hide)
        setKeyboardRequested(false)
    }

    /// Called when the user taps Dismiss on the iOS keyboard accessory bar or hides the keyboard.
    func userDismissedKeyboard() {
        lastSentHeightPx = 0
        send(.height(px: 0))
        send(.hide)
        setKeyboardRequested(false)
    }

    /// Sends a command to the Android bridge IME.
    func send(_ command: IosKeyboardCommand) {
        worker?.enqueue(command)
    }

    /// Reports the current iOS keyboard frame (in screen/window coordinates) to sync Android insets.
    func updateKeyboardFrame(_ keyboardFrame: CGRect) {
        guard isKeyboardRequested, let metrics = guestDisplayMetrics?() else {
            if lastSentHeightPx != 0 {
                lastSentHeightPx = 0
                send(.height(px: 0))
            }
            return
        }
        let px = IosKeyboardGeometry.guestKeyboardHeightPixels(
            keyboardFrame: keyboardFrame,
            guestViewFrame: metrics.viewFrame,
            guestPixelSize: metrics.pixelSize
        )
        guard px != lastSentHeightPx else { return }
        lastSentHeightPx = px
        send(.height(px: px))
    }

    private func setKeyboardRequested(_ requested: Bool) {
        guard isKeyboardRequested != requested else { return }
        isKeyboardRequested = requested
        activeDidChange?(requested)
    }

    private func startProvisionAndConnect() {
        guard setupTask == nil else { return }
        guard let ctx = adbContext?() else {
            status = .failed("ADB key unavailable")
            return
        }
        guard let apkURL = Bundle.main.url(forResource: "AndariumIme", withExtension: "apk") else {
            status = .failed("IME helper APK not bundled")
            return
        }
        let generation = bootGeneration
        status = .installing
        let identity = ctx.identity
        let clock = ctx.clock

        setupTask = Task { [weak self] in
            defer {
                Task { @MainActor [weak self] in
                    if self?.bootGeneration == generation {
                        self?.setupTask = nil
                    }
                }
            }
            do {
                let savedPrevious = try await Self.provisionIme(
                    apkURL: apkURL,
                    identity: identity,
                    clock: clock
                )
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.bootGeneration == generation else { return }
                    if let savedPrevious {
                        self.previousAndroidIme = savedPrevious
                    }
                    self.provisionedBootGeneration = generation
                    if self.enabled && self.running && self.booted && self.foreground {
                        self.startWorker()
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                print("Andarium: iOS keyboard IME setup failed: \(error)")
                await MainActor.run { [weak self] in
                    guard let self, self.bootGeneration == generation else { return }
                    self.status = .failed(error.localizedDescription)
                }
            }
        }
    }

    private func startWorker() {
        guard worker == nil, let ctx = adbContext?() else { return }
        status = .connecting
        let newWorker = IosKeyboardStreamWorker(
            identity: ctx.identity,
            clock: ctx.clock,
            onEvent: { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleEvent(event)
                }
            },
            onConnectedChanged: { [weak self] connected in
                Task { @MainActor [weak self] in
                    guard let self, self.enabled, self.running, self.booted else { return }
                    self.status = connected ? .ready : .connecting
                    if !connected {
                        self.setKeyboardRequested(false)
                    }
                }
            }
        )
        worker = newWorker
        newWorker.start()
    }

    private func tearDownWorker() {
        worker?.stop()
        worker = nil
    }

    private func handleEvent(_ event: IosKeyboardEvent) {
        switch event {
        case .ready:
            status = .ready
        case .show(let payload):
            guard enabled, running, booted, foreground, !overlayBlocking else {
                send(.hide)
                return
            }
            activeSeq = payload.seq
            activeTraits = payload.traits
            activeContext = EditorContext(
                seq: payload.seq,
                textBefore: payload.textBefore,
                textAfter: payload.textAfter,
                selStart: payload.selStart,
                selEnd: payload.selEnd
            )
            lastSentHeightPx = -1
            setKeyboardRequested(true)
        case .hide(let seq):
            if seq >= activeSeq {
                activeSeq = seq
                lastSentHeightPx = 0
                setKeyboardRequested(false)
            }
        case .selection(let payload):
            guard payload.seq == activeSeq else { return }
            activeContext = EditorContext(
                seq: payload.seq,
                textBefore: payload.textBefore,
                textAfter: payload.textAfter,
                selStart: payload.selStart,
                selEnd: payload.selEnd
            )
        case .clipboard(let text):
            // Writing to UIPasteboard.general never shows an iOS permission prompt.
            // Run on PasteboardWorker so synchronous pasted XPC cannot stall the main thread.
            PasteboardWorker.queue.async {
                UIPasteboard.general.string = text
            }
        }
    }

    private func restorePreviousImeAsync() {
        guard let ctx = adbContext?() else { return }
        let preferred = previousAndroidIme
        Task {
            _ = try? await AdbOperationRunner.run(
                identity: ctx.identity,
                clock: ctx.clock,
                connectLimit: .seconds(10)
            ) { session in
                try session.run { connection in
                    session.watchdog.arm(idle: .seconds(15), overall: .seconds(20))
                    var target = preferred
                    if target == nil || target?.hasPrefix(IosKeyboardProtocol.packageName + "/") == true {
                        let list = try connection.runShell(IosKeyboardProtocol.listImesCommand)
                        target = IosKeyboardProtocol.pickFallbackIme(from: list.text)
                            ?? IosKeyboardProtocol.fallbackImeId
                    }
                    if let target {
                        _ = try connection.runShell(IosKeyboardProtocol.selectImeCommand(id: target))
                    }
                }
            }
        }
    }

    /// Installs (or upgrades) `AndariumIme.apk` if needed, remembers the previous default IME,
    /// and enables/activates `com.kernarium.andarium.ime/.AndariumImeService`.
    private nonisolated static func provisionIme(
        apkURL: URL,
        identity: AdbKeyStore.Identity,
        clock: GuestRunClock
    ) async throws -> String? {
        let apkData = try Data(contentsOf: apkURL)
        return try await AdbOperationRunner.run(
            identity: identity,
            clock: clock,
            connectLimit: .seconds(30)
        ) { session in
            try session.run { connection in
                session.watchdog.arm(idle: .seconds(30), overall: .seconds(90))
                let currentDefault = try? connection.runShell(IosKeyboardProtocol.getDefaultImeCommand)
                let parsedDefault = currentDefault.flatMap { IosKeyboardProtocol.parseDefaultIme(from: $0.text) }
                let savedPrevious: String? = if let parsedDefault,
                    !parsedDefault.hasPrefix(IosKeyboardProtocol.packageName + "/") {
                    parsedDefault
                } else {
                    nil
                }

                let versionOut = (try? connection.runShell(IosKeyboardProtocol.checkVersionCommand))?.text ?? ""
                let installedVersion = IosKeyboardProtocol.installedVersionCode(from: versionOut)
                if installedVersion != IosKeyboardProtocol.bundledVersionCode {
                    let result = try streamInstallApk(apkData, on: connection)
                    if !result.contains("Success") {
                        // Signature mismatch across rebuilds: uninstall helper (no user data) and retry once.
                        if result.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") {
                            _ = try? connection.runShell(IosKeyboardProtocol.uninstallCommand)
                            let retry = try streamInstallApk(apkData, on: connection)
                            guard retry.contains("Success") else {
                                throw NSError(
                                    domain: "AndariumIme",
                                    code: 1,
                                    userInfo: [NSLocalizedDescriptionKey: retry.trimmingCharacters(in: .whitespacesAndNewlines)]
                                )
                            }
                        } else {
                            throw NSError(
                                domain: "AndariumIme",
                                code: 1,
                                userInfo: [NSLocalizedDescriptionKey: result.trimmingCharacters(in: .whitespacesAndNewlines)]
                            )
                        }
                    }
                }

                let enableResult = try connection.runShell(IosKeyboardProtocol.enableAndSelectCommand)
                if enableResult.exitCode != 0 {
                    // Retry once after a short delay in case InputMethodManagerService just scanned the new APK.
                    session.watchdog.sleep(1.0)
                    let retryResult = try connection.runShell(IosKeyboardProtocol.enableAndSelectCommand)
                    if retryResult.exitCode != 0 {
                        let detail = retryResult.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        throw NSError(
                            domain: "AndariumIme",
                            code: 2,
                            userInfo: [NSLocalizedDescriptionKey: detail.isEmpty ? "ime enable/set failed" : detail]
                        )
                    }
                }
                return savedPrevious
            }
        }
    }

    private nonisolated static func streamInstallApk(_ data: Data, on connection: AdbConnection) throws -> String {
        let stream = try connection.open(
            PackageInstallCommand.service(size: data.count),
            outputLimit: PackageInstallCommand.replyBudgetBytes
        )
        let chunkSize = 64 * 1024
        var offset = 0
        do {
            while offset < data.count {
                let end = min(offset + chunkSize, data.count)
                try stream.write(data[offset..<end])
                offset = end
            }
        } catch AdbError.streamClosed {
            // Package manager responded early; read reply below.
        }
        let reply = try stream.readToEnd(limit: PackageInstallCommand.replyBudgetBytes)
        return String(decoding: reply, as: UTF8.self)
    }
}

/// Runs two dedicated, deadlock-free ADB `localabstract:` streams in the background:
/// one reads JSON events from Android IME, the other writes JSON commands from iOS.
private nonisolated final class IosKeyboardStreamWorker: @unchecked Sendable {
    private let identity: AdbKeyStore.Identity
    private let clock: GuestRunClock
    private let onEvent: @Sendable (IosKeyboardEvent) -> Void
    private let onConnectedChanged: @Sendable (Bool) -> Void

    private let lock = NSCondition()
    private var stopped = false
    private var eventConnected = false
    private var eventSession: AdbSession?
    private var commandSession: AdbSession?
    private var pendingCommands: [Data] = []

    init(
        identity: AdbKeyStore.Identity,
        clock: GuestRunClock,
        onEvent: @escaping @Sendable (IosKeyboardEvent) -> Void,
        onConnectedChanged: @escaping @Sendable (Bool) -> Void
    ) {
        self.identity = identity
        self.clock = clock
        self.onEvent = onEvent
        self.onConnectedChanged = onConnectedChanged
    }

    func start() {
        let reader = Thread { [weak self] in self?.runEventLoop() }
        reader.name = "andarium-ime-events"
        reader.qualityOfService = .userInitiated
        reader.start()

        let writer = Thread { [weak self] in self?.runCommandLoop() }
        writer.name = "andarium-ime-cmd"
        writer.qualityOfService = .userInitiated
        writer.start()
    }

    func stop() {
        let sessions: (AdbSession?, AdbSession?) = lock.withLock {
            stopped = true
            eventConnected = false
            pendingCommands.removeAll()
            lock.broadcast()
            return (eventSession, commandSession)
        }
        sessions.0?.cancel()
        sessions.1?.cancel()
    }

    func enqueue(_ command: IosKeyboardCommand) {
        guard let encoded = command.encodeLine() else { return }
        lock.withLock {
            guard !stopped else { return }
            if pendingCommands.count >= 256 {
                pendingCommands.removeFirst()
            }
            pendingCommands.append(encoded)
            lock.broadcast()
        }
    }

    private func isStopped() -> Bool {
        lock.withLock { stopped }
    }

    private func isEventConnected() -> Bool {
        lock.withLock { eventConnected }
    }

    private func setEventConnected(_ connected: Bool) {
        let staleCommand: AdbSession? = lock.withLock {
            let wasConnected = eventConnected
            eventConnected = connected
            lock.broadcast()
            return (wasConnected && !connected) ? commandSession : nil
        }
        staleCommand?.cancel()
    }

    private func waitForEventConnected() -> Bool {
        lock.withLock {
            while !stopped && !eventConnected {
                lock.wait()
            }
            return !stopped
        }
    }

    private func sleepUntilRetry(_ seconds: TimeInterval, requireEventConnected: Bool = false) {
        let deadline = Date(timeIntervalSinceNow: seconds)
        lock.withLock {
            while !stopped && (!requireEventConnected || eventConnected) && Date() < deadline {
                lock.wait(until: deadline)
            }
        }
    }

    private func runEventLoop() {
        var backoff = IosKeyboardRetryBackoff()
        while !isStopped() {
            let session = AdbSession(
                connector: VsockConnector(),
                signer: identity.signer,
                clock: clock,
                connectLimit: .seconds(10)
            )
            lock.withLock { eventSession = session }
            defer {
                session.watchdog.stop()
                lock.withLock {
                    if eventSession === session { eventSession = nil }
                }
            }
            do {
                try session.run { connection in
                    session.watchdog.arm(idle: .seconds(10), overall: .seconds(15))
                    let stream = try connection.open(IosKeyboardProtocol.eventsService)
                    session.watchdog.disarm()
                    backoff.reset()
                    self.setEventConnected(true)
                    self.onConnectedChanged(true)
                    var buffer = Data()
                    while !self.isStopped(), let chunk = try stream.read() {
                        buffer.append(chunk)
                        while let newline = buffer.firstIndex(of: 0x0a) {
                            let line = Data(buffer[buffer.startIndex..<newline])
                            buffer.removeSubrange(buffer.startIndex...newline)
                            if let event = IosKeyboardEvent.decode(line: line) {
                                self.onEvent(event)
                            }
                        }
                        if buffer.count > 256 * 1024 {
                            buffer.removeAll(keepingCapacity: false)
                        }
                    }
                }
            } catch {
                // Service may not be bound yet or connection reset; retry quietly.
            }
            setEventConnected(false)
            onConnectedChanged(false)
            if !isStopped() {
                sleepUntilRetry(backoff.next())
            }
        }
    }

    private func runCommandLoop() {
        var backoff = IosKeyboardRetryBackoff()
        while waitForEventConnected() {
            let session = AdbSession(
                connector: VsockConnector(),
                signer: identity.signer,
                clock: clock,
                connectLimit: .seconds(10)
            )
            lock.withLock { commandSession = session }
            defer {
                session.watchdog.stop()
                lock.withLock {
                    if commandSession === session { commandSession = nil }
                }
            }
            do {
                try session.run { connection in
                    session.watchdog.arm(idle: .seconds(10), overall: .seconds(15))
                    let stream = try connection.open(IosKeyboardProtocol.commandService)
                    session.watchdog.disarm()
                    backoff.reset()
                    while !self.isStopped() && self.isEventConnected() {
                        let batch = self.dequeueBatch()
                        guard !batch.isEmpty else { continue }
                        for line in batch {
                            try stream.write(line)
                        }
                    }
                }
            } catch {
                // Reconnect cleanly when Android IME binds or restarts.
            }
            if !isStopped() {
                if isEventConnected() {
                    sleepUntilRetry(backoff.next(), requireEventConnected: true)
                } else {
                    backoff.reset()
                }
            }
        }
    }

    private func dequeueBatch() -> [Data] {
        lock.withLock {
            while !stopped && eventConnected && pendingCommands.isEmpty {
                lock.wait()
            }
            guard !stopped && eventConnected else { return [] }
            let out = pendingCommands
            pendingCommands.removeAll(keepingCapacity: true)
            return out
        }
    }
}
