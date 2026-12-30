// SPDX-License-Identifier: GPL-2.0-or-later

import AVFAudio
import AndariumCore
import Foundation
import GuestHostCore
import UIKit

/// The bound on the GPU hold at the background edge: a timer of its own, off
/// the main thread, that takes the hold by itself when the edge's own path has
/// not (the edge waits for Android's screen to go off, and the main thread may
/// be busy meanwhile, and the ordinary hold waits for a camera's video to end).
/// Whichever comes first takes the hold; the one that comes second finds it
/// taken, and the runtime answers a hold that finds the gate held with what the
/// first found. The bound stays armed until the ordinary hold has returned, so
/// the deadline holds through the camera's wait, and it takes the hold under
/// the lock that `withdraw` takes: a release that follows a withdrawal is the
/// last word, however late the timer ran.
nonisolated final class GuestGPUHoldBound: @unchecked Sendable {
    private let lock = NSLock()
    private var generation = 0
    /// When the armed bound takes the hold, or nil when none is armed.
    private var deadline: DispatchTime?
    private let hold: @Sendable () -> Void

    /// `hold` takes the hold at once, with no wait for a running camera video.
    init(hold: @escaping @Sendable () -> Void = { _ = kernarium_runtime_loader_set_gpu_hold(2) }) {
        self.hold = hold
    }

    /// Takes the hold in `seconds` unless it was withdrawn first. `now` is
    /// when the seconds begin: the timer is made from it, and `remaining`
    /// counts from it.
    func arm(after seconds: TimeInterval, now: DispatchTime = .now()) {
        let due = now + max(seconds, 0)
        let mine = lock.withLock { () -> Int in
            generation += 1
            deadline = due
            return generation
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: due) { [self] in
            // The check and the hold are one step: a withdrawal waits for a
            // hold that is under way, and one that came first takes nothing.
            lock.withLock {
                guard generation == mine else { return }
                hold()
            }
        }
    }

    /// The hold was taken or released by the edge's own path: the bound has
    /// nothing left to do. A hold of the bound that is under way finishes
    /// first.
    func withdraw() {
        lock.withLock {
            generation += 1
            deadline = nil
        }
    }

    /// How long until the armed bound takes the hold: the time a hold that
    /// waits for the guest's requests to be quiet may wait before the bound
    /// takes it anyway. Nothing is left when the deadline has passed, and when
    /// no bound is armed (the hold then lands at once).
    func remaining(now: DispatchTime = .now()) -> TimeInterval {
        guard let due = lock.withLock({ deadline }) else { return 0 }
        let left = Double(due.uptimeNanoseconds) - Double(now.uptimeNanoseconds)
        return max(left / 1_000_000_000, 0)
    }
}

/// What the runtime's hold that waits for quiet said of its wait
/// (`kernarium_runtime_gpu_idle_hold`).
struct GuestGPUIdleHold: Equatable, Sendable {
    enum Outcome: Equatable, Sendable {
        /// No guest runs: the hold is asked for and lands when one starts.
        case noGuest
        /// The guest's GPU requests were quiet for the asked time.
        case quiet
        /// They never were: the hold was taken at the limit.
        case limit
        /// The requests were held already (the bound's hold, say).
        case alreadyHeld
        /// A runtime that says something else, or none.
        case unknown
    }

    /// The runtime's answer, as for `kernarium_runtime_loader_set_gpu_hold`:
    /// 1 held, 0 held with a request still running, -1 no guest or no runtime.
    var result: Int32
    var outcome: Outcome
    var waitedMilliseconds: UInt32

    /// The runtime's own hold, with the time its report counts.
    static func hold(quietMilliseconds: UInt32, limitMilliseconds: UInt32) -> GuestGPUIdleHold {
        var report = kernarium_runtime_gpu_idle_hold(
            struct_size: UInt32(MemoryLayout<kernarium_runtime_gpu_idle_hold>.size), outcome: 0, waited_ms: 0)
        let result = kernarium_runtime_loader_hold_gpu_when_idle(quietMilliseconds, limitMilliseconds, &report)
        let outcome: Outcome
        switch Int(report.outcome) {
        case Int(KERNARIUM_RUNTIME_GPU_IDLE_NO_GUEST): outcome = .noGuest
        case Int(KERNARIUM_RUNTIME_GPU_IDLE_QUIET): outcome = .quiet
        case Int(KERNARIUM_RUNTIME_GPU_IDLE_LIMIT): outcome = .limit
        case Int(KERNARIUM_RUNTIME_GPU_IDLE_ALREADY_HELD): outcome = .alreadyHeld
        default: outcome = .unknown
        }
        return GuestGPUIdleHold(result: result, outcome: outcome, waitedMilliseconds: report.waited_ms)
    }
}

