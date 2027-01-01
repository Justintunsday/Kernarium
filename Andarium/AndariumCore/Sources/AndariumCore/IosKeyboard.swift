// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import Foundation

/// Whether Android's on-screen keyboard is delegated to the iOS native keyboard
/// (Settings' "Use iOS keyboard"), kept across launches. Enabled by default for
/// interactive launches; automated test launches keep it off.
public struct IosKeyboardPreference {
    public static let key = "andarium.iosKeyboard"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var isOn: Bool {
        if let stored = defaults.object(forKey: Self.key) as? Bool {
            return stored
        }
        return true
    }

    public func keep(_ on: Bool) {
        defaults.set(on, forKey: Self.key)
    }

    public struct Launch: Equatable, Sendable {
        public var isOn: Bool
        public var keepsChanges: Bool

        public init(isOn: Bool, keepsChanges: Bool) {
            self.isOn = isOn
            self.keepsChanges = keepsChanges
        }
    }

    public func launch(automated: Bool) -> Launch {
        automated ? Launch(isOn: false, keepsChanges: false) : Launch(isOn: isOn, keepsChanges: true)
    }
}

/// Live status of the iOS keyboard bridge shown in Settings.
public enum IosKeyboardStatus: Equatable, Sendable {
    case off
    case waitingForBoot
    case installing
    case connecting
    case ready
    case failed(String)
}

/// Constants and guest shell commands for installing, enabling, and restoring the
/// Android bridge IME (`com.kernarium.andarium.ime`).
public enum IosKeyboardProtocol {
    public static let packageName = "com.kernarium.andarium.ime"
    public static let serviceId = "com.kernarium.andarium.ime/.AndariumImeService"
    public static let bundledVersionCode = 2
    public static let eventsService = "localabstract:andarium_ime_events"
    public static let commandService = "localabstract:andarium_ime_cmd"
    public static let fallbackImeId = "com.android.inputmethod.latin/.LatinIME"

    public static let checkVersionCommand = "dumpsys package com.kernarium.andarium.ime | grep -m1 versionCode="
    public static let getDefaultImeCommand = "settings get secure default_input_method"
    public static let enableAndSelectCommand =
        "ime enable com.kernarium.andarium.ime/.AndariumImeService && ime set com.kernarium.andarium.ime/.AndariumImeService"
    public static let uninstallCommand = "pm uninstall com.kernarium.andarium.ime"
    public static let listImesCommand = "ime list -s"

    public static func selectImeCommand(id: String) -> String {
        let escaped = shellSingleQuoted(id)
        return "ime enable \(escaped) >/dev/null 2>&1; ime set \(escaped)"
    }

    /// Parses `versionCode=1 minSdk=30 targetSdk=35` from `dumpsys package`.
    public static func installedVersionCode(from output: String) -> Int? {
        guard let range = output.range(of: "versionCode=") else { return nil }
        let suffix = output[range.upperBound...]
        let digits = suffix.prefix { $0.isNumber }
        guard !digits.isEmpty else { return nil }
        return Int(digits)
    }

    /// Parses `settings get secure default_input_method`, returning nil for empty or "null".
    public static func parseDefaultIme(from output: String) -> String? {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "null" else { return nil }
        return trimmed
    }

    /// Picks a fallback Android IME from `ime list -s` that is not the Andarium bridge IME.
    public static func pickFallbackIme(from listOutput: String) -> String? {
        let lines = listOutput
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix(packageName + "/") }
        if let latin = lines.first(where: { $0.contains("LatinIME") || $0.contains("latin") }) {
            return latin
        }
        return lines.first
    }

    private static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

/// Platform-neutral keyboard traits derived from Android `InputType` and `EditorInfo.imeOptions`.
public struct IosKeyboardInputTraits: Equatable, Sendable {
    public enum KeyboardKind: Equatable, Sendable {
        case `default`
        case numberPad
        case phonePad
        case decimalPad
        case emailAddress
        case url
        case asciiCapable
    }

