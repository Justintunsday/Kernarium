// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import GuestHostCore

/// How far a boot has got, in the order a boot passes through it.
public enum BootMilestone: Int, Comparable, Sendable {
    /// The runtime has been asked to run the guest.
    case starting = 0
    /// The kernel is running.
    case kernelRunning
    /// Android's init has taken over.
    case androidStarting
    /// Android's graphics service has started, so the display is about to
    /// have content.
    case screenStarting
    /// Android has finished booting, or Recovery is up: the guest has
    /// something to show.
    case ready

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Finds boot milestones in the guest's console output.
///
/// This reads the console because the runtime reports no boot events yet;
/// when it does, the events replace this scanner and nothing else changes.
/// The console arrives in chunks that split lines anywhere, so the scanner
/// keeps the unfinished line.
public struct ConsoleScanner: Sendable {
    /// A line longer than this is dropped: no marker is that long.
    static let maximumLine = ConsoleLineSplitter.maximumLineBytes

    private var lines = ConsoleLineSplitter()
    private let retainOutput: Bool
    private var quote: ConsoleQuote?
    /// Up to 4 KiB of whole lines from this boot. A line the scanner drops
    /// cannot displace the last lines that could be quoted and masked.
    public var outputTail: String { quote.map { String(decoding: $0.tail, as: UTF8.self) } ?? "" }
    /// How many boots Android has reported finished: init's
    /// `sys.boot_completed=1` or, a moment before it, apexd's report that the
    /// system booted (the runtime's console signal accepts both, so a restart
    /// asked for between them still ends a boot that completed). A boot that
    /// says both counts once. Recovery never does, so only a count past zero
    /// says Android itself booted.
    public private(set) var bootCompletedCount = 0
    /// The boot under way has counted its completion, and apexd's was the line
    /// that did (init's then confirms it and counts nothing more).
    private var completedByApex = false
    private var completionCounted = false
    /// How many times the recovery image has started its service. A start the
    /// person asked for in the launch knows it is a recovery boot; one the
    /// guest asks for itself (`adb reboot recovery`, the menu of the recovery
    /// image's own) is known only by this line.
    public private(set) var recoveryStartedCount = 0
    /// How many times Android has begun to power off or restart: init's own record that it accepted the request
    /// and began the shutdown (`shutdownRecord`). It comes before init stops the system's services (adbd among
    /// them) and the kernel goes down. The line init prints when it receives the request says nothing of that:
    /// init prints it before it has judged the value, and refuses some.
    public private(set) var shutdownStartedCount = 0
    /// How many times init has started the zygote (`zygoteStartRecord`). A boot's first start comes before its
    /// completion; one after it is the framework restarting without a new kernel (the watchdog's kill of
    /// system_server, a rooted guest's soft reboot), which builds Android's services anew and completes again.
    public private(set) var zygoteStartedCount = 0

    /// What one console line reports, for the lines that report anything.
    public struct Report: Equatable, Sendable {
        /// The boot milestone the line completes.
        public var milestone: BootMilestone?
        /// The line is a boot completion that counts (`bootCompletedCount`).
        public var bootCompleted = false
        /// The line is the recovery image starting its service.
        public var recoveryStarted = false
        /// The line is init's record of a shutdown it accepted.
        public var shutdownStarted = false
        /// The line is init's record of starting the zygote.
        public var zygoteStarted = false

        var isEmpty: Bool { self == Report() }
    }

    public init(retainOutput: Bool = false) {
        self.retainOutput = retainOutput
        quote = retainOutput ? ConsoleQuote() : nil
    }

    /// The milestones the text completes, in order of appearance.
    public mutating func feed(_ text: String) -> [BootMilestone] {
        reports(feeding: text).compactMap(\.milestone)
    }

    public mutating func feed(_ data: Data) -> [BootMilestone] {
        reports(feeding: data).compactMap(\.milestone)
    }

    /// What the lines the text completes report, one entry per line that reports anything, in the order of the
    /// lines: a reader that acts on a boot's completion and on its shutdown gets them in the order they happened,
    /// whatever the chunk boundaries.
    public mutating func reports(feeding data: Data) -> [Report] {
        quote?.feed(data)
        return scan(String(decoding: data, as: UTF8.self))
    }

    public mutating func reports(feeding text: String) -> [Report] {
        quote?.feed(text.utf8)
        return scan(text)
    }