/// Which guest run the host's queued runtime work belongs to. The runtime's
/// calls wait their turn on one serial queue, and a run can end, and another
/// begin, while work for the first still waits: work that carries the run it
/// was asked for starts only if that run still stands, so that a write-back or
/// a trim meant for one guest never reaches the guest that replaced it.
nonisolated final class GuestRunOwner: @unchecked Sendable {
    private let lock = NSLock()
    private var run = 0

    /// The run that stands now.
    var current: Int { lock.withLock { run } }

    /// A run began, ended or restarted: work asked for before it is not for
    /// what stands after it.
    func advance() { lock.withLock { run += 1 } }

    /// Whether work asked for `run` may start.
    func owns(_ run: Int) -> Bool { lock.withLock { self.run == run } }
}

/// The numbering of the page-cache trim requests: only the latest is carried
/// on by a retry.
nonisolated final class TrimRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var latest = 0

    func next() -> Int { lock.withLock { latest += 1; return latest } }
    func isCurrent(_ request: Int) -> Bool { lock.withLock { latest == request } }
}

/// Timers on the system's clock, and the background task that keeps the
/// process scheduled while the policy waits on iOS.
@MainActor
final class LivePauseTimers: PauseTimers {
    @MainActor
    private final class Assertion: PauseTimerHandle {
        let assertion: PauseTaskAssertion
        init(name: String) { assertion = PauseTaskAssertion(named: name) }
        func cancel() { assertion.end() }
    }

    private let system = SystemPauseTimers()

    func schedule(after seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) -> any PauseTimerHandle {
        system.schedule(after: seconds, action)
    }

    func keepScheduled(named name: String) -> any PauseTimerHandle {
        Assertion(name: name)
    }
}

/// What keeping Android's media playing does to the guest and the host, on the
/// real runtime. The policy asks in the order `PauseController` carries out;
/// the calls that wait for the guest run on the queue of the other waiting
/// runtime calls.
@MainActor
final class LiveMediaEffects: MediaBackgroundEffects {
    /// Android's screen is polled this often while the edge waits for it.
    private static let displayPoll: TimeInterval = 0.02

    #if NO_BACKGROUND_MODES
    // No sound plays behind the screen in this build, so the vCPUs are never
    // raised for one and the output is told no cushion: what it plays in front
    // is what it always played.
    nonisolated static var launchRaisesQoS: Bool { false }
    nonisolated static var launchCushionMilliseconds: Int { 0 }
    #else
    nonisolated static var launchRaisesQoS: Bool {
        BackgroundQoSLaunch.raises(in: ProcessInfo.processInfo.environment)
    }
    nonisolated static var launchCushionMilliseconds: Int {
        AudioCushionLaunch.milliseconds(in: ProcessInfo.processInfo.environment)
    }
    #endif

