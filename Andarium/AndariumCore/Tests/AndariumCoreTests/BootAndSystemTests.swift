// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

struct ConsoleScannerTests {
    @Test func findsTheMilestonesInOrder() {
        var scanner = ConsoleScanner()
        let text = """
            [    0.000000] Linux version 6.18.54-g4bcc3653b86a (clang) #1 SMP
            [    1.2] init: init first stage started!
            [    9.3] init: starting service 'surfaceflinger'...
            [   22.9] init: processing action (sys.boot_completed=1) from (/system/etc/init/hw/init.rc:1)

            """
        #expect(scanner.feed(text) == [.kernelRunning, .androidStarting, .screenStarting, .ready])
    }

    @Test func recoveryIsReadyWhenItsServiceStarts() {
        var scanner = ConsoleScanner()
        let text = """
            [    0.000000] Linux version 6.18.54-g4bcc3653b86a (clang) #1 SMP
            [    0.6] init: init first stage started!
            [    0.8] init: starting service 'recovery'...

            """
        #expect(scanner.feed(text) == [.kernelRunning, .androidStarting, .ready])
    }

    @Test func onlyAndroidItselfCompletesABoot() {
        var scanner = ConsoleScanner()
        _ = scanner.feed("[    0.8] init: starting service 'recovery'...\n")
        #expect(scanner.bootCompletedCount == 0)
        _ = scanner.feed("[   22.9] init: processing action (sys.boot_completed=1) from (/x:1)\n")
        #expect(scanner.bootCompletedCount == 1)
        _ = scanner.feed("[   99.9] init: processing action (sys.boot_completed=1) from (/x:1)\n")
        #expect(scanner.bootCompletedCount == 2)
    }

    @Test func initsRecordOfAnAcceptedShutdownIsAndroidBeginningToGoDown() {
        var scanner = ConsoleScanner()
        _ = scanner.feed("[   22.9] init: processing action (sys.boot_completed=1) from (/x:1)\n")
        #expect(scanner.shutdownStartedCount == 0)
        // init says that it received the request before it has judged it, and that it began the shutdown after.
        _ = scanner.feed("[  127.889770][   T84] init: Received sys.powerctl='shutdown,' from pid: 571 (system_server)\n")
        #expect(scanner.shutdownStartedCount == 0, "a request that init has not accepted is no shutdown yet")
        _ = scanner.feed("[  127.890463][    T1] init: Got shutdown_command 'shutdown,' Calling HandlePowerctlMessage()\n")
        #expect(scanner.shutdownStartedCount == 0)
        // Split anywhere, as the console arrives.
        _ = scanner.feed("[  127.890500][    T1] init: Clear action queue and start sh")
        #expect(scanner.shutdownStartedCount == 0)
        _ = scanner.feed("utdown trigger\n[  127.890900][    T1] init: Entering shutdown mode\n")
        #expect(scanner.shutdownStartedCount == 1)
        // A restart says the same.
        _ = scanner.feed("[   99.1][    T1] init: Clear action queue and start shutdown trigger\n")
        #expect(scanner.shutdownStartedCount == 2)
    }

    @Test func theRecordOfAShutdownIsOneWhereverTheConsoleSplitsIt() {
        let bytes = Array("[  127.890500][    T1] init: Clear action queue and start shutdown trigger\r\n".utf8)
        for cut in 0...bytes.count {
            var scanner = ConsoleScanner()
            _ = scanner.feed(Data(bytes[..<cut]))
            _ = scanner.feed(Data(bytes[cut...]))
            #expect(scanner.shutdownStartedCount == 1, "cut at \(cut)")
        }
    }

    @Test func aPowerRequestThatInitRefusesIsNoShutdown() {
        let refusals = [
            // The property service refuses it (a shell may write the property, and init has no userspace reboot).
            """
            [  127.889770][   T84] init: Received sys.powerctl='reboot,userspace' from pid: 571 (sh)
            [  127.889900][   T84] init: Unable to set property 'sys.powerctl' from uid:2000 gid:2000 pid:571: \
            Userspace reboot is deprecated.

            """,
            // init's main loop does not know the command.
            """
            [  127.889770][   T84] init: Received sys.powerctl='foo' from pid: 571 (sh)
            [  127.890110][    T1] init: Got shutdown_command 'foo' Calling HandlePowerctlMessage()
            [  127.890230][    T1] init: powerctl: unrecognized command 'foo'

            """,
        ]
        for text in refusals {
            var scanner = ConsoleScanner()
            _ = scanner.feed("[   22.9] init: processing action (sys.boot_completed=1) from (/x:1)\n")
            _ = scanner.feed(text)
            #expect(scanner.shutdownStartedCount == 0, "\(text)")
        }
    }

