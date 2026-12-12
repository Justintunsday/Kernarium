// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CoreGraphics
import Foundation
import SwiftUI
import UIKit

/// Transparent overlay hosted over the running Android session that presents the
/// native iOS keyboard (including Chinese Pinyin, Emoji, Dictation, and third-party
/// iOS keyboards) whenever Android's bridge IME activates a text field.
struct IosKeyboardOverlay: UIViewRepresentable {
    let bridge: IosKeyboardBridge

    func makeUIView(context: Context) -> IosKeyboardResponderView {
        let view = IosKeyboardResponderView(bridge: bridge)
        return view
    }

    func updateUIView(_ uiView: IosKeyboardResponderView, context: Context) {
        uiView.sync(
            requested: bridge.isKeyboardRequested,
            traits: bridge.activeTraits,
            context: bridge.activeContext
        )
    }

    static func dismantleUIView(_ uiView: IosKeyboardResponderView, coordinator: ()) {
        uiView.teardown()
    }
}

private final class ShadowTextPosition: UITextPosition {
    let offset: Int

    init(_ offset: Int) {
        self.offset = offset
        super.init()
    }
}

private final class ShadowTextRange: UITextRange {
    let nsRange: NSRange

    init(_ range: NSRange) {
        self.nsRange = range
        super.init()
    }

    override var start: UITextPosition { ShadowTextPosition(nsRange.location) }
    override var end: UITextPosition { ShadowTextPosition(nsRange.location + nsRange.length) }
    override var isEmpty: Bool { nsRange.length == 0 }
}

/// Invisible `UITextInput` responder that forwards composing text, committed text,
/// backspace, predictive replacements, cursor moves, and return actions to `IosKeyboardBridge`.
final class IosKeyboardResponderView: UIView, UITextInput {
    private weak var bridge: IosKeyboardBridge?
    private var storage: NSMutableString = NSMutableString()
    private var selectedNSRange = NSRange(location: 0, length: 0)
    private var markedNSRange: NSRange?
    private var appliedTraits = IosKeyboardInputTraits()
    private var lastSyncedContext = IosKeyboardBridge.EditorContext()
    private var wantsFocus = false
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    // MARK: UITextInputTraits

    var keyboardType: UIKeyboardType = .default
    var returnKeyType: UIReturnKeyType = .default
    var autocapitalizationType: UITextAutocapitalizationType = .sentences
    var autocorrectionType: UITextAutocorrectionType = .default
    var spellCheckingType: UITextSpellCheckingType = .default
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var isSecureTextEntry: Bool = false

    // MARK: UITextInput properties

    weak var inputDelegate: (any UITextInputDelegate)?
    var markedTextStyle: [NSAttributedString.Key: Any]?
    private lazy var stringTokenizer = UITextInputStringTokenizer(textInput: self)
    var tokenizer: any UITextInputTokenizer { stringTokenizer }

    private lazy var accessoryBar: UIToolbar = makeAccessoryBar()

    override var inputAccessoryView: UIView? { accessoryBar }

    init(bridge: IosKeyboardBridge) {
        self.bridge = bridge
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        accessibilityElementsHidden = true
        pasteConfiguration = UIPasteConfiguration(forAccepting: NSString.self)
        installKeyboardObservers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
    }

    override var canBecomeFirstResponder: Bool { wantsFocus }

    func teardown() {
        for token in observers {
            NotificationCenter.default.removeObserver(token)
        }
        observers.removeAll()
        wantsFocus = false
        if isFirstResponder {
            resignFirstResponder()
        }
    }