    public enum ReturnAction: Equatable, Sendable {
        case `default`
        case done
        case go
        case next
        case search
        case send
    }

    public enum Autocapitalization: Equatable, Sendable {
        case none
        case characters
        case words
        case sentences
    }

    public var kind: KeyboardKind
    public var returnAction: ReturnAction
    public var autocapitalization: Autocapitalization
    public var isSecure: Bool
    public var isMultiline: Bool
    public var autocorrection: Bool
    public var rawImeAction: Int

    public init(
        kind: KeyboardKind = .default,
        returnAction: ReturnAction = .default,
        autocapitalization: Autocapitalization = .sentences,
        isSecure: Bool = false,
        isMultiline: Bool = false,
        autocorrection: Bool = true,
        rawImeAction: Int = 0
    ) {
        self.kind = kind
        self.returnAction = returnAction
        self.autocapitalization = autocapitalization
        self.isSecure = isSecure
        self.isMultiline = isMultiline
        self.autocorrection = autocorrection
        self.rawImeAction = rawImeAction
    }

    /// Translates Android `EditorInfo.inputType` and `EditorInfo.imeOptions` bitfields.
    public static func fromAndroid(inputType: Int, imeOptions: Int) -> IosKeyboardInputTraits {
        let typeClass = inputType & 0x0000_000f
        let variation = inputType & 0x0000_0ff0
        let flags = inputType & 0x00ff_f000

        var kind: KeyboardKind = .default
        var isSecure = false
        var isMultiline = false
        var autocorrection = true
        var autocap: Autocapitalization = .none

        switch typeClass {
        case 2: // TYPE_CLASS_NUMBER
            if variation == 0x0000_0010 { // TYPE_NUMBER_VARIATION_PASSWORD
                isSecure = true
                kind = .numberPad
            } else if (flags & 0x0000_2000) != 0 { // TYPE_NUMBER_FLAG_DECIMAL
                kind = .decimalPad
            } else {
                kind = .numberPad
            }
            autocorrection = false
        case 3: // TYPE_CLASS_PHONE
            kind = .phonePad
            autocorrection = false
        case 4: // TYPE_CLASS_DATETIME
            kind = .numberPad
            autocorrection = false
        case 1: // TYPE_CLASS_TEXT
            isMultiline = (flags & 0x0002_0000) != 0 || (flags & 0x0004_0000) != 0
            if (flags & 0x0000_1000) != 0 {
                autocap = .characters
            } else if (flags & 0x0000_2000) != 0 {
                autocap = .words
            } else if (flags & 0x0000_4000) != 0 {
                autocap = .sentences
            }
            if (flags & 0x0008_0000) != 0 { // TYPE_TEXT_FLAG_NO_SUGGESTIONS
                autocorrection = false
            }
            switch variation {
            case 0x0000_0010: // URI
                kind = .url
                autocorrection = false
                autocap = .none
            case 0x0000_0020, 0x0000_00d0: // EMAIL_ADDRESS, WEB_EMAIL_ADDRESS
                kind = .emailAddress
                autocorrection = false
                autocap = .none
            case 0x0000_0080, 0x0000_00e0: // PASSWORD, WEB_PASSWORD
                kind = .asciiCapable
                isSecure = true
                autocorrection = false
                autocap = .none
            case 0x0000_0090: // VISIBLE_PASSWORD
                kind = .asciiCapable
                autocorrection = false
                autocap = .none
            default:
                break
            }
        default:
            break
        }

        let rawAction = imeOptions & 0x0000_00ff
        let noEnterAction = (imeOptions & 0x4000_0000) != 0
        let returnAction: ReturnAction
        if isMultiline && noEnterAction {
            returnAction = .default
        } else {
            switch rawAction {
            case 2: returnAction = .go
            case 3: returnAction = .search
            case 4: returnAction = .send
            case 5: returnAction = .next
            case 6: returnAction = .done
            default: returnAction = .default
            }
        }

        return IosKeyboardInputTraits(
            kind: kind,
            returnAction: returnAction,
            autocapitalization: autocap,
            isSecure: isSecure,
            isMultiline: isMultiline,
            autocorrection: autocorrection,
            rawImeAction: rawAction
        )
    }
}