    @Test func onlyInitsOwnWholeLineIsTheRecordOfAShutdown() {
        let record = "init: Clear action queue and start shutdown trigger"
        let others = [
            // Another writer that quotes the words, or says more after them.
            "[   12.0][  T412] some_service: \(record)\n",
            "[   12.0][    T1] init: said \(record)\n",
            "[   12.0][    T1] \(record), or so it says\n",
            "\(record) and more\n",
            "[   12.0][    T1] init: Received sys.powerctl='\(record)' from pid: 1 (sh)\n",
            "log \(record)\n",
            "Clear action queue and start shutdown trigger\n",
            "[   12.0][    T1] init: Entering shutdown mode\n",
        ]
        for text in others {
            var scanner = ConsoleScanner()
            _ = scanner.feed(text)
            #expect(scanner.shutdownStartedCount == 0, "\(text)")
        }
        // Its own, with the kernel's prefix or without it.
        for text in ["[   12.0][    T1] \(record)\n", "\(record)\r\n", "[  12.0] \(record)\n"] {
            var scanner = ConsoleScanner()
            _ = scanner.feed(text)
            #expect(scanner.shutdownStartedCount == 1, "\(text)")
        }
    }

    /// What init prints when the framework restarts without a new kernel, as an Android 17 guest printed it when the
    /// watchdog killed system_server: the zygote's death, the start of both zygotes, and the completion again.
    private static let frameworkRestart = """
        [  233.397900][    T1] init: Service 'zygote' (pid 431) received SIGKILL
        [  233.516508][    T1] init: starting service 'zygote_secondary'...
        [  233.516831][    T1] init: Created socket '/dev/socket/zygote_secondary', mode 660, user 0, group 1000
        [  233.521215][    T1] init: starting service 'zygote'...
        [  233.521474][    T1] init: Created socket '/dev/socket/zygote', mode 660, user 0, group 1000
        [  233.529751][    T1] init: ... started service 'zygote' has pid 1869
        [  246.097268][ T2558] apexd: markBootCompleted() received by ApexService
        [  246.113188][    T1] init: processing action (sys.boot_completed=1) from (/system/etc/init/hw/init.rc:1281)

        """

    @Test func initsStartOfTheZygoteIsOneReportOfItsOwnBeforeTheCompletionThatFollowsIt() {
        var scanner = ConsoleScanner()
        let reports = scanner.reports(feeding: Self.frameworkRestart)
        #expect(scanner.zygoteStartedCount == 1)
        #expect(reports.map(\.zygoteStarted) == [true, false, false])
        // apexd's line completes the boot; init's own line after it is the same boot's.
        #expect(reports.map(\.bootCompleted) == [false, true, false])
        // The start is no milestone and no completion: a boot's first start comes before it.
        #expect(reports[0].milestone == nil && !reports[0].bootCompleted)
    }

    @Test func onlyInitsOwnWholeLineIsTheStartOfTheZygote() {
        let record = "init: starting service 'zygote'..."
        let others = [
            "[   12.0][    T1] init: starting service 'zygote_secondary'...\n",
            "[   12.0][    T1] init: starting service 'webview_zygote'...\n",
            "[   12.0][    T1] init: Created socket '/dev/socket/zygote', mode 660, user 0, group 1000\n",
            "[   12.0][    T1] init: ... started service 'zygote' has pid 1869\n",
            "[   12.0][    T1] init: Service 'zygote' (pid 431) received SIGKILL\n",
            "[   12.0][  T412] some_service: \(record)\n",
            "[   12.0][    T1] init: said \(record)\n",
            "\(record) and more\n",
            "log \(record)\n",
        ]
        for text in others {
            var scanner = ConsoleScanner()
            _ = scanner.feed(text)
            #expect(scanner.zygoteStartedCount == 0, "\(text)")
        }
        for text in ["[   12.0][    T1] \(record)\n", "\(record)\r\n", "[  12.0] \(record)\n"] {
            var scanner = ConsoleScanner()
            _ = scanner.feed(text)
            #expect(scanner.zygoteStartedCount == 1, "\(text)")
        }
    }