    func sync(
        requested: Bool,
        traits: IosKeyboardInputTraits,
        context: IosKeyboardBridge.EditorContext
    ) {
        let traitsChanged = traits != appliedTraits
        if traitsChanged {
            appliedTraits = traits
            applyTraits(traits)
        }

        if context != lastSyncedContext {
            lastSyncedContext = context
            if markedNSRange == nil {
                syncShadowBuffer(textBefore: context.textBefore, textAfter: context.textAfter)
            }
        }

        wantsFocus = requested
        if requested {
            if !isFirstResponder {
                if window != nil {
                    becomeFirstResponder()
                }
            } else if traitsChanged {
                reloadInputViews()
            }
        } else {
            clearMarkedState()
            if isFirstResponder {
                resignFirstResponder()
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if wantsFocus && window != nil && !isFirstResponder {
            becomeFirstResponder()
        }
    }

    private func syncShadowBuffer(textBefore: String, textAfter: String) {
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        storage = NSMutableString(string: textBefore + textAfter)
        selectedNSRange = NSRange(location: textBefore.utf16.count, length: 0)
        markedNSRange = nil
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)
    }

    private func clearMarkedState() {
        guard markedNSRange != nil else { return }
        inputDelegate?.textWillChange(self)
        markedNSRange = nil
        inputDelegate?.textDidChange(self)
    }

    private func applyTraits(_ traits: IosKeyboardInputTraits) {
        switch traits.kind {
        case .default: keyboardType = .default
        case .numberPad: keyboardType = .numberPad
        case .phonePad: keyboardType = .phonePad
        case .decimalPad: keyboardType = .decimalPad
        case .emailAddress: keyboardType = .emailAddress
        case .url: keyboardType = .URL
        case .asciiCapable: keyboardType = .asciiCapable
        }

        switch traits.returnAction {
        case .default: returnKeyType = .default
        case .done: returnKeyType = .done
        case .go: returnKeyType = .go
        case .next: returnKeyType = .next
        case .search: returnKeyType = .search
        case .send: returnKeyType = .send
        }

        switch traits.autocapitalization {
        case .none: autocapitalizationType = .none
        case .characters: autocapitalizationType = .allCharacters
        case .words: autocapitalizationType = .words
        case .sentences: autocapitalizationType = .sentences
        }

        autocorrectionType = traits.autocorrection ? .default : .no
        spellCheckingType = traits.autocorrection ? .default : .no
        isSecureTextEntry = traits.isSecure
    }

    // MARK: UIKeyInput

    var hasText: Bool {
        // Keep Backspace enabled on the iOS keyboard even when the Android field's text
        // wasn't readable (e.g., password fields, WebViews, or terminal apps).
        true
    }

    func insertText(_ text: String) {
        if text == "\n" && !appliedTraits.isMultiline {
            if markedNSRange != nil {
                clearMarkedState()
                bridge?.send(.finishComposing)
            }
            bridge?.send(.action(imeAction: appliedTraits.rawImeAction))
            return
        }

        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        let targetRange = clampedRange(markedNSRange ?? selectedNSRange)
        storage.replaceCharacters(in: targetRange, with: text)
        let newLoc = targetRange.location + (text as NSString).length
        selectedNSRange = NSRange(location: newLoc, length: 0)
        markedNSRange = nil
        trimShadowBufferIfNeeded()
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)

        bridge?.send(.commit(text: text))
    }

    func deleteBackward() {
        if let marked = markedNSRange, marked.length > 0 {
            let clamped = clampedRange(marked)
            let deleteAt = min(max(selectedNSRange.location, clamped.location), clamped.location + clamped.length)
            if deleteAt > clamped.location {
                let charRange = storage.rangeOfComposedCharacterSequence(at: deleteAt - 1)
                let removeStart = max(charRange.location, clamped.location)
                let removeLen = deleteAt - removeStart
                inputDelegate?.textWillChange(self)
                inputDelegate?.selectionWillChange(self)
                storage.deleteCharacters(in: NSRange(location: removeStart, length: removeLen))
                let newMarkedLen = clamped.length - removeLen
                selectedNSRange = NSRange(location: removeStart, length: 0)
                if newMarkedLen > 0 {
                    markedNSRange = NSRange(location: clamped.location, length: newMarkedLen)
                    let remaining = storage.substring(with: NSRange(location: clamped.location, length: newMarkedLen))
                    inputDelegate?.selectionDidChange(self)
                    inputDelegate?.textDidChange(self)
                    bridge?.send(.composing(text: remaining, cursor: 1))
                } else {
                    markedNSRange = nil
                    inputDelegate?.selectionDidChange(self)
                    inputDelegate?.textDidChange(self)
                    bridge?.send(.composing(text: "", cursor: 1))
                }
                return
            }
        }

        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        if selectedNSRange.length > 0 {
            let clamped = clampedRange(selectedNSRange)
            storage.deleteCharacters(in: clamped)
            selectedNSRange = NSRange(location: clamped.location, length: 0)
        } else if selectedNSRange.location > 0 && storage.length > 0 {
            let pos = min(selectedNSRange.location, storage.length)
            let charRange = storage.rangeOfComposedCharacterSequence(at: pos - 1)
            storage.deleteCharacters(in: charRange)
            selectedNSRange = NSRange(location: charRange.location, length: 0)
        }
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)

