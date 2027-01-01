// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import CoreGraphics
import Foundation
import Testing

struct IosKeyboardTests {
    @Test func preferenceDefaultsOnAndRespectsStoredChoice() {
        let suite = "andarium.test.iosKeyboard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let pref = IosKeyboardPreference(defaults: defaults)
        #expect(pref.isOn)
        #expect(pref.launch(automated: false) == .init(isOn: true, keepsChanges: true))
        #expect(pref.launch(automated: true) == .init(isOn: false, keepsChanges: false))

        pref.keep(false)
        #expect(!pref.isOn)
        #expect(pref.launch(automated: false) == .init(isOn: false, keepsChanges: true))
    }

    @Test func translatesAndroidInputTypesAndImeOptions() {
        let password = IosKeyboardInputTraits.fromAndroid(inputType: 0x0000_0081, imeOptions: 6)
        #expect(password.isSecure)
        #expect(password.kind == .asciiCapable)
        #expect(!password.autocorrection)
        #expect(password.returnAction == .done)

        let numberDecimal = IosKeyboardInputTraits.fromAndroid(inputType: 0x0000_2002, imeOptions: 5)
        #expect(numberDecimal.kind == .decimalPad)
        #expect(numberDecimal.returnAction == .next)

        let search = IosKeyboardInputTraits.fromAndroid(inputType: 0x0000_4001, imeOptions: 3)
        #expect(search.kind == .default)
        #expect(search.autocapitalization == .sentences)
        #expect(search.returnAction == .search)

        let multiline = IosKeyboardInputTraits.fromAndroid(inputType: 0x0002_0001, imeOptions: 0x4000_0004)
        #expect(multiline.isMultiline)
        #expect(multiline.returnAction == .default)
    }