    @Test func theStartOfTheZygoteIsOneWhereverTheConsoleSplitsItAndComesInTheOrderOfTheLines() {
        let completion = "[   22.9][    T1] init: processing action (sys.boot_completed=1) from (/x:1)\n"
        let start = "[  233.5][    T1] init: starting service 'zygote'...\n"
        func names(_ reports: [ConsoleScanner.Report]) -> [String] {
            reports.flatMap { report -> [String] in
                (report.bootCompleted ? ["up"] : []) + (report.zygoteStarted ? ["zygote"] : [])
            }
        }
        let text = completion + start + completion
        var oneRead = ConsoleScanner()
        #expect(names(oneRead.reports(feeding: Data(text.utf8))) == ["up", "zygote", "up"])
        var byteByByte = ConsoleScanner()
        #expect(text.utf8.flatMap { names(byteByByte.reports(feeding: Data([$0]))) } == ["up", "zygote", "up"])
        #expect(byteByByte.zygoteStartedCount == 1)
    }

    @Test func theReportsOfTwoLinesComeInTheOrderOfTheLinesWhateverTheChunking() {
        let completion = "[   22.9][    T1] init: processing action (sys.boot_completed=1) from (/x:1)\n"
        let record = "[  127.9][    T1] init: Clear action queue and start shutdown trigger\n"
        func names(_ reports: [ConsoleScanner.Report]) -> [String] {
            reports.flatMap { report -> [String] in
                (report.bootCompleted ? ["up"] : []) + (report.shutdownStarted ? ["down"] : [])
            }
        }
        for (lines, expected) in [([completion, record], ["up", "down"]), ([record, completion], ["down", "up"])] {
            var oneRead = ConsoleScanner()
            #expect(names(oneRead.reports(feeding: Data(lines.joined().utf8))) == expected)
            var twoReads = ConsoleScanner()
            #expect(lines.flatMap { names(twoReads.reports(feeding: Data($0.utf8))) } == expected)
            var byteByByte = ConsoleScanner()
            #expect(lines.joined().utf8.flatMap { names(byteByByte.reports(feeding: Data([$0]))) } == expected)
        }
        // A line reports one thing: the completion is a milestone, the record is none.
        var scanner = ConsoleScanner()
        let reports = scanner.reports(feeding: completion + record)
        #expect(reports.count == 2 && reports[0].milestone == .ready && reports[1].milestone == nil)
    }

    @Test func apexdsReportThatTheSystemBootedCompletesTheBootToo() {
        let apex = "[   22.8] apexd: markBootCompleted() received by ApexService\n"
        let initLine = "[   22.9] init: processing action (sys.boot_completed=1) from (/x:1)\n"
        // On its own, as when a restart comes between the two lines.
        var scanner = ConsoleScanner()
        _ = scanner.feed("[    0.6] init: init first stage started!\n")
        #expect(scanner.bootCompletedCount == 0)
        #expect(scanner.feed(apex) == [.ready] && scanner.bootCompletedCount == 1)
        // A boot that says both counts once, in either order.
        _ = scanner.feed(initLine)
        #expect(scanner.bootCompletedCount == 1)
        _ = scanner.feed("[    0.0] Linux version 6.18.54 (clang)\n")
        _ = scanner.feed(initLine)
        _ = scanner.feed(apex)
        #expect(scanner.bootCompletedCount == 2)
        // The next boot counts again.
        _ = scanner.feed("[    0.0] Linux version 6.18.54 (clang)\n")
        _ = scanner.feed(apex)
        _ = scanner.feed(initLine)
        #expect(scanner.bootCompletedCount == 3)
    }

    /// A boot that began without a banner the scanner could read (the app
    /// tells it at the guest's restart) counts its own completion.
    @Test func aRestartBeginsABootEvenWhenTheConsolePrintsNoBanner() {
        let apex = "[   22.8] apexd: markBootCompleted() received by ApexService\n"
        let initLine = "[   22.9] init: processing action (sys.boot_completed=1) from (/x:1)\n"
        var scanner = ConsoleScanner()
        _ = scanner.feed(apex)
        #expect(scanner.bootCompletedCount == 1)
        scanner.beginBoot()
        _ = scanner.feed(initLine)
        #expect(scanner.bootCompletedCount == 2)
        // The old boot's unfinished line is not the next one's beginning.
        var cut = ConsoleScanner()
        _ = cut.feed("[    1.0] init: processing action (sys.boot_")
        cut.beginBoot()
        _ = cut.feed("completed=1) from (/x:1)\n")
        #expect(cut.bootCompletedCount == 0)
        // The counts only grow.
        #expect(scanner.recoveryStartedCount == 0)
    }

