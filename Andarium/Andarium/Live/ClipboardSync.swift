// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import UIKit
import UniformTypeIdentifiers
import os

/// The device's pasteboard as the clipboard host and the setup use it.
/// `changeCount`, `numberOfItems` and `hasStrings` are metadata: they never read
/// content and never prompt. `readText` and `readFirstText` read content: the
/// first only for the key gate's `paste(_:)`, and the second only for a copy
/// that is sent by itself and in the setup. Each request to the system's
/// pasteboard service ends when the service answers and has no other bound, so
/// every call is made on the pasteboard's worker (`PasteboardWorker`), never on
/// the main thread.
nonisolated protocol ClipboardPasteboard: AnyObject, Sendable {
    var changeCount: Int { get }
    var numberOfItems: Int { get }
    var hasStrings: Bool { get }
    func readText() -> ClipboardFrame.Body?
    /// The text of the first item that has any, and whether an item has. iOS may ask the person about it, and the
    /// call then ends when the person has answered.
    func readFirstText() -> (hasText: Bool, body: ClipboardFrame.Body?)
    func write(_ body: ClipboardFrame.Body, options: ClipboardWriteOptions)
    func clear()
    /// The options of the write that left the pasteboard at `count`; none where this application did not make it.
    func ownWriteOptions(at count: Int) -> ClipboardWriteOptions
}

/// `UIPasteboard.general`, or the pasteboard a test gives it.
nonisolated final class SystemPasteboard: ClipboardPasteboard {
    /// Asked for at each use, on the thread that uses it: the main thread does not touch the system's pasteboard.
    private let named: @Sendable () -> UIPasteboard

    init() { named = { .general } }
    init(_ pasteboard: UIPasteboard) { named = { pasteboard } }

    private var pasteboard: UIPasteboard { named() }

    var changeCount: Int { pasteboard.changeCount }
    var numberOfItems: Int { pasteboard.numberOfItems }
    var hasStrings: Bool { pasteboard.hasStrings }

    /// Item zero only, for the key gate's paste; the Paste control takes the first item that has text
    /// (`ClipboardPasteLoad`).
    func readText() -> ClipboardFrame.Body? {
        let pasteboard = pasteboard
        let zero = IndexSet(integer: 0)
        return Self.body(
            types: pasteboard.types(forItemSet: zero)?.first ?? [],
            value: { pasteboard.values(forPasteboardType: $0, inItemSet: zero)?.first },
            html: { pasteboard.data(forPasteboardType: UTType.html.identifier, inItemSet: zero)?.first })
    }

    func readFirstText() -> (hasText: Bool, body: ClipboardFrame.Body?) {
        let pasteboard = pasteboard
        let types = pasteboard.types(forItemSet: nil) ?? []
        // No type at all for an item that holds text is iOS withholding them: an unreadable text, as an empty value.
        if types.allSatisfy(\.isEmpty) { return (true, nil) }
        guard let index = types.firstIndex(where: { $0.contains(where: Self.isPlainText) }) else { return (false, nil) }
        let item = IndexSet(integer: index)
        return (
            true,
            Self.body(
                types: types[index],
                value: { pasteboard.values(forPasteboardType: $0, inItemSet: item)?.first },
                html: { pasteboard.data(forPasteboardType: UTType.html.identifier, inItemSet: item)?.first })
        )
    }

    nonisolated private static func isPlainText(_ type: String) -> Bool {
        UTType(type)?.conforms(to: .plainText) == true
    }

    /// The copy of one item from what it offers: its types in the item's order, the value of one of them and the
    /// item's markup. The markup is read only for a copy with text: an empty copy takes the host's rows for it.
    nonisolated static func body(types: [String], value: (String) -> Any?, html: () -> Data?) -> ClipboardFrame.Body? {
        guard let textType = types.first(where: isPlainText),
            let plain = value(textType).flatMap({ text($0, declaredAs: textType) })
        else { return nil }
        guard !plain.isEmpty else { return ClipboardFrame.Body(plain: plain) }
        return ClipboardFrame.Body(plain: plain, html: html().flatMap { String(data: $0, encoding: .utf8) })
    }

    /// A string as it is; data in the encoding its type declares. The UTF-16 types honour a byte-order mark and
    /// otherwise take their own order: the external representation is big-endian, the plain type is the device's
    /// own. Any other text type is UTF-8.
    nonisolated static func text(_ value: Any, declaredAs type: String) -> String? {
        if let text = value as? String { return text }
        guard let data = value as? Data else { return nil }
        switch type {
        case UTType.utf16ExternalPlainText.identifier: return utf16(data, littleEndianWithoutMark: false)
        case UTType.utf16PlainText.identifier: return utf16(data, littleEndianWithoutMark: 1.littleEndian == 1)
        default: return String(data: data, encoding: .utf8)
        }
    }

    nonisolated private static func utf16(_ data: Data, littleEndianWithoutMark: Bool) -> String? {
        var littleEndian = littleEndianWithoutMark
        var units = data
        if data.starts(with: [0xFE, 0xFF]) {
            littleEndian = false
            units = Data(data.dropFirst(2))
        } else if data.starts(with: [0xFF, 0xFE]) {
            littleEndian = true
            units = Data(data.dropFirst(2))
        }
        // A stray byte is no text: Foundation would read the units before it and drop it.
        guard units.count.isMultiple(of: 2) else { return nil }
        return String(data: units, encoding: littleEndian ? .utf16LittleEndian : .utf16BigEndian)
    }

    /// One item, the plain text and the HTML if there is one, replacing what was there.
    func write(_ body: ClipboardFrame.Body, options: ClipboardWriteOptions) {
        var item: [String: Any] = [UTType.utf8PlainText.identifier: body.plain]
        if let html = body.html { item[UTType.html.identifier] = html }
        var keyed: [UIPasteboard.OptionsKey: Any] = [:]
        if options.localOnly { keyed[.localOnly] = true }
        if let milliseconds = options.expiresAfterMilliseconds {
            keyed[.expirationDate] = Date(timeIntervalSinceNow: Double(milliseconds) / 1000)
        }
        let pasteboard = pasteboard
        pasteboard.setItems([item], options: keyed)
        let written = (count: pasteboard.changeCount, options: options, at: Date())
        Self.lastWrite.withLock { $0 = written }
    }

    /// The application's last write, so that what it puts back keeps what it had.
    nonisolated private static let lastWrite =
        OSAllocatedUnfairLock<(count: Int, options: ClipboardWriteOptions, at: Date)?>(initialState: nil)

    func ownWriteOptions(at count: Int) -> ClipboardWriteOptions {
        guard let written = Self.lastWrite.withLock(\.self), written.count == count else { return .none }
        var options = written.options
        if let lifetime = options.expiresAfterMilliseconds {
            options.expiresAfterMilliseconds = max(0, lifetime - Int64(Date().timeIntervalSince(written.at) * 1000))
        }
        return options
    }

    func clear() { pasteboard.items = [] }
}