    private mutating func scan(_ text: String) -> [Report] {
        // Move the splitter out while the line callback updates this scanner.
        var splitter = ConsoleLineSplitter()
        swap(&splitter, &lines)
        var found: [Report] = []
        splitter.feed(text) { line in
            guard !line.isEmpty else { return }
            let report = scanLine(line)
            if !report.isEmpty { found.append(report) }
        }
        swap(&splitter, &lines)
        return found
    }

    private mutating func scanLine(_ line: String) -> Report {
        // All markers are ASCII. Preserve Foundation's matching rules
        // when a line has any non-ASCII text.
        let ascii = line.utf8.allSatisfy { $0 < 0x80 }
        func contains(_ marker: String) -> Bool {
            guard ascii else { return line.contains(marker) }
            return Self.containsASCII(marker, in: line)
        }
        let kernel = line.hasPrefix("Linux version ") || contains("] Linux version ")
        let boot = contains(Self.bootCompletedLine)
        let apex = contains(Self.apexCompletedLine)
        let hasInit = !ascii || contains("init: ")
        let recovery = hasInit && contains(Self.recoveryLine)

        var report = Report()
        if boot || apex || recovery {
            report.milestone = .ready
        } else if hasInit && contains("init: starting service 'surfaceflinger'") {
            report.milestone = .screenStarting
        } else if hasInit && contains("init: init first stage started!") {
            report.milestone = .androidStarting
        } else if kernel {
            report.milestone = .kernelRunning
        }
        let completed = bootCompletedCount
        noteCompletion(kernel: kernel, boot: boot, apex: apex)
        report.bootCompleted = bootCompletedCount > completed
        if recovery {
            recoveryStartedCount += 1
            report.recoveryStarted = true
        }
        if hasInit && Self.isRecord(line, Self.shutdownRecord) {
            shutdownStartedCount += 1
            report.shutdownStarted = true
        }
        if hasInit && Self.isRecord(line, Self.zygoteStartRecord) {
            zygoteStartedCount += 1
            report.zygoteStarted = true
        }
        return report
    }

    /// Search the short fixed markers in an ASCII line without bridging
    /// to Foundation. The buffer is borrowed only for the duration of the search.
    private static func containsASCII(_ marker: String, in line: String) -> Bool {
        return line.utf8.withContiguousStorageIfAvailable { bytes in
            var pattern = marker
            return pattern.withUTF8 { needle in
                guard let first = needle.first else { return false }
                let limit = bytes.count - needle.count
                guard limit >= 0 else { return false }
                for i in 0...limit where bytes[i] == first {
                    if bytes[i...].starts(with: needle) { return true }
                }
                return false
            }
        } ?? line.contains(marker)
    }

    private struct ConsoleQuote: Sendable {
        var tail: [UInt8] = []
        private var line: [UInt8] = []
        private var discarding = false

        /// Match FixedText::printable_text for console bytes. In particular,
        /// CR separates milestone lines but must not split a value we mask.
        mutating func feed(_ bytes: some Sequence<UInt8>) {
            for byte in bytes {
                switch byte {
                case 0x0d: continue
                case 0x0a:
                    if !discarding { keepLine() }
                    line.removeAll(keepingCapacity: true)
                    discarding = false
                default:
                    if discarding { continue }
                    if line.count == ConsoleScanner.maximumLine - 1 {
                        discarding = true
                    } else {
                        line.append(byte == 0x09 || (0x20..<0x7f).contains(byte) ? byte : 0x3f)
                    }
                }
            }
        }

        private mutating func keepLine() {
            let excess = tail.count + line.count + 1 - ConsoleScanner.maximumLine
            if excess > 0, let end = tail.dropFirst(excess - 1).firstIndex(of: 0x0a) {
                tail.removeFirst(end + 1)
            }
            tail.append(contentsOf: line)
            tail.append(0x0a)
        }
    }

    /// The boot screen closed. Release the quote while continuing to
    /// recognise running-session events such as Android's accepted shutdown.
    public mutating func stopKeepingOutput() { quote = nil }

    /// The guest restarted itself in place: what follows is another boot's.
    /// The line the old boot left unfinished and what it counted of its own
    /// completion are dropped, so a banner the console did not print does not
    /// leave the next boot's completion looking like the old one's. The counts
    /// only grow, as a reader that compares them expects.
    public mutating func beginBoot() {
        lines.reset()
        quote = retainOutput ? ConsoleQuote() : nil
        completedByApex = false
        completionCounted = false
    }