    @Test func theBootTrackerOfTheAppAgreesWithTheRuntimeOnWhatCompletesABoot() {
        var scanner = ConsoleScanner()
        var tracker = BootTracker()
        let seen = scanner.feed(
            "init: init first stage started!\napexd: markBootCompleted() received by ApexService\n")
        for milestone in seen { tracker.reach(milestone, atSeconds: 25) }
        #expect(tracker.isReady && scanner.bootCompletedCount == 1)
    }

    @Test func theRecoveryImageIsCountedApartFromAnAndroidBoot() {
        var scanner = ConsoleScanner()
        _ = scanner.feed("[    0.8] init: starting service 'recovery'...\n")
        #expect(scanner.recoveryStartedCount == 1 && scanner.bootCompletedCount == 0)
        _ = scanner.feed("[   22.9] init: processing action (sys.boot_completed=1) from (/x:1)\n")
        #expect(scanner.recoveryStartedCount == 1 && scanner.bootCompletedCount == 1)
        _ = scanner.feed("[    1.2] init: starting service 'recovery-persist'...\n")
        #expect(scanner.recoveryStartedCount == 1)
    }

    @Test func aLineSplitAcrossChunksIsStillFound() {
        var scanner = ConsoleScanner()
        #expect(scanner.feed("Linux ver").isEmpty)
        #expect(scanner.feed("sion 6.18.54\r\ninit: init first") == [.kernelRunning])
        #expect(scanner.feed(" stage started!\n") == [.androidStarting])
    }

    @Test func aMarkerInsideAnotherWordIsNotAMilestone() {
        var scanner = ConsoleScanner()
        #expect(scanner.feed("this is not Linux version output\n").isEmpty)
        #expect(scanner.feed("init: init first stage started\n").isEmpty)
    }

    @Test func anOverlongLineIsDroppedWithoutLosingTheNextChunk() {
        var scanner = ConsoleScanner()
        let padding = String(repeating: "x", count: ConsoleScanner.maximumLine)
        #expect(scanner.feed("init: init first stage started! \(padding)\n").isEmpty)
        #expect(scanner.feed("Linux version 6.18\n") == [.kernelRunning])
    }

    @Test func combinedAndNonASCIILinesKeepIndependentSignalsAndTheirPriority() {
        var scanner = ConsoleScanner(retainOutput: true)
        let combined = "Linux version 1 init: starting service 'recovery' processing action (sys.boot_completed=1)"
        let first = scanner.reports(feeding: combined + "\r\n")
        #expect(first.map(\.milestone) == [.ready])
        #expect(first.map(\.recoveryStarted) == [true])
        // A banner resets the completion count for this boot even on a line
        // which also advances the screen to the ready milestone.
        #expect(scanner.bootCompletedCount == 0)
        let chunk = "[启动] init: starting service 'zygote'... \t\n服务 processing action (sys.boot_completed=1)\n"
        let reports = scanner.reports(feeding: Data(chunk.utf8))
        #expect(reports.map(\.zygoteStarted) == [true, false])
        #expect(reports.map(\.bootCompleted) == [false, true])
        #expect(scanner.shutdownStartedCount == 0)
        #expect(scanner.outputTail.hasPrefix(combined + "\n"))
    }

    @Test func dataIsDecodedAsUTF8() {
        var scanner = ConsoleScanner()
        #expect(scanner.feed(Data("Linux version 6.18\n".utf8)) == [.kernelRunning])
    }
}

struct BootTrackerTests {
    @Test func progressOnlyMovesForward() {
        var tracker = BootTracker()
        #expect(tracker.milestone == .starting)
        let advanced = tracker.reach(.androidStarting, atSeconds: 12)
        let backwards = tracker.reach(.kernelRunning, atSeconds: 13)
        let again = tracker.reach(.androidStarting, atSeconds: 14)
        #expect(advanced)
        #expect(!backwards)
        #expect(!again)
        #expect(tracker.milestone == .androidStarting)
        #expect(tracker.reached[.androidStarting] == 12)
        #expect(!tracker.isReady)
        let ready = tracker.reach(.ready, atSeconds: 40)
        #expect(ready)
        #expect(tracker.isReady)
    }
}