/// What a look at the pasteboard for the offer found: metadata only.
nonisolated struct PasteboardLook: Equatable, Sendable {
    /// Nobody copies anything within this time of asking for a run's first look, wherever the copy is made.
    static let promptness = Duration.seconds(1)
    /// How old the reading may be when a copy is offered by it. The main thread hears of it when it can, and another
    /// device's copy may have taken the place of this one by then.
    static let freshness = Duration.milliseconds(250)

    var count: Int
    /// Whether it holds text; false without asking for a count that is settled (`ClipboardHost.settledCounts`).
    var hasStrings: Bool
    /// The count came within `promptness` of being asked for.
    var prompt: Bool
    /// When the pasteboard was last asked.
    var read = ContinuousClock.now

    var isFresh: Bool { ContinuousClock.now - read < Self.freshness }

    /// Asks the pasteboard: this waits for as long as the system's pasteboard service does not answer. Nil when the
    /// look is no longer `wanted` at its turn, and when the pasteboard changed between the count and the kind.
    static func take(
        at pasteboard: any ClipboardPasteboard, settled: Set<Int>?, asked: ContinuousClock.Instant,
        wanted: () -> Bool
    ) -> PasteboardLook? {
        guard wanted() else { return nil }
        let count = pasteboard.changeCount
        let prompt = ContinuousClock.now - asked < promptness
        guard let settled, !settled.contains(count), pasteboard.hasStrings else {
            return PasteboardLook(count: count, hasStrings: false, prompt: prompt)
        }
        guard pasteboard.changeCount == count else { return nil }
        return PasteboardLook(count: count, hasStrings: true, prompt: prompt)
    }
}