        bridge?.send(.delete(before: 1, after: 0))
    }

    // MARK: UITextInput

    func text(in range: UITextRange) -> String? {
        guard let shadow = range as? ShadowTextRange else { return nil }
        let clamped = clampedRange(shadow.nsRange)
        return storage.substring(with: clamped)
    }

    func replace(_ range: UITextRange, withText text: String) {
        guard let shadow = range as? ShadowTextRange else { return }
        let clamped = clampedRange(shadow.nsRange)
        let cursor = min(selectedNSRange.location, storage.length)
        let before = max(0, cursor - clamped.location)
        let rangeEnd = clamped.location + clamped.length
        let after = max(0, rangeEnd - cursor)

        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)
        storage.replaceCharacters(in: clamped, with: text)
        selectedNSRange = NSRange(location: clamped.location + (text as NSString).length, length: 0)
        markedNSRange = nil
        trimShadowBufferIfNeeded()
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)

        bridge?.send(.replace(before: before, after: after, text: text))
    }

    var selectedTextRange: UITextRange? {
        get { ShadowTextRange(clampedRange(selectedNSRange)) }
        set {
            guard let shadow = newValue as? ShadowTextRange else { return }
            let oldLoc = min(selectedNSRange.location, storage.length)
            let clamped = clampedRange(shadow.nsRange)
            selectedNSRange = clamped
            if markedNSRange == nil && clamped.length == 0 && clamped.location != oldLoc {
                let delta = characterDelta(from: oldLoc, to: clamped.location)
                if delta != 0 {
                    bridge?.send(.moveCursor(delta: delta))
                }
            }
        }
    }

    var markedTextRange: UITextRange? {
        guard let marked = markedNSRange else { return nil }
        return ShadowTextRange(clampedRange(marked))
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        let replacement = markedText ?? ""
        inputDelegate?.textWillChange(self)
        inputDelegate?.selectionWillChange(self)

        let targetRange = clampedRange(markedNSRange ?? selectedNSRange)
        storage.replaceCharacters(in: targetRange, with: replacement)
        let insertedLen = (replacement as NSString).length
        if insertedLen > 0 {
            markedNSRange = NSRange(location: targetRange.location, length: insertedLen)
            let relLoc = min(max(0, selectedRange.location), insertedLen)
            let relLen = min(max(0, selectedRange.length), insertedLen - relLoc)
            selectedNSRange = NSRange(location: targetRange.location + relLoc, length: relLen)
        } else {
            markedNSRange = nil
            selectedNSRange = NSRange(location: targetRange.location, length: 0)
        }
        inputDelegate?.selectionDidChange(self)
        inputDelegate?.textDidChange(self)

        bridge?.send(.composing(text: replacement, cursor: 1))
    }

    func unmarkText() {
        guard markedNSRange != nil else { return }
        inputDelegate?.textWillChange(self)
        markedNSRange = nil
        inputDelegate?.textDidChange(self)
        bridge?.send(.finishComposing)
    }

    var beginningOfDocument: UITextPosition { ShadowTextPosition(0) }
    var endOfDocument: UITextPosition { ShadowTextPosition(storage.length) }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let from = fromPosition as? ShadowTextPosition,
              let to = toPosition as? ShadowTextPosition else { return nil }
        let start = min(from.offset, to.offset)
        let end = max(from.offset, to.offset)
        return ShadowTextRange(clampedRange(NSRange(location: start, length: end - start)))
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let shadow = position as? ShadowTextPosition else { return nil }
        let target = shadow.offset + offset
        guard target >= 0 && target <= storage.length else { return nil }
        return ShadowTextPosition(target)
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        switch direction {
        case .left, .up:
            return self.position(from: position, offset: -offset)
        case .right, .down:
            return self.position(from: position, offset: offset)
        @unknown default:
            return nil
        }
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let lhs = position as? ShadowTextPosition,
              let rhs = other as? ShadowTextPosition else { return .orderedSame }
        if lhs.offset < rhs.offset { return .orderedAscending }
        if lhs.offset > rhs.offset { return .orderedDescending }
        return .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let lhs = from as? ShadowTextPosition,
              let rhs = toPosition as? ShadowTextPosition else { return 0 }
        return rhs.offset - lhs.offset
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        guard let shadow = range as? ShadowTextRange else { return nil }
        switch direction {
        case .left, .up: return ShadowTextPosition(shadow.nsRange.location)
        case .right, .down: return ShadowTextPosition(shadow.nsRange.location + shadow.nsRange.length)
        @unknown default: return ShadowTextPosition(shadow.nsRange.location)
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let shadow = position as? ShadowTextPosition else { return nil }
        switch direction {
        case .left, .up:
            return ShadowTextRange(clampedRange(NSRange(location: 0, length: shadow.offset)))
        case .right, .down:
            return ShadowTextRange(clampedRange(NSRange(location: shadow.offset, length: storage.length - shadow.offset)))
        @unknown default:
            return nil
        }
    }

    func baseWritingDirection(for position: UITextPosition, in direction: UITextStorageDirection) -> NSWritingDirection {
        .natural
    }

    func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    func firstRect(for range: UITextRange) -> CGRect { .zero }
    func caretRect(for position: UITextPosition) -> CGRect { .zero }
    func selectionRects(for range: UITextRange) -> [UITextSelectionRect] { [] }
    func closestPosition(to point: CGPoint) -> UITextPosition? { ShadowTextPosition(selectedNSRange.location) }
    func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        (range as? ShadowTextRange)?.start
    }
    func characterRange(at point: CGPoint) -> UITextRange? { nil }

    // MARK: Paste support (zero-prompt via UIPasteControl / keyboard paste action)

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) {
            return UIPasteboard.general.hasStrings
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        if markedNSRange != nil {
            clearMarkedState()
            bridge?.send(.finishComposing)
        }
        bridge?.send(.clipboard(text: text))
        insertText(text)
    }

    override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
        UIPasteboard.general.hasStrings
    }

    override func paste(itemProviders: [NSItemProvider]) {
        paste(nil)
    }

    // MARK: Accessory toolbar & keyboard height sync

    private func makeAccessoryBar() -> UIToolbar {
        let toolbar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        toolbar.sizeToFit()

        let left = UIBarButtonItem(
            image: UIImage(systemName: "chevron.left"),
            style: .plain,
            target: self,
            action: #selector(moveCursorLeft)
        )
        left.accessibilityLabel = "Move cursor left"

        let right = UIBarButtonItem(
            image: UIImage(systemName: "chevron.right"),
            style: .plain,
            target: self,
            action: #selector(moveCursorRight)
        )
        right.accessibilityLabel = "Move cursor right"

        let pasteConfig = UIPasteControl.Configuration()
        pasteConfig.displayMode = .iconOnly
        pasteConfig.cornerStyle = .capsule
        let pasteControl = UIPasteControl(configuration: pasteConfig)
        pasteControl.target = self
        let pasteItem = UIBarButtonItem(customView: pasteControl)

        let spacer = UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil)

        let dismiss = UIBarButtonItem(
            image: UIImage(systemName: "keyboard.chevron.compact.down"),
            style: .plain,
            target: self,
            action: #selector(dismissKeyboard)
        )
        dismiss.accessibilityLabel = "Hide keyboard"

        toolbar.items = [left, right, pasteItem, spacer, dismiss]
        return toolbar
    }

    @objc private func moveCursorLeft() {
        bridge?.send(.moveCursor(delta: -1))
    }

    @objc private func moveCursorRight() {
        bridge?.send(.moveCursor(delta: 1))
    }

    @objc private func dismissKeyboard() {
        wantsFocus = false
        clearMarkedState()
        resignFirstResponder()
        bridge?.userDismissedKeyboard()
    }

    private func installKeyboardObservers() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: UIResponder.keyboardWillChangeFrameNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let rect = (notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
            MainActor.assumeIsolated {
                guard let self, self.wantsFocus, let rect else { return }
                let inWindow = self.window.map { $0.convert(rect, from: nil) } ?? rect
                self.bridge?.updateKeyboardFrame(inWindow)
            }
        })
        observers.append(center.addObserver(
            forName: UIResponder.keyboardWillHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bridge?.updateKeyboardFrame(.zero)
            }
        })
    }

    private func clampedRange(_ range: NSRange) -> NSRange {
        let len = storage.length
        let loc = min(max(0, range.location), len)
        let clampedLen = min(max(0, range.length), len - loc)
        return NSRange(location: loc, length: clampedLen)
    }

    private func trimShadowBufferIfNeeded() {
        guard storage.length > 512 && markedNSRange == nil else { return }
        let keepFrom = max(0, selectedNSRange.location - 128)
        if keepFrom > 0 {
            storage.deleteCharacters(in: NSRange(location: 0, length: keepFrom))
            selectedNSRange.location -= keepFrom
        }
    }

    private func characterDelta(from oldOffset: Int, to newOffset: Int) -> Int {
        let low = min(oldOffset, newOffset)
        let high = max(oldOffset, newOffset)
        let clamped = clampedRange(NSRange(location: low, length: high - low))
        let slice = storage.substring(with: clamped)
        let count = slice.count
        return newOffset >= oldOffset ? count : -count
    }
}