extension BootTrackerTests {
    @Test func aRecoveryBootIsKnownOnceTheConsoleShowsIt() {
        var tracker = BootTracker()
        #expect(!tracker.recovery)
        tracker.noteRecovery()
        _ = tracker.reach(.ready, atSeconds: 9)
        #expect(tracker.recovery && tracker.isReady)
        tracker.restart()
        #expect(!tracker.recovery && !tracker.isReady)
    }
}

struct SystemInfoTests {
    private let manifest = """
        {
          "acceptance": "accepted",
          "android": {
            "build_id": "CP2A.260605.016", "build_number": 1793463711, "major": 17, "sdk": 37,
            "security_patch": "2026-10-01"
          },
          "inventory": [
            { "path": "guest/system.img", "role": "system-disk", "size": 1070096384 },
            { "path": "boot/kernel-command-line.txt", "role": "kernel-command-line", "size": 1332 }
          ],
          "kernel": { "page_size": 4096, "release": "6.18.54-g4bcc3653b86a" },
          "product_family": "lineage-24-mainline-6.18-4k",
          "release_id": "20261031-los24-r4"
        }
        """

    private let britishEnglish = Locale(identifier: "en_GB")

    @Test func readsTheReleaseManifest() throws {
        let info = try SystemInfo(manifest: Data(manifest.utf8), appVersion: "1.0 (1)", locale: britishEnglish)
        #expect(info.version == "17")
        #expect(info.release == "20261031-los24-r4")
        #expect(info.buildLabel == "r4 (2026-10-31)")
        #expect(info.buildID == "CP2A.260605.016")
        #expect(info.kernel == "Linux 6.18.54")
        #expect(info.architecture == "arm64, 4 KiB pages")
        #expect(info.securityPatch == "1 October 2026")
        #expect(info.appVersion == "1.0 (1)")
        // A release published before the ABI list was recorded has none.
        #expect(info.abis.isEmpty)
    }

    /// The manifest records the kernel the image was qualified with; the
    /// application can carry a newer one, which is the one it runs.
    @Test func theKernelNamedIsTheOneTheApplicationCarries() throws {
        let info = try SystemInfo(
            manifest: Data(manifest.utf8), appVersion: "1.0 (1)", packagedKernel: "6.18.99-gfeedface0000",
            locale: britishEnglish)
        #expect(info.kernel == "Linux 6.18.99")
        // Every other field is the manifest's.
        var expected = try SystemInfo(manifest: Data(manifest.utf8), appVersion: "1.0 (1)", locale: britishEnglish)
        expected.kernel = "Linux 6.18.99"
        #expect(info == expected)
        let report = RunEnd(result: 0).report(appVersion: "1", system: info, guest: nil, uptimeSeconds: nil)
        #expect(report.contains("Linux 6.18.99 \u{b7} "), "\(report)")
        #expect(!report.contains("6.18.54"), "\(report)")
    }

    @Test func hostSpeechNeedsAVersionOneOffer() throws {
        let missing = try SystemInfo(manifest: Data(manifest.utf8), appVersion: "1")
        #expect(!missing.supportsHostSpeech)
        let offers: [(String, Int?)] = [
            ("1", 1), ("2", 2), ("9", 9), ("0", nil), ("10", nil),
            ("true", nil), ("1.5", nil), ("\"1\"", nil), ("null", nil),
        ]
        for (value, parsed) in offers {
            let withSpeech = manifest.replacingOccurrences(
                of: "\"major\": 17", with: "\"major\": 17, \"speech\": \(value)")
            let info = try SystemInfo(manifest: Data(withSpeech.utf8), appVersion: "1")
            #expect(info.speech == parsed)
            #expect(info.supportsHostSpeech == (parsed == 1))
        }
    }

    @Test func theAbiListComesFromTheManifestInTheImagesOrder() throws {
        let listed = manifest.replacingOccurrences(
            of: "\"security_patch\": \"2026-10-01\"",
            with: "\"security_patch\": \"2026-10-01\", \"abi_list\": [\"arm64-v8a\", \"armeabi-v7a\", \"armeabi\"]"
        )
        let info = try SystemInfo(manifest: Data(listed.utf8), appVersion: "1")
        #expect(info.abis == ["arm64-v8a", "armeabi-v7a", "armeabi"])
        // Anything that is not a name is left out rather than shown.
        let odd = listed.replacingOccurrences(of: "\"armeabi\"]", with: "\"\", 7]")
        #expect(try SystemInfo(manifest: Data(odd.utf8), appVersion: "1").abis == ["arm64-v8a", "armeabi-v7a"])
    }