/// One read of the first text, off the main thread: the text of the copy counted `count`, or what stood in its place.
nonisolated enum PasteboardRead {
    /// Milliseconds that the time of a read is told by.
    static let monotonic: @Sendable () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    static func take(
        at pasteboard: any ClipboardPasteboard, count: Int, clock: @Sendable () -> Int64 = PasteboardRead.monotonic
    ) -> ClipboardRead {
        let before = pasteboard.changeCount
        guard before == count else {
            return ClipboardRead(count: before, hasStrings: pasteboard.hasStrings, body: nil)
        }
        // Timed here: what the main thread is busy with says nothing of iOS.
        let began = clock()
        let found = pasteboard.readFirstText()
        let took = clock() - began
        // A copy that came meanwhile may be what the read gave.
        let after = pasteboard.changeCount
        return ClipboardRead(
            count: after, hasStrings: found.hasText && pasteboard.hasStrings, body: after == count ? found.body : nil,
            took: took)
    }
}

/// The other calls of the machine's and the setup's, off the main thread.
nonisolated enum PasteboardCall {
    /// The text of the Cmd-V chord, and the count where no other copy came meanwhile.
    static func chord(at pasteboard: any ClipboardPasteboard) -> ClipboardChordRead {
        let before = pasteboard.changeCount
        let body = pasteboard.hasStrings ? pasteboard.readText() : nil
        return ClipboardChordRead(body: body, count: pasteboard.changeCount == before ? before : nil)
    }

    /// Writes `body`, if it is still `wanted` and the pasteboard has the count `expecting` or holds no items. A write
    /// that waited a second or more for the service keeps the copy no longer for it. Nil where nothing was written.
    static func write(
        _ body: ClipboardFrame.Body, options: ClipboardWriteOptions, expecting: Int?, asked: ContinuousClock.Instant,
        at pasteboard: any ClipboardPasteboard, wanted: () -> Bool
    ) -> ClipboardChange? {
        let before = pasteboard.changeCount
        guard expecting == nil || expecting == before || pasteboard.numberOfItems == 0 else { return nil }
        var options = options
        let waited = asked.duration(to: .now)
        if let lifetime = options.expiresAfterMilliseconds, waited >= .seconds(1) {
            let left = lifetime - Int64(waited / .milliseconds(1))
            guard left > 0 else { return nil }
            options.expiresAfterMilliseconds = left
        }
        guard wanted() else { return nil }
        pasteboard.write(body, options: options)
        return ClipboardChange(before: before, after: pasteboard.changeCount)
    }

    /// Sets the items to none, if it is still `wanted` and the pasteboard has the count `expecting`.
    static func clear(expecting: Int, at pasteboard: any ClipboardPasteboard, wanted: () -> Bool) -> ClipboardChange? {
        let before = pasteboard.changeCount
        guard before == expecting, wanted() else { return nil }
        pasteboard.clear()
        return ClipboardChange(before: before, after: pasteboard.changeCount)
    }
}

/// The one queue that talks to the system's pasteboard service. A call may wait on it for any length of time; the
/// calls are made in the order they are asked, and what they find is told on the main thread in that order.
nonisolated enum PasteboardWorker {
    static let queue = DispatchQueue(label: "andarium.pasteboard", qos: .userInitiated)
}

/// The connection to the guest's clipboard service, which `ClipboardStream` is.
protocol ClipboardLink: AnyObject {
    func open()
    func close()
    func send(_ frame: ClipboardFrame)
    /// The guest is paused or running again.
    func setPaused(_ paused: Bool)
}

extension ClipboardStream: ClipboardLink {}

/// vsock 5562, with the same bound on one attempt as the other private services'.
nonisolated struct ClipboardConnector: GuestStreamOpener {
    func openStream() throws -> Int32 {
        let descriptor = kernarium_runtime_loader_connect_vsock(ClipboardProtocol.port, 250)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: -descriptor) ?? .EIO) }
        return descriptor
    }
}