    @Test func parsesEventsAndEncodesCommands() throws {
        let showJson = #"{"type":"show","seq":7,"inputType":1,"imeOptions":4,"packageName":"com.example","selStart":2,"selEnd":2,"textBefore":"hi","textAfter":""}"#
        let decoded = IosKeyboardEvent.decode(line: Data(showJson.utf8))
        guard case .show(let payload) = decoded else {
            Issue.record("Expected show event")
            return
        }
        #expect(payload.seq == 7)
        #expect(payload.textBefore == "hi")
        #expect(payload.traits.returnAction == .send)

        let clip = IosKeyboardEvent.decode(line: Data(#"{"type":"clipboard","text":"你好"}"#.utf8))
        #expect(clip == .clipboard(text: "你好"))

        let cmdLine = try #require(IosKeyboardCommand.commit(text: "你好").encodeLine())
        #expect(cmdLine.last == 0x0a)
        let text = String(decoding: cmdLine, as: UTF8.self)
        #expect(text.contains(#""type":"commit""#))
        #expect(text.contains("你好"))
    }

    @Test func aStreamKeepsPartialScalarsAndDeliversEachLineInOrder() {
        var stream = IosKeyboardEventStream()
        var result: [IosKeyboardEvent] = []
        let first = #"{"type":"clipboard","text":"你好🙂"}"# + "\r\n"
        let rest = "\ninvalid\n" + #"{"type":"hide","seq":91}"# + "\n" +
            #"{"type":"ready","version":2}"# + "\n"
        let packet = Data(("prefix" + first + rest).utf8)
        for i in 6..<(6 + first.utf8.count - 1) {
            stream.feed(packet[i...i]) { result.append($0) }
        }
        stream.feed(Data()) { result.append($0) }
        #expect(result.isEmpty)
        stream.feed(packet[(6 + first.utf8.count - 1)...]) { result.append($0) }
        #expect(result == [.clipboard(text: "你好🙂"), .hide(seq: 91), .ready(version: 2)])
    }

    @Test func aStreamBoundsOnlyTheUnfinishedSuffixOfARead() {
        var stream = IosKeyboardEventStream()
        var result: [IosKeyboardEvent] = []
        let fragment = #"{"type":"#
        let end = #""hide","seq":81}"# + "\n"
        let prefix = String(repeating: " ", count: 256 * 1024 - fragment.utf8.count)
        stream.feed(Data((prefix + fragment).utf8)) { result.append($0) }
        stream.feed(Data(end.utf8)) { result.append($0) }
        stream.feed(Data((" " + prefix + fragment).utf8)) { result.append($0) }
        stream.feed(Data(end.utf8)) { result.append($0) }
        #expect(result == [.hide(seq: 81)])
        stream.feed(Data((prefix + fragment + end).utf8)) { result.append($0) }
        #expect(result == [.hide(seq: 81), .hide(seq: 81)])
    }

    @Test func compactEventsMatchTheDecoderAtEveryByteBoundary() throws {
        let lines = [
            #"{"type":"ready","version":2}"#,
            #"{"type":"show","seq":3,"inputType":1,"imeOptions":4,"packageName":"com.example","selStart":4,"selEnd":4,"textBefore":"你好 🧪","textAfter":"abc"}"#,
            #"{"type":"selection","seq":3,"selStart":1,"selEnd":8,"textBefore":"nǐ👨‍👩‍👧‍👦","textAfter":"中文"}"#,
            #"{"type":"selection","seq":4,"selStart":0,"selEnd":0,"textBefore":"","textAfter":""}"#,
            #"{"type":"selection","seq":5,"selStart":0,"selEnd":1,"textBefore":"a\"b\u4f60","textAfter":"\t\uD83D\uDE42\\\n"}"#,
            #"{"type":"hide","seq":4}"#
        ]
        for line in lines {
            let expected = try #require(IosKeyboardEvent.decode(line: Data(line.utf8)))
            let packet = Data(("abc" + line + "\n").utf8)
            for split in 3...packet.count {
                var stream = IosKeyboardEventStream()
                var events: [IosKeyboardEvent] = []
                stream.feed(packet[3..<split]) { events.append($0) }
                if split != packet.count { #expect(events.isEmpty) }
                stream.feed(packet[split...]) { events.append($0) }
                #expect(events == [expected])
            }
        }
    }

    @Test func alternateAndMalformedLinesKeepTheDecoderSemantics() {
        let plain = #"{"type":"selection","seq":3,"selStart":1,"selEnd":2,"textBefore":"abc","textAfter":"def"}"#
        let cases = [
            plain.replacingOccurrences(of: "abc", with: #"a\"b\\c\n\uD83D\uDE42"#),
            plain.replacingOccurrences(of: "abc", with: "a\tb"),
            plain.replacingOccurrences(of: "abc", with: #"\q"#),
            plain.replacingOccurrences(of: "def", with: #"\uD800"#),
            plain.replacingOccurrences(of: "def", with: #"\""#) + "x",
            String(plain.replacingOccurrences(of: "abc", with: #"a\\b"#).dropLast()) + #","inputType":false}"#,
            plain.replacingOccurrences(of: ":3,", with: ":03,"),
            plain.replacingOccurrences(of: ":3,", with: ":2147483647,"),
            plain.replacingOccurrences(of: ":1,", with: ":-1,"),
            String(plain.dropLast()) + #","version":false}"#,
            String(plain.dropLast()) + #","ext":1}"#,
            #"{"seq":10,"type":"hide"}"#, #"{"type":"selection"}"#,
            #"{"type":"ready","version":2}x"#, #"{"type":"hide","seq":}"#,
            plain + "\r", plain
        ]
        var stream = IosKeyboardEventStream()
        var events: [IosKeyboardEvent] = []
        let expected = cases.compactMap { IosKeyboardEvent.decode(line: Data($0.utf8)) }
        let packet = Data((cases.joined(separator: "\n") + "\n").utf8)
        stream.feed(packet) { events.append($0) }
        #expect(events == expected)
    }

    @Test func aNewConnectionDoesNotFinishAnOldLine() {
        var stream = IosKeyboardEventStream()
        var events: [IosKeyboardEvent] = []
        stream.feed(Data(#"{"type":"hide","seq":"#.utf8)) { events.append($0) }
        stream = IosKeyboardEventStream()
        stream.feed(Data(("1}\n" + #"{"type":"ready","version":2}"# + "\n").utf8)) { events.append($0) }
        #expect(events == [.ready(version: 2)])
    }

    @Test func computesGuestKeyboardOverlapHeight() {
        let guestFrame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let keyboardFrame = CGRect(x: 0, y: 552, width: 393, height: 300)
        let guestPixels = CGSize(width: 1179, height: 2556)
        let height = IosKeyboardGeometry.guestKeyboardHeightPixels(
            keyboardFrame: keyboardFrame,
            guestViewFrame: guestFrame,
            guestPixelSize: guestPixels
        )
        #expect(height == 900)

        let noOverlap = IosKeyboardGeometry.guestKeyboardHeightPixels(
            keyboardFrame: CGRect(x: 0, y: 852, width: 393, height: 300),
            guestViewFrame: guestFrame,
            guestPixelSize: guestPixels
        )
        #expect(noOverlap == 0)
    }

    @Test func parsesShellHelpers() {
        #expect(IosKeyboardProtocol.bundledVersionCode == 2)
        #expect(IosKeyboardProtocol.installedVersionCode(from: "    versionCode=1 minSdk=30 targetSdk=35") == 1)
        #expect(IosKeyboardProtocol.installedVersionCode(from: "    versionCode=2 minSdk=30 targetSdk=35") == 2)
        #expect(IosKeyboardProtocol.installedVersionCode(from: "") == nil)
        #expect(IosKeyboardProtocol.parseDefaultIme(from: "com.android.inputmethod.latin/.LatinIME\n") == "com.android.inputmethod.latin/.LatinIME")
        #expect(IosKeyboardProtocol.parseDefaultIme(from: "null\n") == nil)
        let picked = IosKeyboardProtocol.pickFallbackIme(from: "com.kernarium.andarium.ime/.AndariumImeService\ncom.android.inputmethod.latin/.LatinIME\n")
        #expect(picked == "com.android.inputmethod.latin/.LatinIME")
    }

    @Test func retryBackoffDoublesUpToMaximumAndResets() {
        var backoff = IosKeyboardRetryBackoff(initial: 1.2, maximum: 6.0)
        #expect(backoff.next() == 1.2)
        #expect(backoff.next() == 2.4)
        #expect(backoff.next() == 4.8)
        #expect(backoff.next() == 6.0)
        #expect(backoff.next() == 6.0)

        backoff.reset()
        #expect(backoff.next() == 1.2)
    }
}