    private let queue: DispatchQueue
    private let bound: GuestGPUHoldBound
    /// The runtime's hold that waits for the guest's GPU requests to be quiet,
    /// given the quiet time and the limit in milliseconds.
    private let gpuHoldWhenIdle: @Sendable (UInt32, UInt32) -> GuestGPUIdleHold
    /// The time the limit is counted from.
    private let now: @Sendable () -> DispatchTime
    private let owner: GuestRunOwner
    /// The runtime's page-cache trimming, which may wait for the guest's
    /// console.
    private let trimming: @Sendable (Bool) -> Int32
    /// The runtime's raise of the vCPU threads' quality of service, which
    /// answers the number of threads it changed.
    private let raising: @Sendable (Bool) -> Int32
    /// Whether the raise is asked of the runtime at all: a harness launch
    /// that states `default` (`BackgroundQoSLaunch`) leaves the vCPUs as they
    /// were before it.
    private let raisesQoS: Bool
    /// The depth of the output's media cushion in milliseconds, 0 for none
    /// (`AudioCushionLaunch`).
    let cushionMilliseconds: Int
    /// The runtime's depth of the cushion, and its commands to it.
    private let settingCushion: @Sendable (UInt32) -> Int32
    private let commandingCushion: @Sendable (Int32) -> Int32
    /// How long after a refusal the trim is asked again, and how often.
    private let retryDelay: DispatchTimeInterval
    private let attempts: Int
    /// Tells a request from the one that replaced it, so that a retry of the
    /// first does not undo the second.
    private let requests = TrimRequests()
    /// Closes the microphone (true) or gives it back as the person's switch
    /// says (false).
    private let microphone: @MainActor (Bool) -> Void
    #if !NO_BACKGROUND_MODES
    /// Sends a command through the media channel, which is made after the
    /// controller this serves.
    var dispatch: @MainActor (AndroidMediaOp, String) -> Void = { _, _ in }
    /// Closes the Picture in Picture window, which the runtime owns.
    var stopWindow: @MainActor () -> Void = {}
    /// Makes the run's freezer of the processes that wait on the held GPU,
    /// which needs the guest's shell and the runtime's reading: the runtime
    /// that owns these effects sets it.
    var makeFreezing: @MainActor () -> HeldGPUFreezeSession? = { nil }
    /// The run's freezer, made at its first hold that keeps the guest running
    /// and dropped when the run ends.
    private var freezing: HeldGPUFreezeSession?
    #endif

    init(
        queue: DispatchQueue, bound: GuestGPUHoldBound, owner: GuestRunOwner = GuestRunOwner(),
        trimming: @escaping @Sendable (Bool) -> Int32 = { kernarium_runtime_loader_set_page_cache_trimming($0 ? 1 : 0) },
        raising: @escaping @Sendable (Bool) -> Int32 = { kernarium_runtime_loader_set_background_qos($0 ? 1 : 0) },
        raisesQoS: Bool = LiveMediaEffects.launchRaisesQoS,
        cushionMilliseconds: Int = LiveMediaEffects.launchCushionMilliseconds,
        settingCushion: @escaping @Sendable (UInt32) -> Int32 = { kernarium_runtime_loader_set_audio_cushion($0) },
        commandingCushion: @escaping @Sendable (Int32) -> Int32 = { kernarium_runtime_loader_audio_cushion_command($0) },
        gpuHoldWhenIdle: @escaping @Sendable (UInt32, UInt32) -> GuestGPUIdleHold = {
            GuestGPUIdleHold.hold(quietMilliseconds: $0, limitMilliseconds: $1)
        },
        now: @escaping @Sendable () -> DispatchTime = { .now() },
        retryDelay: DispatchTimeInterval = .seconds(1), attempts: Int = 5,
        microphone: @escaping @MainActor (Bool) -> Void
    ) {
        self.queue = queue
        self.bound = bound
        self.gpuHoldWhenIdle = gpuHoldWhenIdle
        self.now = now
        self.owner = owner
        self.trimming = trimming
        self.raising = raising
        self.raisesQoS = raisesQoS
        self.cushionMilliseconds = cushionMilliseconds
        self.settingCushion = settingCushion
        self.commandingCushion = commandingCushion
        self.retryDelay = retryDelay
        self.attempts = attempts
        self.microphone = microphone
    }

    #if NO_BACKGROUND_MODES
    // No guest runs behind the screen in this build: the policy never keeps
    // one (`NO_BACKGROUND_MODES`), and the holds that serve a kept guest have
    // nothing to do.
    func armGuestGPUHold(after seconds: TimeInterval) {}

    func holdGuestGPUWhenIdle(quiet: TimeInterval) {}
    #else
    func armGuestGPUHold(after seconds: TimeInterval) {
        bound.arm(after: seconds, now: now())
    }