/// The clipboard bridge's host half in a run: the machine (`ClipboardHost`), its
/// connection, the device's pasteboard, the key gate in front of Android's keys
/// and the clock. Every event of the system reaches the machine through here,
/// one at a time on the main thread, and the machine's deadlines run from one
/// timer that exists only while one is due.
///
/// The outcomes (a paste that could not be made, a tap that was confirmed), the
/// offer of the Paste control (a copy on this device is there to send, and the
/// offer is over) and what iOS shows of the reads (they ended, or one was silent)
/// are slots: they do nothing until something is attached to them. While the
/// application is in front the pasteboard's change count is looked at once a
/// second: the count and whether it holds text, never the text. In a run that
/// sends copies by itself, a new copy is then read once. The looks, the reads,
/// the writes and the clears are made on the pasteboard's worker, so a service
/// that does not answer, or a question iOS has up, holds back the pasteboard's
/// work and nothing else; the machine knows the count the application saw last.
@MainActor
final class ClipboardSync: GuestKeyGate, ClipboardPasting {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Andarium", category: "clipboard")

    /// Called for a paste that could not be made (K8) and for a tap that was confirmed (C3).
    var pasteFailed: (@MainActor () -> Void)?
    var pasteConfirmed: (@MainActor () -> Void)?
    /// Called when a copy on this device is to be offered to the Paste control (O1), and when what was offered is
    /// over: the control was tapped, the application left the front, the guest cannot be asked or the link is gone.
    var pasteOffered: (@MainActor () -> Void)?
    var pasteOfferEnded: (@MainActor () -> Void)?
    /// Whether the person can be shown an offer now. It is asked before a copy is marked as offered, so a copy that
    /// came while it said no is offered when it says yes.
    var canOffer: (@MainActor () -> Bool)?
    /// Called when iOS shows that the run's reads cannot go on. `first` says it is the run's first such end, which
    /// the person is told about.
    var readsStopped: (@MainActor (_ why: ClipboardHost.ReadStop, _ first: Bool) -> Void)?
    /// Called for a read iOS answered with text and no question, of a copy made elsewhere.
    var readAllowed: (@MainActor () -> Void)?
    /// Called for a read iOS asked the person about, and whether it has ever asked on this device.
    var readAsked: (@MainActor (_ refused: Bool) -> Void)?
    var iOSHasAsked: (@MainActor () -> Bool)?

    /// How often the pasteboard's change count is looked at while the application is in front. Another application's
    /// copy raises no notification, while app activation and in-app copies check immediately.
    static let offerPollMilliseconds = 3_000
    static let offerPollLeewayMilliseconds = 500

    private(set) var host: ClipboardHost!
    private let bridge: Bridge
    private var timer: DispatchSourceTimer?
    private var timerDue: Int64?
    private var offerPoll: DispatchSourceTimer?
    private var cancelLoad: (() -> Void)?
    private var guestPaused = false
    private var offerUp = false
    private var stopped = false
    private var readsEnded = false
    private var resumesOnReturn = false
    private let looks: LookRunner
    private let reads: ReadRunner
    private let worker: Worker
    private let readClock: @Sendable () -> Int64
    /// The change count seen last while in front: nil before the first answer and from a leave until the next.
    private var knownCount: Int?
    private var away = false
    /// Whether the writes and clears asked for may still be made: not once the application left or the run ended.
    private var wanted = OSAllocatedUnfairLock(initialState: true)
    /// The look that has not ended, and whether it still counts (`voidLook`).
    private var pendingLook: OSAllocatedUnfairLock<Bool>?
    private var pasteboardChanges: (any NSObjectProtocol)?

    /// Runs a look where it may wait, and says on the main thread what it found.
    typealias LookRunner =
        @MainActor (
            _ look: @escaping @Sendable () -> PasteboardLook?, _ found: @escaping @MainActor (PasteboardLook?) -> Void
        ) -> Void

    nonisolated static let offMainThread: LookRunner = { look, found in
        PasteboardWorker.queue.async {
            let result = look()
            DispatchQueue.main.async { MainActor.assumeIsolated { found(result) } }
        }
    }

    /// Runs an automatic read where it may wait, and says on the main thread what it found.
    typealias ReadRunner =
        @MainActor (
            _ read: @escaping @Sendable () -> ClipboardRead, _ done: @escaping @MainActor (ClipboardRead) -> Void
        )
        -> Void