/// Events emitted by the Android bridge IME over `localabstract:andarium_ime_events`.
public enum IosKeyboardEvent: Equatable, Sendable {
    public struct ShowPayload: Equatable, Sendable {
        public var seq: Int
        public var inputType: Int
        public var imeOptions: Int
        public var packageName: String
        public var selStart: Int
        public var selEnd: Int
        public var textBefore: String
        public var textAfter: String

        public var traits: IosKeyboardInputTraits {
            IosKeyboardInputTraits.fromAndroid(inputType: inputType, imeOptions: imeOptions)
        }
    }

    public struct SelectionPayload: Equatable, Sendable {
        public var seq: Int
        public var selStart: Int
        public var selEnd: Int
        public var textBefore: String
        public var textAfter: String
    }

    case ready(version: Int)
    case show(ShowPayload)
    case hide(seq: Int)
    case selection(SelectionPayload)
    case clipboard(text: String)

    private struct RawEvent: Decodable {
        var type: String
        var version: Int?
        var seq: Int?
        var inputType: Int?
        var imeOptions: Int?
        var packageName: String?
        var selStart: Int?
        var selEnd: Int?
        var textBefore: String?
        var textAfter: String?
        var text: String?
    }

    public static func decode(line: Data) -> IosKeyboardEvent? {
        guard !line.isEmpty,
              let raw = try? JSONDecoder().decode(RawEvent.self, from: line) else {
            return nil
        }
        switch raw.type {
        case "ready":
            return .ready(version: raw.version ?? 1)
        case "show":
            return .show(ShowPayload(
                seq: raw.seq ?? 0,
                inputType: raw.inputType ?? 1,
                imeOptions: raw.imeOptions ?? 0,
                packageName: raw.packageName ?? "",
                selStart: raw.selStart ?? 0,
                selEnd: raw.selEnd ?? 0,
                textBefore: raw.textBefore ?? "",
                textAfter: raw.textAfter ?? ""
            ))
        case "hide":
            return .hide(seq: raw.seq ?? 0)
        case "selection":
            return .selection(SelectionPayload(
                seq: raw.seq ?? 0,
                selStart: raw.selStart ?? 0,
                selEnd: raw.selEnd ?? 0,
                textBefore: raw.textBefore ?? "",
                textAfter: raw.textAfter ?? ""
            ))
        case "clipboard":
            guard let text = raw.text, !text.isEmpty else { return nil }
            return .clipboard(text: text)
        default:
            return nil
        }
    }
}

/// Newline-delimited events from one IME connection. Scan each chunk once,
/// only copying a line if it crosses a read boundary.
public struct IosKeyboardEventStream: Sendable {
    private static let maximumPendingBytes = 256 * 1024
    private var pending = Data()
    private let selectionDecoder = JSONDecoder()

    public init() {}

    private struct SelectionText: Decodable {
        let textBefore: String
        let textAfter: String
    }