    func holdGuestGPUWhenIdle(quiet: TimeInterval) {
        // The limit is what the bound has left: the wait for quiet ends where
        // the bound would have taken the hold, so the edge's time is the same
        // as for a hold that waits for nothing. The bound is withdrawn after
        // the hold, not before, as for the ordinary hold (the camera's wait
        // and the bound's own take the gate meanwhile).
        let limit = bound.remaining(now: now())
        let result = gpuHoldWhenIdle(Self.milliseconds(quiet), Self.milliseconds(limit))
        bound.withdraw()
        switch result.outcome {
        case .quiet:
            print("Andarium: guest GPU requests held on background, quiet after \(result.waitedMilliseconds) ms (\(result.result))")
        case .limit:
            print("Andarium: guest GPU requests held on background, not quiet by the limit of \(Self.milliseconds(limit)) ms (\(result.result))")
        case .alreadyHeld:
            print("Andarium: guest GPU requests held on background, held already (\(result.result))")
        case .noGuest, .unknown:
            print("Andarium: guest GPU requests held on background (\(result.result))")
        }
    }

    private static func milliseconds(_ seconds: TimeInterval) -> UInt32 {
        UInt32(min(max((seconds * 1000).rounded(), 0), Double(UInt32.max)))
    }
    #endif

    var guestDisplayActive: Bool? {
        let answer = kernarium_runtime_loader_guest_display_active()
        return answer < 0 ? nil : answer != 0
    }

    func pressPowerKey() {
        kernarium_runtime_loader_send_key(GuestKey.power.rawValue, 1)
        kernarium_runtime_loader_send_key(GuestKey.power.rawValue, 0)
    }

    func waitForGuestDisplayOff(until deadline: DispatchTime) -> Bool {
        while true {
            if kernarium_runtime_loader_guest_display_active() == 0 { return true }
            if DispatchTime.now() >= deadline { return false }
            Thread.sleep(forTimeInterval: Self.displayPoll)
        }
    }

    func setPageCacheTrimming(_ enabled: Bool) {
        // It may wait for the guest's console: behind any write-back or
        // quiesce already asked for, and off the main actor. It is for the
        // run that asked, and does nothing for one that replaced it, except
        // that the final "off" of a run that ended still reaches the runtime.
        // A refusal is asked again (the guest refuses while it is busy, and a
        // guest left awake in front would go on trimming): until the guest
        // applies it, the attempts are used up, the run ends or another
        // request replaces this one.
        attemptTrimming(enabled, run: owner.current, request: requests.next(), attempt: 1)
    }

    private func attemptTrimming(_ enabled: Bool, run: Int, request: Int, attempt: Int) {
        let owner = owner
        let trimming = trimming
        let requests = requests
        let queue = queue
        let delay = retryDelay
        let attempts = attempts
        queue.async { [weak self] in
            // Trimming on is for the run that asked. Trimming off is the
            // state of a guest in front, and the runtime remembers the last
            // request: the final one of a run that ended must reach it once,
            // or a later restart in front would apply the stale "on". A newer
            // request of any run replaces it.
            guard owner.owns(run) || (!enabled && attempt == 1), requests.isCurrent(request) else { return }
            let result = trimming(enabled)
            print("Andarium: guest page-cache trimming \(enabled ? "on" : "off") (\(result))")
            guard result != 0, attempt < attempts else { return }
            queue.asyncAfter(deadline: .now() + delay) {
                self?.attemptTrimming(enabled, run: run, request: request, attempt: attempt + 1)
            }
        }
    }

    func setBackgroundThrottle(_ enabled: Bool) {
        let changed = kernarium_runtime_loader_set_background_throttle(enabled ? 1 : 0)
        print("Andarium: guest vCPUs \(enabled ? "throttled" : "restored") (\(changed) thread(s))")
    }

    func setBackgroundBoost(_ raised: Bool) {
        guard raisesQoS else { return }
        let changed = raising(raised)
        print("Andarium: guest vCPUs \(raised ? "raised to user-initiated" : "back to their own") (\(changed) thread(s))")
    }

    func setMicrophoneClosed(_ closed: Bool) {
        microphone(closed)
    }

    func setAudioBackground(_ mode: AudioBackground) {
        // The cushion's depth goes with the mode, so that a runtime that was
        // selected since the last call has it; with none, the output is told
        // nothing of it.
        if cushionMilliseconds > 0 {
            let depth = settingCushion(UInt32(cushionMilliseconds))
            if depth != 0 { print("Andarium: guest sound cushion of \(cushionMilliseconds) ms refused (\(depth))") }
        }
        let result = kernarium_runtime_loader_set_audio_background(Int32(mode.rawValue))
        print("Andarium: guest sound \(mode) (\(result))")
    }

