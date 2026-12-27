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