    @Test func theSecurityPatchIsWordedOrLeftOut() throws {
        let odd = manifest.replacingOccurrences(of: "2026-10-01", with: "October")
        #expect(try SystemInfo(manifest: Data(odd.utf8), appVersion: "1").securityPatch == nil)
        let december = manifest.replacingOccurrences(of: "2026-10-01", with: "2026-12-05")
        #expect(try SystemInfo(manifest: Data(december.utf8), appVersion: "1", locale: britishEnglish).securityPatch == "5 December 2026")
        // A day the month does not have is no date.
        let impossible = manifest.replacingOccurrences(of: "2026-10-01", with: "2026-02-31")
        #expect(try SystemInfo(manifest: Data(impossible.utf8), appVersion: "1").securityPatch == nil)
    }

    @Test func theSecurityPatchIsWrittenAsThePersonsLanguageWritesADay() throws {
        for (identifier, written) in [
            ("en_US", "October 1, 2026"), ("ja_JP", "2026年10月1日"), ("zh_CN", "2026年10月1日"),
            ("zh_TW", "2026年10月1日"),
        ] {
            let info = try SystemInfo(manifest: Data(manifest.utf8), appVersion: "1", locale: Locale(identifier: identifier))
            #expect(info.securityPatch == written, "\(identifier)")
        }
    }

    /// The manifest `Andarium/scripts/stage-system-image.py --unsigned-proof`
    /// stages for a developer build
    /// (`tests/unit/andarium/fixtures/staged-unsigned-proof-manifest.json`,
    /// which that script's test compares its output with): the application
    /// reads it as any release's, and names the proof by its ID as it is.
    @Test func aStagedUnsignedProofIsReadAsAnyRelease() throws {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<5 { url.deleteLastPathComponent() }
        url.append(path: "tests/unit/andarium/fixtures/staged-unsigned-proof-manifest.json")
        let staged = try Data(contentsOf: url)
        let info = try SystemInfo(manifest: staged, appVersion: "1.0 (1)", locale: britishEnglish)
        #expect(info.version == "17")
        #expect(info.release == "unsigned-proof-ff1")
        #expect(info.buildLabel == "unsigned-proof-ff1")
        #expect(info.buildID == "CP2A.260101.001")
        #expect(info.kernel == "Linux 6.18.99")
        #expect(info.architecture == "arm64, 4 KiB pages")
        #expect(info.securityPatch == "1 October 2026")

        let layout = """
            { "system_disk": { "sha256": "\(String(repeating: "a", count: 64))" },
              "data_disk": { "layout_version": 1, "capacity_gib": { "minimum": 4, "default": 8, "maximum": 128 } } }
            """
        let identity = try ReleaseIdentity(manifest: staged, layout: Data(layout.utf8))
        #expect(identity.releaseID == "unsigned-proof-ff1")
        #expect(identity.buildNumber == 29)
        #expect(identity.buildFingerprint.hasSuffix(":user/test-keys"))
        #expect(identity.securityPatch == "2026-10-01")
        #expect(identity.isUnsignedProof)
    }

    @Test func aMissingFieldNamesItself() {
        let broken = manifest.replacingOccurrences(of: "\"release_id\": \"20261031-los24-r4\"", with: "\"release_id\": \"\"")
        #expect(throws: SystemInfo.ManifestError.missing("release_id")) {
            try SystemInfo(manifest: Data(broken.utf8), appVersion: "1")
        }
        #expect(throws: SystemInfo.ManifestError.malformed) {
            try SystemInfo(manifest: Data("[1]".utf8), appVersion: "1")
        }
    }

    @Test func aFamilyThatIsNotLineageIsRefused() {
        let other = manifest.replacingOccurrences(of: "lineage-24-mainline-6.18-4k", with: "aosp-17-mainline")
        #expect(throws: SystemInfo.ManifestError.missing("product_family")) {
            try SystemInfo(manifest: Data(other.utf8), appVersion: "1")
        }
    }
}