    func sendCushionCommand(_ command: CushionCommand) {
        let result = commandingCushion(Int32(command.rawValue))
        print("Andarium: guest sound cushion \(command) (\(result))")
    }

    func setMediaSessionPaused(_ paused: Bool) {
        let result = kernarium_runtime_loader_set_audio_media_paused(paused ? 1 : 0)
        if result != 0 { print("Andarium: guest sound could not be told the media session is \(paused ? "paused" : "playing") (\(result))") }
    }

    #if NO_BACKGROUND_MODES
    // No window, no media channel and no kept guest to freeze waiters of: the
    // freezing the policy's defaults leave out.
    func stopPictureInPicture() {}

    func dispatchMedia(_ op: AndroidMediaOp, package: String) {}
    #else
    func stopPictureInPicture() {
        stopWindow()
    }

    func dispatchMedia(_ op: AndroidMediaOp, package: String) {
        dispatch(op, package)
    }

    func watchHeldGPUWaiters() {
        if freezing == nil { freezing = makeFreezing() }
        freezing?.beginHold()
    }

    func stopWatchingHeldGPUWaiters() {
        freezing?.endHold()
    }

    func releaseHeldGPUWaiters() -> Bool {
        // No more freezes for this hold, whatever happens next; nothing frozen,
        // nothing to say to the guest.
        freezing?.release() ?? false
    }

    func thawHeldGPUWaiters(done: @escaping @MainActor (Int) -> Void) {
        guard let session = freezing else {
            done(0)
            return
        }
        // Off the main actor, which returns at once: the wake key waits for
        // `done`, not the main actor for the guest.
        Task.detached(priority: .userInitiated) {
            let thaw = await session.unfreeze()
            await MainActor.run { done(thaw.unconfirmed) }
        }
    }

    func forgetHeldGPUWaiters() {
        guard let session = freezing else { return }
        freezing = nil
        session.endHold()
        Task.detached {
            await session.forget()
            let counts = await session.counts
            if counts != HeldGPUFreezeBook.Counts() {
                print("Andarium: guest GPU waiters in this run: \(counts.freezes) frozen, \(counts.unconfirmedFreezes) frozen unconfirmed, \(counts.refusals) refused by the policy, \(counts.unfreezes) thawed, \(counts.unfreezeGone) gone, \(counts.unfreezeRetries) thaw retries, \(counts.unfreezeFailures) left frozen")
            }
        }
    }
    #endif
}