    /// iOS asks about one read at a time, and a run's read waits for the one before it.
    nonisolated static let readOffMainThread: ReadRunner = { read, done in
        PasteboardWorker.queue.async {
            let result = read()
            DispatchQueue.main.async { MainActor.assumeIsolated { done(result) } }
        }
    }

    /// Runs work that may wait for the pasteboard, and then, on the main thread, what the work returns.
    typealias Worker = @MainActor (_ work: @escaping @Sendable () -> @MainActor @Sendable () -> Void) -> Void

    nonisolated static let workOffMainThread: Worker = { work in
        PasteboardWorker.queue.async {
            let then = work()
            DispatchQueue.main.async { MainActor.assumeIsolated { then() } }
        }
    }

    /// `automatic` is whether this run sends a new copy of this device's by itself. `deliver` hands a key to
    /// Android (it must not come back through the gate). `makeLink` builds the connection, which reports its events
    /// to the handler it is given.
    init(
        capability: Bool, receivesAndroidCopies: Bool, automatic: Bool = false,
        pasteboard: (any ClipboardPasteboard)? = nil, looks: @escaping LookRunner = ClipboardSync.offMainThread,
        reads: @escaping ReadRunner = ClipboardSync.readOffMainThread,
        worker: @escaping Worker = ClipboardSync.workOffMainThread,
        readClock: @escaping @Sendable () -> Int64 = PasteboardRead.monotonic,
        deliver: @escaping (UInt32, Bool) -> Void,
        clock: @escaping () -> Int64 = { Int64(DispatchTime.now().uptimeNanoseconds / 1_000_000) },
        continuousClock: @escaping () -> Int64 = {
            Int64(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) / 1_000_000)
        },
        makeLink: (@escaping @Sendable (ClipboardStream.Event) -> Void) -> any ClipboardLink = {
            ClipboardStream(opener: ClipboardConnector(), events: $0)
        }
    ) {
        self.looks = looks
        self.reads = reads
        self.worker = worker
        self.readClock = readClock
        bridge = Bridge(
            pasteboard: pasteboard ?? SystemPasteboard(), deliver: deliver, clock: clock,
            continuousClock: continuousClock)
        host = ClipboardHost(
            capability: capability, receivesAndroidCopies: receivesAndroidCopies, automatic: automatic,
            environment: bridge)
        bridge.sync = self
        bridge.link = makeLink { [weak self] event in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.linkEvent(event) } }
        }
        // iOS tells of this application's own copies (Settings has some) and of none made elsewhere.
        pasteboardChanges = NotificationCenter.default.addObserver(
            forName: UIPasteboard.changedNotification, object: nil, queue: nil
        ) { [weak self] _ in
            guard Thread.isMainThread else { return }
            MainActor.assumeIsolated {
                self?.voidLook()
                self?.checkOffer()
            }
        }
    }

    // MARK: The run

    /// H0a, and the look that finds the copy a run began with.
    func guestWillStart() {
        run { host.guestWillStart() }
        if host.settledCounts == nil { look() }
    }
    /// H1.
    func guestDidBoot() { run { host.guestDidBoot() } }
    /// H5: the run ends, or the guest restarts. Nothing arrives after it.
    func guestDidStop() {
        dropWrites()
        run { host.guestDidStop() }
        endOffer()
    }
    func setGuestPaused(_ paused: Bool) {
        guestPaused = paused
        bridge.link?.setPaused(paused)
        run { host.setGuestPaused(paused) }
        if paused { endOffer() }
    }

    /// The bridge's deadlines and retry run only while the guest can be asked, and `pause` says when that changes,
    /// whatever changed it (an edge, the end of the media's grace, a remote Play, a resume finishing). This is the
    /// one place that follows the value: the first reading is taken now.
    func follow(_ pause: PauseController) {
        pause.onGuestCanBeAskedChanged = { [weak self] canBeAsked in self?.setGuestPaused(!canBeAsked) }
        setGuestPaused(!pause.guestCanBeAsked)
    }
    func willResignActive() {
        voidLook()
        dropWrites()
        stopOfferPoll()
        endOffer()
        run { host.willResignActive() }
        away = true
        knownCount = nil
    }

    func didBecomeActive() {
        away = false
        run { host.didBecomeActive() }
        if resumesOnReturn {
            resumesOnReturn = false
            run { host.resumeAutomaticReads() }
        }
        startOfferPoll()
        checkOffer()
    }

    /// The application is in the background: a read that ends there says nothing of the setting.
    func didEnterBackground() { run { host.didEnterBackground() } }

    /// The person goes to Settings to allow the reads: they go on when the application is in front again.
    func resumeReadsOnReturn() { resumesOnReturn = true }

    /// The run is over for good: the connection and the timers go.
    func stop() {
        stopped = true
        voidLook()
        dropWrites()
        timer?.cancel()
        timer = nil
        stopOfferPoll()
        if let pasteboardChanges { NotificationCenter.default.removeObserver(pasteboardChanges) }
        bridge.link?.close()
    }

    /// One event of the connection.
    func linkEvent(_ event: ClipboardStream.Event) {
        guard !stopped else { return }
        switch event {
        case .opened: run { host.linkOpened() }
        case .attemptFailed: run { host.linkAttemptFailed() }
        case .lost:
            run { host.linkLost() }
            endOffer()
        case .malformed:
            run { host.protocolError() }
            endOffer()
        case .frame(let frame):
            run { host.received(frame) }
            // The frame that makes Android eligible is the moment the link is usable: a copy that waited for it.
            checkOffer()
        }
    }

    // MARK: The offer

    private func startOfferPoll() {
        guard offerPoll == nil, !stopped else { return }
        let poll = DispatchSource.makeTimerSource(queue: .main)
        let interval = DispatchTimeInterval.milliseconds(Self.offerPollMilliseconds)
        let leeway = DispatchTimeInterval.milliseconds(Self.offerPollLeewayMilliseconds)
        poll.schedule(deadline: .now() + interval, repeating: interval, leeway: leeway)
        poll.setEventHandler { [weak self, weak poll] in
            MainActor.assumeIsolated {
                guard let self else {
                    poll?.cancel()
                    return
                }
                self.checkOffer()
            }
        }
        offerPoll = poll
        poll.resume()
    }

    private func stopOfferPoll() {
        offerPoll?.cancel()
        offerPoll = nil
    }

    /// Looks whether a copy on this device is to be sent or offered now: says so when it is to be offered; ends the
    /// offer when the control can no longer start a tap. A run that writes Android's copies looks too, for the count.
    /// The poll, the application's activation, its own copies and the link's frames call it.
    func checkOffer() {
        guard !stopped else { return }
        guard host.controlAvailable else {
            endOffer()
            return
        }
        guard mayOffer || readsByItself || host.receivesAndroidCopies else { return }
        look()
    }

    private var mayOffer: Bool { !guestPaused && canOffer?() != false }

    /// The run reads new copies itself, whether or not a card can be shown now.
    private var readsByItself: Bool { !guestPaused && host.automatic && host.readStop == nil }

    /// One look at a time: the poll comes back to a pasteboard whose last look has not ended.
    private func look() {
        guard pendingLook == nil, !stopped else { return }
        let counts = OSAllocatedUnfairLock(initialState: true)
        pendingLook = counts
        let pasteboard = bridge.pasteboard
        let settled = host.settledCounts
        let asked = ContinuousClock.now
        looks({
            PasteboardLook.take(at: pasteboard, settled: settled, asked: asked, wanted: { counts.withLock(\.self) })
        }) { [weak self] in self?.found($0) }
    }

    /// What the look in progress finds says nothing any more: the application left the front, where the next copy is
    /// made, the pasteboard was seen to change, or the run is over.
    private func voidLook() { pendingLook?.withLock { $0 = false } }

    /// A look ended. It took its time, so what allowed the offer is asked again. A first look that is void or came
    /// late gives an offer no baseline: the copy it found may be the run's own. A run that sends by itself takes any
    /// count of it for its baseline, as sending a copy from before the run is the worse mistake there. An answer that
    /// is void, or that waited too long to be told, is thrown away and the pasteboard looked at again: it may speak of
    /// a copy that is gone, which would be offered now and the one in its place after it.
    private func found(_ result: PasteboardLook?) {
        let look = pendingLook?.withLock(\.self) == true ? result : nil
        pendingLook = nil
        guard !stopped else { return }
        if let look, !away { knownCount = look.count }
        let baseline = host.automatic ? result?.count : look?.prompt == true ? look?.count : nil
        if baseline != nil || !host.automatic { run { host.lookedAtPasteboard(count: baseline) } }
        if let look { run { host.pasteboardLooked(count: look.count, hasStrings: look.hasStrings) } }
        guard let look, !look.hasStrings || look.isFresh else {
            checkOffer()
            return
        }
        guard mayOffer, run({ host.pasteOfferDue(count: look.count, hasStrings: look.hasStrings) }) else { return }
        offerUp = true
        pasteOffered?()
    }

    /// Reads the copy counted `count` for the machine.
    private func startRead(_ number: Int, count: Int) {
        let pasteboard = bridge.pasteboard
        let clock = readClock
        reads({ PasteboardRead.take(at: pasteboard, count: count, clock: clock) }) { [weak self] found in
            guard let self, !self.stopped else { return }
            if !self.away { self.knownCount = found.count }
            self.run { self.host.automaticReadFinished(number: number, read: found) }
            self.checkOffer()
        }
    }

    /// One call to the pasteboard on the worker, and what the machine makes of its answer.
    private func ask<Answer: Sendable>(
        _ question: @escaping @Sendable (any ClipboardPasteboard) -> Answer,
        then: @escaping @MainActor (Answer) -> Void
    ) {
        let pasteboard = bridge.pasteboard
        let finish: @MainActor @Sendable (Answer) -> Void = { [weak self] answer in
            guard let self, !self.stopped else { return }
            self.run { then(answer) }
        }
        worker {
            let answer = question(pasteboard)
            return { finish(answer) }
        }
    }

    /// A write or a clear: a look under way says nothing after it.
    private func change(
        _ make: @escaping @Sendable (any ClipboardPasteboard, () -> Bool) -> ClipboardChange?,
        then: @escaping @MainActor (ClipboardChange?) -> Void
    ) {
        voidLook()
        let wanted = wanted
        ask({ make($0) { wanted.withLock(\.self) } }) { [weak self] change in
            if let self, let change, !self.away { self.knownCount = change.after }
            then(change)
        }
    }

    /// The writes and clears that have not begun are not made.
    private func dropWrites() {
        wanted.withLock { $0 = false }
        wanted = OSAllocatedUnfairLock(initialState: true)
    }

    /// The machine ended the run's reads.
    private func endedReads(_ why: ClipboardHost.ReadStop) {
        let first = !readsEnded
        readsEnded = true
        endOffer()
        readsStopped?(why, first)
    }

    /// What was offered is over: said once, until the next offer.
    private func endOffer() {
        guard offerUp else { return }
        offerUp = false
        pasteOfferEnded?()
    }

    // MARK: GuestKeyGate

    func gateKey(usage: UInt32, pressed: Bool) -> Bool {
        run { host.hardwareKey(usage: usage, pressed: pressed) }
    }

    func gateKeysReleased() { run { host.hardwareKeysReleased() } }
    var gateClaimsPaste: Bool { host.claimsPaste }
    func gatePaste() { run { host.paste() } }
    func gateResponderChanged(_ isFirstResponder: Bool) { run { host.responderChanged(isFirstResponder) } }

    // MARK: ClipboardPasting

    /// A tap ends the offer, whether it can start a load or not: the card has done what it was for.
    func pasteControlActivated() -> Int? {
        endOffer()
        return run { host.pasteControlActivated() }
    }
    func pasteControlLoading(cancel: @escaping () -> Void) { cancelLoad = cancel }
    func pasteControlLoaded(tapNo: Int, body: ClipboardFrame.Body?) {
        run { host.pasteControlLoaded(tapNo: tapNo, body: body) }
    }

    // MARK: Time

    /// Runs one event of the machine, then sets the timer for the next
    /// deadline: the machine decides what is due, and this only wakes it.
    @discardableResult
    private func run<T>(_ event: () -> T) -> T {
        defer { rearm() }
        return event()
    }

    private func rearm() {
        guard !stopped else { return }
        guard let wake = host.nextWake else {
            timer?.cancel()
            timer = nil
            timerDue = nil
            return
        }
        guard wake != timerDue else { return }
        timer?.cancel()
        timerDue = wake
        let delay = max(0, wake - bridge.now)
        let next = DispatchSource.makeTimerSource(queue: .main)
        next.schedule(deadline: .now() + .milliseconds(Int(min(delay, Int64(Int32.max)))))
        next.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.timerDue = nil
                self.run { self.host.advance() }
            }
        }
        timer = next
        next.resume()
    }

    // MARK: What the machine uses

    /// The machine's environment: the clock, the connection, the pasteboard and Android's keys.
    @MainActor
    private final class Bridge: ClipboardHostEnvironment {
        weak var sync: ClipboardSync?
        var link: (any ClipboardLink)?
        let pasteboard: any ClipboardPasteboard
        private let deliver: (UInt32, Bool) -> Void
        private let clock: () -> Int64
        private let continuousClock: () -> Int64

        init(
            pasteboard: any ClipboardPasteboard, deliver: @escaping (UInt32, Bool) -> Void,
            clock: @escaping () -> Int64,
            continuousClock: @escaping () -> Int64
        ) {
            self.pasteboard = pasteboard
            self.deliver = deliver
            self.clock = clock
            self.continuousClock = continuousClock
        }

        var now: Int64 { clock() }
        var continuousNow: Int64 { continuousClock() }
        func openLink() { link?.open() }
        func closeLink() { link?.close() }
        func send(_ frame: ClipboardFrame) { link?.send(frame) }
        var pasteboardCount: Int? { sync?.knownCount }
        func readChord(done: @escaping @MainActor (ClipboardChordRead) -> Void) {
            sync?.ask({ PasteboardCall.chord(at: $0) }, then: done)
        }
        func writePasteboard(
            _ body: ClipboardFrame.Body, options: ClipboardWriteOptions, expecting: Int?,
            done: @escaping @MainActor (ClipboardChange?) -> Void
        ) {
            let asked = ContinuousClock.now
            sync?.change(
                {
                    PasteboardCall.write(
                        body, options: options, expecting: expecting, asked: asked, at: $0, wanted: $1)
                }, then: done)
        }
        func clearPasteboard(expecting: Int, done: @escaping @MainActor (ClipboardChange?) -> Void) {
            sync?.change({ PasteboardCall.clear(expecting: expecting, at: $0, wanted: $1) }, then: done)
        }
        func startAutomaticRead(_ number: Int, count: Int) { sync?.startRead(number, count: count) }
        func automaticReadsStopped(_ why: ClipboardHost.ReadStop) { sync?.endedReads(why) }
        func automaticReadAllowed() { sync?.readAllowed?() }
        func automaticReadAsked(refused: Bool) { sync?.readAsked?(refused) }
        var iOSHasAsked: Bool { sync?.iOSHasAsked?() ?? false }
        func deliverKey(usage: UInt32, pressed: Bool) { deliver(usage, pressed) }
        func pasteFailed() { sync?.pasteFailed?() }
        func pasteConfirmed() { sync?.pasteConfirmed?() }
        func cancelLoad() {
            sync?.cancelLoad?()
            sync?.cancelLoad = nil
        }
        /// Row ids, kinds and counts only: never the text.
        func trace(_ line: String) { ClipboardSync.logger.debug("\(line, privacy: .public)") }
    }
}