    // Only recognize compact event shapes emitted by AndariumImeService.
    // Other orders, extra fields and large or signed numbers go through the
    // original decoder. No byte range survives this read.
    private func compactEvent(_ bytes: UnsafeRawBufferPointer, line: Data) -> IosKeyboardEvent? {
        guard bytes.count <= 1024, let base = bytes.baseAddress else { return nil }
        let escaped = memchr(base, 0x5c, bytes.count) != nil
        var index = 0

        func consume(_ token: StaticString) -> Bool {
            token.withUTF8Buffer { literal in
                guard bytes[index...].starts(with: literal) else { return false }
                index += literal.count
                return true
            }
        }

        func number() -> Int? {
            let start = index
            var value = 0
            while index < bytes.count, (48...57).contains(bytes[index]) {
                guard index - start < 9 else { return nil }
                value = value * 10 + Int(bytes[index] - 48)
                index += 1
            }
            guard index > start, index == start + 1 || bytes[start] != 48 else { return nil }
            return value
        }

        func quoted() -> Range<Int>? {
            let start = index
            while index < bytes.count {
                let byte = bytes[index]
                guard byte >= 0x20 else { return nil }
                if byte == 0x22 {
                    index += 1
                    return start..<(index - 1)
                }
                index += byte == 0x5c ? 2 : 1
            }
            return nil
        }

        func string(_ range: Range<Int>) -> String? {
            String(validating: bytes[range], as: UTF8.self)
        }

        func finished() -> Bool { consume("}") && index == bytes.count }

        guard consume(#"{"type":""#) else { return nil }
        if consume(#"hide","seq":"#) {
            guard let seq = number(), finished() else { return nil }
            return .hide(seq: seq)
        }
        if consume(#"ready","version":"#) {
            guard let version = number(), finished() else { return nil }
            return .ready(version: version)
        }
        let show = consume(#"show","seq":"#)
        guard show || consume(#"selection","seq":"#), let seq = number() else { return nil }
        var editor: (Int, Int, String)?
        if show {
            guard !escaped, consume(#","inputType":"#), let inputType = number(),
                  consume(#","imeOptions":"#), let options = number(),
                  consume(#","packageName":""#), let name = quoted(), let package = string(name) else { return nil }
            editor = (inputType, options, package)
        }
        guard consume(#","selStart":"#), let start = number(),
              consume(#","selEnd":"#), let end = number(),
              consume(#","textBefore":""#), let left = quoted(),
              consume(#","textAfter":""#), let right = quoted(),
              finished() else { return nil }
        if escaped {
            // The field set, type and numbers above must match exactly. Let
            // Foundation interpret both strings, including Unicode escapes.
            guard let text = try? selectionDecoder.decode(SelectionText.self, from: line) else { return nil }
            return .selection(.init(
                seq: seq, selStart: start, selEnd: end, textBefore: text.textBefore, textAfter: text.textAfter
            ))
        }
        guard let before = string(left), let after = string(right) else { return nil }
        if let (inputType, options, package) = editor {
            return .show(.init(
                seq: seq, inputType: inputType, imeOptions: options, packageName: package,
                selStart: start, selEnd: end, textBefore: before, textAfter: after
            ))
        }
        return .selection(.init(seq: seq, selStart: start, selEnd: end, textBefore: before, textAfter: after))
    }

    public mutating func feed(_ chunk: Data, onEvent: (IosKeyboardEvent) -> Void) {
        chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let base = bytes.baseAddress else { return }
            var start = 0
            while start < bytes.count, let newline = memchr(base + start, 0x0a, bytes.count - start) {
                let end = base.distance(to: UnsafeRawPointer(newline))
                let part = chunk[(chunk.startIndex + start)..<(chunk.startIndex + end)]
                let event: IosKeyboardEvent?
                if pending.isEmpty {
                    let line = UnsafeRawBufferPointer(rebasing: bytes[start..<end])
                    event = compactEvent(line, line: part) ?? IosKeyboardEvent.decode(line: part)
                } else {
                    pending.append(part)
                    event = pending.withUnsafeBytes { compactEvent($0, line: pending) }
                        ?? IosKeyboardEvent.decode(line: pending)
                    pending = Data()
                }
                if let event { onEvent(event) }
                start = end + 1
            }

            // The original protocol bounds the unfinished suffix only, after
            // emitting all complete lines in this read.
            guard start < bytes.count else { return }
            if bytes.count - start > Self.maximumPendingBytes - pending.count {
                pending = Data()
            } else {
                pending.append(chunk[(chunk.startIndex + start)...])
            }
        }
    }
}

/// Commands sent from iOS to the Android bridge IME over `localabstract:andarium_ime_cmd`.
public enum IosKeyboardCommand: Equatable, Sendable {
    case composing(text: String, cursor: Int)
    case commit(text: String)
    case finishComposing
    case delete(before: Int, after: Int)
    case replace(before: Int, after: Int, text: String)
    case action(imeAction: Int)
    case key(keyCode: Int)
    case moveCursor(delta: Int)
    case height(px: Int)
    case hide
    case clipboard(text: String)

    private struct WireCommand: Encodable {
        var type: String
        var text: String?
        var cursor: Int?
        var before: Int?
        var after: Int?
        var imeAction: Int?
        var keyCode: Int?
        var delta: Int?
        var px: Int?
    }

    public func encodeLine() -> Data? {
        let wire: WireCommand
        switch self {
        case .composing(let text, let cursor):
            wire = WireCommand(type: "composing", text: text, cursor: cursor)
        case .commit(let text):
            wire = WireCommand(type: "commit", text: text)
        case .finishComposing:
            wire = WireCommand(type: "finishComposing")
        case .delete(let before, let after):
            wire = WireCommand(type: "delete", before: before, after: after)
        case .replace(let before, let after, let text):
            wire = WireCommand(type: "replace", text: text, before: before, after: after)
        case .action(let imeAction):
            wire = WireCommand(type: "action", imeAction: imeAction)
        case .key(let keyCode):
            wire = WireCommand(type: "key", keyCode: keyCode)
        case .moveCursor(let delta):
            wire = WireCommand(type: "moveCursor", delta: delta)
        case .height(let px):
            wire = WireCommand(type: "height", px: px)
        case .hide:
            wire = WireCommand(type: "hide")
        case .clipboard(let text):
            wire = WireCommand(type: "clipboard", text: text)
        }
        guard var data = try? JSONEncoder().encode(wire) else { return nil }
        data.append(0x0a)
        return data
    }
}

/// Converts the iOS keyboard's overlap with the Android display into Android framebuffer pixels
/// so the Android IME spacer shifts Android text fields cleanly above the iOS keyboard.
public enum IosKeyboardGeometry {
    public static func guestKeyboardHeightPixels(
        keyboardFrame: CGRect,
        guestViewFrame: CGRect,
        guestPixelSize: CGSize
    ) -> Int {
        guard guestViewFrame.height > 0, guestPixelSize.height > 0 else { return 0 }
        let overlap = guestViewFrame.intersection(keyboardFrame)
        guard !overlap.isNull, overlap.height > 0 else { return 0 }
        let ratio = overlap.height / guestViewFrame.height
        let pixels = (ratio * guestPixelSize.height).rounded()
        return max(0, Int(pixels))
    }
}

/// Bounded exponential retry backoff for the iOS keyboard bridge streams so an
/// unbound or disconnected Android IME does not trigger continuous reconnect
/// storms while still recovering promptly once available.
public struct IosKeyboardRetryBackoff: Equatable, Sendable {
    public let initial: TimeInterval
    public let maximum: TimeInterval
    public private(set) var nextDelay: TimeInterval

    public init(initial: TimeInterval = 1.2, maximum: TimeInterval = 6.0) {
        let clampedInitial = max(0.1, initial)
        let clampedMaximum = max(clampedInitial, maximum)
        self.initial = clampedInitial
        self.maximum = clampedMaximum
        self.nextDelay = clampedInitial
    }

    public mutating func next() -> TimeInterval {
        let delay = nextDelay
        nextDelay = min(nextDelay * 2, maximum)
        return delay
    }

    public mutating func reset() {
        nextDelay = initial
    }
}