#if !NO_BACKGROUND_MODES
/// The guest's sound, as the runtime reports it, for the policy. The runtime's
/// events are hints and its state is one query away: each hint, and each edge
/// the policy decides at, reads the state and gives the policy what changed
/// since it last did. A hint that a busy main queue delayed past a newer one
/// therefore does no harm, and a handler set late learns the state at once.
@MainActor
final class AudioActivityBridge {
    private let tell: @MainActor (AudioEvent) -> Void
    private var stream = Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_RELEASED)
    private var silence = Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_SOUND)
    private let query: @MainActor () -> (stream: Int32, silence: Int32)?

    /// `query` is the runtime's `get_audio_activity` unless a test says
    /// otherwise.
    init(
        query: @escaping @MainActor () -> (stream: Int32, silence: Int32)? = AudioActivityBridge.runtimeState,
        tell: @escaping @MainActor (AudioEvent) -> Void
    ) {
        self.query = query
        self.tell = tell
    }

    static func runtimeState() -> (stream: Int32, silence: Int32)? { LiveMedia.runtimeAudioState() }

    /// Receives the runtime's events, which the loader delivers on the main
    /// queue in the order they happened.
    func install() {
        kernarium_runtime_loader_set_audio_activity_handler { @Sendable [weak self] event, _ in
            MainActor.assumeIsolated { self?.sync(hint: event) }
        }
        sync()
    }

    func uninstall() {
        kernarium_runtime_loader_set_audio_activity_handler(nil)
    }

    /// A new guest run: the output starts from nothing.
    func reset() {
        stream = Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_RELEASED)
        silence = Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_SOUND)
    }

    /// Reads the output's state and tells the policy what changed. The stream
    /// first and then the silence, so that a sound after a start is a sound
    /// of a running stream. A stream that started and stopped again before
    /// the host looked is told as both: the stop alone, which the policy
    /// ignores from a stream it never saw run, would lose the sound window
    /// that follows every sound, and the host's own time of telling is the time
    /// of the stop (the runtime's state has none). `hint` is the event this
    /// look was asked for, if one was: after a stop or a release the policy
    /// heard, a sound that ended before the look leaves the state as it was,
    /// and only its start's hint says that there was one. A sound that an
    /// earlier look already told may then be told again, which keeps its
    /// window a little longer: better than losing the next sound.
    func sync(hint: Int32? = nil) {
        guard let state = query() else { return }
        let started = Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_STARTED)
        let wasRunning = stream == started
        let endedUnseen = hint == started && !wasRunning && state.stream != started
        if state.stream != stream || endedUnseen {
            stream = state.stream
            switch state.stream {
            case started: tell(.outputStarted)
            case Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_STOPPED):
                if !wasRunning { tell(.outputStarted) }
                tell(.outputStopped)
            default:
                if endedUnseen { tell(.outputStarted) }
                tell(.outputReleased)
            }
        }
        if state.silence != silence {
            silence = state.silence
            tell(state.silence == Int32(KERNARIUM_RUNTIME_AUDIO_EVENT_SILENT) ? .silence : .sound)
        }
    }
}

/// What iOS says about the audio session that the policy needs: an
/// interruption beginning and ending (with the system's advice), and the
/// route's old device going away. The runtime's output does not relay them; the
/// application observes them here.
@MainActor
final class AudioSessionObserver {
    private let tell: @MainActor (AudioEvent) -> Void
    private var observers: [NSObjectProtocol] = []

    init(tell: @escaping @MainActor (AudioEvent) -> Void) {
        self.tell = tell
    }

    func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()
        func observe(_ name: Notification.Name, _ body: @escaping @MainActor (Notification) -> Void) {
            observers.append(center.addObserver(forName: name, object: session, queue: .main) { notification in
                MainActor.assumeIsolated { body(notification) }
            })
        }
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            // An interruption is the session becoming inactive with an
            // interruption context; the system's advice to resume follows
            // as its own notification.
            observe(AVAudioSession.didBecomeInactiveNotification) { [weak self] notification in
                let context = notification.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                if context?.interruptionContext != nil { self?.tell(.interruptionBegan) }
            }
            observe(AVAudioSession.resumptionRecommendationNotification) { [weak self] notification in
                let context = notification.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                self?.tell(.interruptionEnded(shouldResume: context?.recommendation == .shouldResume))
            }
        } else {
            Self.observeLegacyInterruption(observe: observe, tell: tell)
        }
        #else
        Self.observeLegacyInterruption(observe: observe, tell: tell)
        #endif
        observe(AVAudioSession.routeChangeNotification) { [weak self] notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)
                .flatMap { AVAudioSession.RouteChangeReason(rawValue: $0.uintValue) }
            if reason == .oldDeviceUnavailable { self?.tell(.routeLost) }
        }
    }

    func stop() {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    /// Before iOS 27 one notification says both: its type, and on its end the
    /// advice in its options.
    @available(iOS, deprecated: 27.0)
    private static func observeLegacyInterruption(
        observe: (Notification.Name, @escaping @MainActor (Notification) -> Void) -> Void,
        tell: @escaping @MainActor (AudioEvent) -> Void
    ) {
        observe(AVAudioSession.interruptionNotification) { notification in
            guard let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)
                .flatMap({ AVAudioSession.InterruptionType(rawValue: $0.uintValue) })
            else { return }
            switch type {
            case .began:
                tell(.interruptionBegan)
            case .ended:
                let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)
                    .map { AVAudioSession.InterruptionOptions(rawValue: $0.uintValue) } ?? []
                tell(.interruptionEnded(shouldResume: options.contains(.shouldResume)))
            @unknown default:
                break
            }
        }
    }
}

#endif