    /// Counts the completion a line reports. The kernel's banner is a new
    /// boot, which has counted nothing yet.
    private mutating func noteCompletion(kernel: Bool, boot: Bool, apex: Bool) {
        if kernel {
            completedByApex = false
            completionCounted = false
        } else if boot {
            if completedByApex {
                completedByApex = false
            } else {
                bootCompletedCount += 1
            }
            completionCounted = true
        } else if apex, !completionCounted {
            bootCompletedCount += 1
            completionCounted = true
            completedByApex = true
        }
    }

    static let bootCompletedLine = "processing action (sys.boot_completed=1)"
    static let apexCompletedLine = "apexd: markBootCompleted() received by ApexService"
    static let recoveryLine = "init: starting service 'recovery'"
    /// What init prints, as its own line, when it has accepted a request to power off or restart and begins the
    /// shutdown (`HandlePowerctlMessage`).
    static let shutdownRecord = "init: Clear action queue and start shutdown trigger"
    /// What init prints, as its own line, when it starts the 64-bit zygote (the secondary zygote has its own name).
    static let zygoteStartRecord = "init: starting service 'zygote'..."

    /// Whether `line` is `record` and nothing else, as init prints it: with the kernel's prefix (bracketed
    /// groups and a space) or none. A service that quotes the words, or says more after them, does not match.
    static func isRecord(_ line: String, _ record: String) -> Bool {
        var rest = Substring(line)
        while let last = rest.last, last == " " || last == "\t" { rest.removeLast() }
        guard rest.hasSuffix(record) else { return false }
        var prefix = rest.dropLast(record.count)
        if prefix.isEmpty { return true }
        guard prefix.last == " " else { return false }
        prefix.removeLast()
        guard !prefix.isEmpty else { return false }
        while !prefix.isEmpty {
            guard prefix.first == "[", let close = prefix.firstIndex(of: "]") else { return false }
            prefix = prefix[prefix.index(after: close)...]
        }
        return true
    }
}

/// The boot's progress, monotonic: a milestone never moves it back.
public struct BootTracker: Equatable, Sendable {
    public private(set) var milestone: BootMilestone = .starting
    public private(set) var reached: [BootMilestone: Int] = [.starting: 0]

    public init() {}

    /// Records `milestone` reached `seconds` into the boot. Returns whether
    /// it advanced.
    @discardableResult
    public mutating func reach(_ milestone: BootMilestone, atSeconds seconds: Int) -> Bool {
        guard milestone > self.milestone else { return false }
        self.milestone = milestone
        reached[milestone] = seconds
        return true
    }

    /// Whether the boot is the recovery image's, which the guest chose to
    /// boot (a start in the launch's recovery mode is a recovery boot from
    /// the first).
    public private(set) var recovery = false

    /// The console showed the recovery image start.
    public mutating func noteRecovery() { recovery = true }

    /// The boot screen has done its work: there is something of the guest's
    /// to show.
    public var isReady: Bool { milestone == .ready }

    /// A restarted guest boots again from the start.
    public mutating func restart() {
        self = BootTracker()
    }
}

/// Which of the boot screen's steps is under way, as the boot reaches its
/// milestones. Every boot has four: System image, Linux kernel, Storage and
/// the last (Startup, or Recovery), which stays under way from Android's init
/// until Android reports `sys.boot_completed` (or Recovery is up). `count` is
/// past the last. Preparing the guest's disk is the first step: it writes the
/// system the application carries.
///
/// A start with root that has to put the Magisk app in the guest has a fifth,
/// `rootAppStep`, which comes after Startup and is added only when Android's
/// boot is done and the guest says the app is to be installed; the four steps'
/// `count` is the same for every other start.
public enum BootSteps {
    public static let count = 4
    /// The index of the Magisk app step, and the number of steps of a start
    /// that has it.
    public static let rootAppStep = 4
    public static let countWithRootApp = 5

    /// The step's name in English, for the text a report carries (the screen
    /// has its own, in the person's language).
    public static func reportName(ofStep step: Int, recovery: Bool) -> String {
        switch step {
        case 0: "System image"
        case 1: "Linux kernel"
        case 2: "Storage"
        case rootAppStep: "Magisk app"
        default: recovery ? "Recovery" : "Startup"
        }
    }

    public static func current(preparingDisk: Bool, milestone: BootMilestone) -> Int {
        if preparingDisk { return 0 }
        switch milestone {
        case .starting: return 1
        case .kernelRunning: return 2
        case .androidStarting, .screenStarting: return 3
        case .ready: return count
        }
    }
}