extension ClipboardSync {
    /// The run's clipboard offers the Paste control on the model's card: a copy on this device raises it (not while
    /// Settings or the notice that the reads ended covers it), and the end of the offer takes it down. What iOS
    /// shows of the reads is the model's to keep and tell.
    func offer(on model: AppModel) {
        pasteOffered = { [weak model] in model?.offerClipboardPaste() }
        pasteOfferEnded = { [weak model] in model?.endClipboardOffer() }
        canOffer = { [weak model] in
            model?.session.reader.settingsOpen == 0 && model?.clipboardSettingsNotice == nil
        }
        readsStopped = { [weak model] why, first in model?.clipboardReadsStopped(why, notify: first) }
        readAllowed = { [weak model] in model?.clipboardReadAllowed() }
        readAsked = { [weak model] refused in model?.clipboardReadAsked(refused: refused) }
        iOSHasAsked = { [weak model] in model?.clipboardIOSHasAsked ?? false }
        model.clipboardResumesReads = { [weak self] in self?.resumeReadsOnReturn() }
    }

    /// The model's slots are cleared: the run is over.
    func stopOffering() {
        pasteOffered = nil
        pasteOfferEnded = nil
        canOffer = nil
        readsStopped = nil
        readAllowed = nil
        readAsked = nil
        iOSHasAsked = nil
    }
}
