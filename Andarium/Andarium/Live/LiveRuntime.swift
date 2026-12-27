// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import GuestHostCore
import Observation
import UIKit

/// The guest console as the loader delivers it on the main queue.
@MainActor
final class ConsoleSink {
    private var scanner: ConsoleScanner
    private let report: ([BootMilestone], Bool, Bool) -> Void
    private let goingDown: () -> Void
    private let zygoteStarted: () -> Void
    private let firstByte: () -> Void
    private var waitingForFirstByte = true

    /// `report` gets the milestones a chunk completes, whether Android
    /// reported `sys.boot_completed` in it and whether the recovery image
    /// started in it; `goingDown` hears that init accepted a power-off or a
    /// restart in it, and `zygoteStarted` that init started the zygote. A chunk that has both reports what came before the
    /// record, then the record, then what came after it, so that the events
    /// reach the runtime in the order of the lines whatever the chunking.
    init(
        report: @escaping ([BootMilestone], Bool, Bool) -> Void,
        goingDown: @escaping () -> Void = {},
        zygoteStarted: @escaping () -> Void = {},
        firstByte: @escaping () -> Void = {},
        retainOutput: Bool = false
    ) {
        scanner = ConsoleScanner(retainOutput: retainOutput)
        self.report = report
        self.goingDown = goingDown
        self.zygoteStarted = zygoteStarted
        self.firstByte = firstByte
    }

    /// The guest restarted itself in place (`LiveRuntime.guestRestarted`): the
    /// text that follows is another boot's.
    func restarted() {
        waitingForFirstByte = true
        scanner.beginBoot()
    }

    func bootScreenClosed() {
        waitingForFirstByte = false
        scanner.stopKeepingOutput()
    }

    var outputTail: String { scanner.outputTail }

    func feed(_ data: Data) {
        if waitingForFirstByte, !data.isEmpty {
            waitingForFirstByte = false
            firstByte()
        }
        let reports = scanner.reports(feeding: data)
        var milestones: [BootMilestone] = []
        var completed = false
        var recovery = false
        func flush() {
            if !milestones.isEmpty || completed || recovery { report(milestones, completed, recovery) }
            milestones = []
            completed = false
            recovery = false
        }
        for line in reports {
            if let milestone = line.milestone { milestones.append(milestone) }
            completed = completed || line.bootCompleted
            recovery = recovery || line.recoveryStarted
            if line.shutdownStarted {
                flush()
                goingDown()
            }
            if line.zygoteStarted {
                flush()
                zygoteStarted()
            }
        }
        flush()
    }
}

/// A run the model asked for, waiting for the disk and the display.
private struct PendingRun {
    var guest: Guest
    var mode: StartMode
    var kind: BootKind
}

/// The device application behind the screens: the guest's storage, and the
/// runtime that runs it. Each run has a thread of its own,
/// into the display view the screens keep alive.
@MainActor
final class LiveRuntime: RuntimeDriver {
    /// The loader's flavour for the Android runtime.
    private static let androidFlavor: UInt32 = 1
    /// Android's power key held this long raises its power menu.
    nonisolated private static let powerMenuHold = 0.8

    weak var model: AppModel?
    private let storage: TwoDiskStorage
    /// Android reached `sys.boot_completed` in the boot under way, which a
    /// clean end records. Recovery never does.
    var reachedBootCompleted = false
    /// Android began to power off or restart in the boot under way (`androidGoingDown`): what is asked of its adb
    /// meanwhile fails for that alone, so nothing more is, until the guest restarts or Android completes its boot
    /// again.
    private(set) var androidIsGoingDown = false
    let pause: PauseController
    /// The effects of the pause, on the one serial queue of the runtime calls
    /// that wait: a stop is delivered on it too.
    let pauseEffects: LivePauseEffects
    /// Port forwarding on this runtime: the runtime's calls and state reads,
    /// with the return check on the pause's own queue.
    let livePortForwarding: LivePortForwarding
    let liveLocalDiscovery = LiveLocalDiscovery()
    /// What the policy reads of the run and of the person's choice, which it
    /// is made before this exists.
    private let mediaSettings: LiveMediaSettings
    /// Android's media as iOS shows it (`LiveRuntime+Media`).
    let media = LiveMedia()
    /// The Picture in Picture window that keeps the guest running behind the
    /// edge (`LiveBackground`).
    let background: LiveBackground
    #if !NO_BACKGROUND_MODES
    /// Where Android's media is read from, for an image that passes it through:
    /// the client of the image's reader tool (`MediaBridgeChannel`), which needs
    /// the key this boot carries to reach adb. A guest without it has no media
    /// passed through. A test makes its own source.
    var makeMediaSource = LiveRuntime.productionMediaSource
    /// What a release makes (a test puts it back after it replaced the source).
    static let productionMediaSource: (AdbGuestOperations) -> (any MediaSource)? = {
        $0.identity == nil ? nil : MediaBridgeChannel(operations: $0)
    }
    #endif
    /// Counts the time the guest runs, for the limits of adb operations and
    /// the boot screen's notice that a start is slow: it stops while the
    /// application holds the guest paused, and while it is away before the
    /// runtime runs (`holdStartClock`).
    let clock: GuestRunClock
    /// `clock`'s reading when this boot first completed, which `SpeechDefaultWrite.attemptWindow` counts from.
    private var bootCompletedAt = Duration.zero
    /// The boot under way is Android's Recovery, as its console said (`reached`): it has no sensor.
    private var bootIsRecovery = false
    /// The clock stopped for the application's span in the background before
    /// the runtime ran.
    private var startClockHeld = false
    /// The clock stopped while the boot screen asks the JIT question, so that
    /// the slow-start notice does not rise over it. A flag of its own: the two
    /// holds do not release each other, and the clock runs again only when
    /// neither stands.
    private var jitQuestionClockHeld = false
    private let keyStore: AdbKeyStore
    /// Where the runtime records how each session ends, for the next launch: the
    /// virtual machine's own folder (`AppEntry.recordsDirectory`). Read by tests.
    let sessionRecord: URL?
    /// Where the colour data a Bayer still teaches the camera is kept: in the
    /// install's folder (`installDirectory` in AppEntry), so a guest erase leaves it.
    private let cameraDirectory: URL?
    /// The guest's adb key, made before the start that boots with it.
    private var adbIdentity: AdbKeyStore.Identity?
    /// The time zone the run's guest was booted with, which the person may
    /// have left since (`guestIdentifiers`).
    private var bootTimeZone: String?
    /// What this run puts in the names of its imports' partial files, new at
    /// every start and at every restart of the guest inside the run
    /// (`GuestRunMark`).
    private(set) var runMark = GuestRunMark.random()
    /// The run's one place for a sync after an install or an import, and the
    /// run its requests must belong to (`GuestWriteBack`): told of each new
    /// mark where `runMark` is renewed.
    private let writeBackGate = GuestWriteBackGate()
    /// Whether the guest's storage may hold partial files that imports left,
    /// on disk beside the guest's other files: the sweep below is made only
    /// when it does.
    let partials: PartialSweepLedger
    let textMessageNotice: TextMessageNotice
    /// The sweep of the partial files earlier runs left in the guest, which a
    /// normal run makes once per boot that owes it, after Android has booted.
    private(set) var partialSweep: PartialFileSweep?
    /// Android's background playback hardening, turned off once per boot of a normal run
    /// (`AudioHardeningOff`): it mutes an app that is not in front, and no guest app is while the application
    /// keeps the guest running behind the screen.
    private(set) var audioHardening: AudioHardeningOff?
    /// What ends the machine's hearing of the run clock's pauses and resumes.
    private var audioHardeningObservers: [@Sendable () -> Void] = []
    /// How the machine waits between two attempts; a test shortens it.
    var audioHardeningSleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    private let motion = MotionSensors()
    /// The guest's hardware keyboard and mouse: plugged while iOS has the
    /// hardware, and fed by the display's view (`GuestLayer`).
    let keyboardMouse: KeyboardMouse
    /// The guest's stylus, on a device that can have an Apple Pencil: the
    /// display's Pencil reaches it from boot, and nothing else does.
    let stylus: GuestStylusState?
    /// The runtime reported that this run has started, so the keyboard and the
    /// mouse exist in it and can be plugged.
    private var inputRunReady = false
    /// The device's haptics for the guest's vibrator. A device without a Taptic
    /// Engine never runs it: the guest finds no vibrator.
    private let hapticsAvailable = DeviceHaptics.isAvailable
    /// One player for the device's own actuator and every game controller's,
    /// each target with the engine its own source makes.
    private let controllerEngines = GameControllerEngines()
    private lazy var hapticPlayer = CoreHapticsPlayer(
        source: HapticEngineSources(device: DeviceHapticEngines(), controllers: controllerEngines))
    private lazy var haptics = HapticsSession(opener: HapticsConnector(), player: hapticPlayer)
    /// Whether the Android release this copy carries offers the clipboard (`ReleaseBootOptions.clipboard`), set at launch.
    var clipboardOffered = false
    var speechOffered = false
    private(set) var speech: SpeechBridge?
    var makeSpeech: @MainActor () -> SpeechBridge = {
        SpeechBridge(
            work: SpeechBridge.processResources, startupTags: SpeechBridge.startupVoiceTags,
            follow: .live)
    }
    private var speechCheck: SpeechCheckRunner?
    private var speechDefaultWriter: SpeechDefaultWriter?
    private var speechDefaultWriteTask: Task<Void, Never>?
    /// The run's clipboard bridge, the host's half: nil in a run without the capability. It is made at the run's start
    /// and ends with the run.
    private(set) var clipboard: ClipboardSync?
    /// Whether the Android release this copy carries has the fingerprint sensor (`ReleaseBootOptions.biometric`),
    /// set at launch, and the key this virtual machine's pairing records are filed under.
    var faceIDOffered = false
    var faceIDMachine = "ordinary"
    /// The run's half of the sensor, when the run asked for it: made at the run's start and ended with the run.
    private(set) var faceIDLink: FaceIDLinkSync?
    private var faceIDKeyGate: FaceIDKeyGate?
    /// The run's watch on how Android has turned its screen (`AndroidTurnWatch`): made at the run's start, ended with
    /// it.
    private(set) var androidTurnRunner: AndroidTurnRunner?
    /// The application is in the background, where nothing of Andarium's is on screen to turn.
    private var inBackground = UIApplication.shared.applicationState == .background
    #if DEBUG
    /// A test's stand-in for the stream and the reads of the watch.
    var androidTurnSurroundings: AndroidTurnRunner.Surroundings?
    #endif
    /// Where the machines' generations are kept; a test supplies its own.
    var faceIDGenerations: () -> PairingGenerations? = { PairingGenerations.standard() }
    /// Where a person sees the guest: the window, the scene and the view as one value while they are the same.
    private lazy var faceIDSeat = FaceIDPresentationTracker { [weak self] in self?.view }
    /// How a run makes its half of the sensor, given where a person sees the guest; a test supplies its own.
    var makeFaceIDLink:
        @MainActor (
            _ model: AppModel, _ machine: String, _ generations: PairingGenerations,
            _ presentation: @escaping @MainActor () -> BiometricPresentation?,
            _ window: @escaping @MainActor () -> FaceIDWindow?
        ) -> FaceIDLinkSync = { model, machine, generations, presentation, window in
            FaceIDLinkSync(
                machine: machine, model: model, generations: generations, presentation: presentation,
                window: window, makeLink: { BiometricStream(opener: BiometricConnector(), events: $0) })
        }
    /// How a run makes its bridge, given whether Android's copies reach this device and the way to hand a key to
    /// Android; a test supplies its own.
    var makeClipboard:
        @MainActor (_ receivesAndroidCopies: Bool, _ automatic: Bool, _ deliver: @escaping (UInt32, Bool) -> Void) ->
            ClipboardSync = {
                ClipboardSync(capability: true, receivesAndroidCopies: $0, automatic: $1, deliver: $2)
            }
    /// The game controllers iOS has connected, as HID devices in the guest.
    /// Their rumble plays on `hapticPlayer`, which a controller has whether or
    /// not the device has a Taptic Engine.
    private lazy var gameControllers = makeGameControllers()
    /// Tells the guest's thermal HAL how hot the device is; Android lowers
    /// its frame rate for it, and the session says so once. Settings' "When
    /// hot" decides whether Android is told (`setHeatLimit`); the session
    /// tells the model when the device is held hot either way.
    private lazy var thermal = ThermalSession(
        opener: thermalOpener ?? ThermalConnector(),
        hotChanged: { [weak self] hot in
            // In order, whatever the thread the session calls from.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.model?.deviceHeatChanged(hot: hot) } }
        },
        // A run begins in the state iOS is in then, never the last run's: the
        // monitor's own first reading comes after the run has begun.
        present: { ThermalSource.current() },
        capStarted: { [weak self] in
            Task { @MainActor [weak self] in self?.thermalCapStarted() }
        })
    /// The guest's end of the thermal connection where a UI test's probe
    /// stands in for it; nil is the real one, over vsock.
    private let thermalOpener: (any GuestStreamOpener)?
    /// A UI test's probe session runs the thermal session as a normal run
    /// does (`beginThermalProbe`).
    private var thermalProbe = false
    private lazy var thermalMonitor = ThermalMonitor { [weak self] state in self?.thermal.observe(state) }
    /// Whether the run in progress has the 120 Hz display, as the runtime
    /// granted it (it decides once at the start, whatever the start asked), and
    /// so whether Low Power Mode, or a screen that shows less than 100 frames a
    /// second, holds its render rate to 60 (`HighRefresh.holdsAtSixty`). False
    /// until the runtime has said (`learnDisplayGrant`).
    private var runHasHighRefresh = false
    private var displayGrantKnown = false
    private var lowPowerModeOn = false
    private lazy var lowPowerMonitor = LowPowerMonitor { [weak self] on in
        guard let self else { return }
        lowPowerModeOn = on
        updateSixtyHertzHold()
    }
    /// The device's position for the guest's GNSS receiver, read from Core
    /// Location only while the person's Location switch, iOS, the foreground,
    /// a normal run and the guest's own receiver all say so
    /// (`LocationSession`).
    private let hostLocation = HostLocation()
    private lazy var location = LocationSession(updates: hostLocation, sink: RuntimeLocationSink())
    /// The interface orientation the sensors' axes are mounted to.
    private var motionMount = MotionMount()
    /// The device's orientation, observed while a session is in front on a
    /// device whose guest follows it (an iPhone), and given to the guest's
    /// device-orientation sensor over the motion connection.
    private lazy var deviceOrientation = DeviceOrientationObserver { [weak self] in
        self?.deviceOrientationChanged($0)
    }
    private lazy var rotation = GuestRotationController(
        apply: { [weak self] policy in
            guard let self else { throw CancellationError() }
            let result = try await runtimeShell(policy.command, limit: .seconds(15))
            guard result.exitCode == 0 else {
                print("Andarium: display rotation command failed: \(result.text)")
                throw AdbFailure(message: String(localized: "Close and reopen Andarium to try again."))
            }
        },
        changed: { [weak self] in
            self?.updateMotionSensors()
        },
        failure: { [weak self] error in
            print("Andarium: display rotation unavailable: \(error)")
            guard let model = self?.model, model.alert == nil else { return }
            model.alert = AppAlert(
                title: String(localized: "Display rotation unavailable"),
                message: String(localized: "Close and reopen Andarium to try again."))
        })
    /// Bridges Android's on-screen text inputs to the native iOS keyboard over ADB.
    let iosKeyboard = IosKeyboardBridge()
    var normalRun = false
    /// The device body's turn last given to the camera in this run
    /// (`updateCameraRotation`).
    private var cameraRotationSent: UInt32?
    /// The runtime runs a guest, from its start until its run returns.
    private(set) var runActive = false { didSet { publishSnapshotActivity() } }
    private var active = UIApplication.shared.applicationState == .active
    /// The space a write can use on the device (`HostStorage`), which the run
    /// watches and every screen shows. The application's own reading unless a
    /// test supplies another.
    private let freeSpace: @Sendable () -> UInt64
    private var spaceWatchTask: Task<Void, Never>?
    /// Tells a watch that ended from the one that replaced it.
    private var spaceWatchGeneration = 0
    /// The person asked to shut a guest paused for space down: Android is
    /// not asked anything else, and the space is not watched, as it goes.
    var shuttingDown = false
    /// Android's completion, and the boot screen's end, that arrived while a shut-down was under way: nothing is
    /// started on a guest that is going down, and a shut-down that does not end the run takes them up
    /// (`takeUpHeldBoot`).
    private var bootCompletionHeld = false
    private var bootReadyHeld = false
    /// The screen over the session says the space is short, whether Android
    /// is paused or still runs behind it: the space is not watched, and the
    /// guest is asked nothing, until the person answers it.
    private var spaceAlertOpen = false { didSet { if !spaceAlertOpen { writeSpeechDefaultIfEligible() } } }
    private var observers: [NSObjectProtocol] = []
    /// Writes what the person sets, for the next launch.
    private let preferences: PreferenceKeeper
    /// What Android is told of the screen's edges (`EdgesRuntime`), over the
    /// guest's own adb shell.
    private(set) lazy var edges: EdgesRuntime = {
        let runtime = EdgesRuntime(
            model: model!,
            shell: { [weak self] command, limit in
                guard let self else { throw CancellationError() }
                return try await self.runtimeShell(command, limit: limit)
            })
        runtime.heldChanged = { [weak self] held in self?.tellNextBoot(held) }
        return runtime
    }()
    /// The shape the runtime's next boot is told (`tellNextBoot`): what a restart in place begins with, so that the
    /// guest does not shrink across the reboot. Nil is none.
    private(set) var toldToNextBoot: EdgesPayload?
    /// Hands the runtime the value its next boot carries (API 53); a test replaces it.
    var nextBootEdgesSink: (String?) -> Void = { _ = kernarium_runtime_loader_set_android_display_edges($0) }
    /// The restart in place that armed `AppModel.edgesBootMarker` came after a boot that had completed, so the mark
    /// belongs to that restart's boot alone: a Recovery that turns out to be the boot clears it. A mark an earlier
    /// boot left, which an uncompleted boot's restart arms again, is not cleared by the Recovery that follows.
    private var edgesMarkerArmedAfterCompletion = false

    private var pending: PendingRun? { didSet { publishSnapshotActivity() } }
    /// Which start the preparation in hand belongs to: a start the person
    /// stopped before the runtime ran moves it on, and the preparation, which
    /// goes on to its end, then drops its launch.
    private var launchGeneration = 0
    /// The preparation of the start in hand, from the first file it touches
    /// until it hands the run to the runtime or ends. It owns the guest's files
    /// for that span, and goes on after the person stops the start: a start
    /// asked for since waits for it (`startIfReady`), and so does whatever else
    /// writes the files (`settleGuestFiles`).
    private var preparation: Task<Void, Never>?
    /// The changes of the guest's files from Home (`withGuestFiles`: setting
    /// the guest up, erasing it, the update's Restore) from the moment they are
    /// asked for until they end. A start asked for meanwhile waits for them
    /// (`startIfReady`): one that waited behind a preparation must not be let
    /// in ahead of a change that was asked for before it.
    private var fileChanges = 0
    /// The start `preparation` belongs to, so that the end of one that was
    /// stopped does not clear its successor.
    private var preparationGeneration = -1
    /// The person's stop of the run in hand (`RunStop`), from the launch until
    /// the run's end is reported.
    private var runStop: RunStop?
    #if DEBUG
    /// A test's stand-in for the load of the runtime, which answers whether it
    /// loaded.
    var loadRuntimeOverride: (@MainActor () -> Bool)?
    /// A test's stand-in for the preparation of the files, where it holds a
    /// start.
    var prepareFilesOverride: (@MainActor (Guest) async throws -> Void)?
    /// A test's stand-in for the runtime's run, which ends with the result
    /// it returns.
    var guestRunOverride: (@Sendable () -> Int32)?
    /// A test's stand-ins for the debugger side of the JIT: whether a
    /// debugger that serves is attached, and the answer to a request, which a
    /// test can hold in flight.
    var jitAttachedOverride: (@Sendable () -> Bool)?
    var prepareJitOverride: (@Sendable (Bool, JitShape) async -> JitAnswer)?
    /// A test's stand-in for the wake of a guest the space paused, which a test holds while things happen to the
    /// guest that the wake lets run.
    var wakeGuestOverride: (@MainActor () async -> Void)?
    /// A test's stand-in for the result of the silent speech check.
    var speechCheckPassedOverride: Bool?
    /// The write of the speech default under way, for a test to wait on.
    var speechDefaultWriteUnderWay: Task<Void, Never>? { speechDefaultWriteTask }
    #endif
    /// The person stopped this start (`stopGuest`); the run's end says so.
    var userStopped = false
    private var launching = false { didSet { publishSnapshotActivity() } }
    private var preparing = false { didSet { publishSnapshotActivity() } }
    /// The snapshot operation under way (`SnapshotDriver`). It clears the
    /// field itself before it ends, so what waits for it never sees it set.
    private var snapshotOperation: Task<Void, Never>?
    /// What that operation is.
    private var snapshotWork: SnapshotWork? { didSet { publishSnapshotActivity() } }
    /// A guest is being created or erased.
    private var storageBusy = false { didSet { publishSnapshotActivity() } }
    /// The operations finished so far (`SnapshotActivity.revision`).
    private var snapshotRevision = 0 { didSet { publishSnapshotActivity() } }
    /// What the snapshot driver is doing, as the model has it.
    private(set) var activity = SnapshotActivity()
    var activityChanged: (@MainActor (SnapshotActivity) -> Void)?
    /// What stopped the last attempt in this process to finish a restore that
    /// did not finish; the listing carries it.
    private var rollForwardFailure: SnapshotFailure?
    private(set) var view: GuestMetalView?
    private var geometry: GuestDisplayGeometry?
    private var bootStartedAt = Date()
    private(set) var runStartedAt: Date?
    /// The memory, in MiB, the run in progress was started with; what a
    /// refusal of it by the host names.
    private var runMemoryMiB = 0
    private var thermalObserver: NSObjectProtocol?
    /// The sink of the run's console; a test sets its own.
    var console: ConsoleSink?
    #if !NO_JIT
    /// The debugger side of the JIT, as the launch's environment sets it.
    private let jitDebugger: JitDebugger
    #endif
    #if DEBUG
    /// The engine the last launch stated to the runtime (a test reads it).
    private(set) var statedEngine: StartEngine?
    #endif

    init(
        model: AppModel, storage: TwoDiskStorage, marker: PauseMarker, keyStore: AdbKeyStore = AdbKeyStore(),
        sessionRecord: URL? = nil, cameraDirectory: URL? = nil,
        freeSpace: @escaping @Sendable () -> UInt64 = { AppEntry.freeStorageBytes() },
        keyboardMouse: KeyboardMouse? = nil, thermalOpener: (any GuestStreamOpener)? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment, runClock: GuestRunClock = GuestRunClock()
    ) {
        clock = runClock
        #if !NO_JIT
        self.jitDebugger = JitDebugger(environment: environment)
        #endif
        self.thermalOpener = thermalOpener
        self.model = model
        self.keyboardMouse =
            keyboardMouse
            ?? KeyboardMouse.live(supportsMouse: model.host.supportsPointer) {
                [weak model] wanted in model?.pointerLockWanted = wanted
            }
        stylus = model.host.hasStylusDevice ? GuestStylusState.forRuntime() : nil
        // Nothing reaches the guest's stylus before a run is in front.
        stylus?.isActive = false
        self.preferences = PreferenceKeeper(model: model)
        self.storage = storage
        partials = PartialSweepLedger(directory: storage.locations.directory)
        textMessageNotice = TextMessageNotice(directory: storage.locations.directory)
        self.keyStore = keyStore
        self.sessionRecord = sessionRecord
        self.cameraDirectory = cameraDirectory
        self.freeSpace = freeSpace
        let bound = GuestGPUHoldBound()
        let effects = LivePauseEffects(bound: bound)
        pauseEffects = effects
        livePortForwarding = LivePortForwarding(effects: effects.queue)
        let settings = LiveMediaSettings()
        mediaSettings = settings
        let background = LiveBackground()
        self.background = background
        #if NO_BACKGROUND_MODES
        // No guest is kept behind the screen, so no call gives way to one and
        // the policy has none to ask about (no CallKit in this build).
        let callActive: () -> Bool? = { nil }
        #else
        let calls = LiveCallProbe()
        let callActive: () -> Bool? = { calls.isCallConnected }
        #endif
        let mediaEffects = LiveMediaEffects(
            queue: effects.queue, bound: bound, owner: effects.owner,
            microphone: { [weak model] closed in model?.microphone?.setClosedInBackground(closed) })
        pause = PauseController(
            effects: effects, marker: marker, runClock: clock,
            media: MediaBackground(
                effects: mediaEffects, timers: LivePauseTimers(), mode: { settings.mode() }, run: { settings.run() },
                window: { [background] in background.windowState },
                callActive: callActive))
        background.pause = pause
        #if !NO_BACKGROUND_MODES
        // A call that takes no audio session says nothing to the policy but
        // the system's list of calls: a guest kept for a window or for media
        // is paused when one begins.
        calls.onChange = { [weak pause] in pause?.callStateChanged() }
        background.window.wanted = { [weak self] in self?.windowWanted ?? false }
        mediaEffects.stopWindow = { [background] in background.window.stop() }
        mediaEffects.makeFreezing = { [weak self] in self?.makeHeldGPUFreezing() }
        #endif
        settings.mode = { [weak self] in self?.effectiveBackgroundMode ?? .pause }
        settings.run = { [weak self] in self?.mediaRunConditions ?? MediaRunConditions(booted: false) }
        pause.onMediaChanged = { [weak self] in self?.mediaChanged() }
        pause.onGuestCanBeAskedChanged = { [weak self] canBeAsked in
            self?.clipboard?.setGuestPaused(!canBeAsked)
            self?.faceIDLink?.setGuestPaused(!canBeAsked)
            self?.speech?.setAskable(canBeAsked)
            self?.updateAndroidTurnWatch()
            if canBeAsked { self?.writeSpeechDefaultIfEligible() }
        }
        media.effects = mediaEffects
        // A listener that was lost while the guest slept is opened again once
        // the guest is awake, which is later than the application's
        // activation.
        pause.onGuestAwake = { [weak self] in
            self?.model?.reopenAdbListenerIfLost()
            // The guest's input runs again: the Pencil may begin.
            self?.updateKeyboardMouse()
        }
        // The boot screen counts a start by the guest's running time, not by
        // the wall clock: neither a span in the background nor a correction of
        // the date moves it.
        model.clock = { [clock] in clock.seconds }
        effects.statistics = { [weak self] in await self?.readStatistics() }
        model.microphone = MicrophoneController(model: model, source: SystemMicrophoneSource()) {
            // The runtime is told the setting and never asks the system
            // itself; a guest records silence while access is out of reach.
            _ = kernarium_runtime_loader_set_microphone($0 ? 1 : 0)
        }
        // iOS's denial of the network, from the system's path while a watch is
        // wanted (the model decides when); the path monitor calls back for a
        // change of the path alone.
        model.networkWatcher = NetworkAccessWatcher(source: SystemNetworkPathSource())
        model.location = LocationController(model: model, source: hostLocation.access) { [weak self] in
            self?.updateLocation()
        }
        // The guest's receiver powers up when an Android app wants a position
        // and again when it stops; the loader delivers each event on the main
        // queue.
        kernarium_runtime_loader_set_location_receiver_handler { @Sendable [weak self] powered in
            MainActor.assumeIsolated {
                self?.location.receiverPower(powered)
                self?.model?.locationReceiverChanged(powered)
            }
        }
        // The camera is read once, when the guest starts; the runtime says
        // what the host is doing for it (the notice for other apps sharing the
        // screen), delivered on the main queue.
        model.camera = CameraController(model: model, source: SystemCameraSource())
        kernarium_runtime_loader_set_camera_state_handler { @Sendable [weak model] state in
            MainActor.assumeIsolated { model?.cameraCaptureChanged(Self.cameraCapture(runtimeState: state)) }
        }
        model.hapticsAvailable = hapticsAvailable
        self.keyboardMouse.setPointerAsTouch(model.pointerAsTouch)
        self.iosKeyboard.activeDidChange = { [weak self] active in
            self?.model?.session.iosKeyboardActive = active
        }
        self.iosKeyboard.statusDidChange = { [weak self] status in
            self?.model?.session.iosKeyboardStatus = status
        }
        self.iosKeyboard.guestDisplayMetrics = { [weak self] in
            guard let self, let view = self.view, let geometry = self.geometry else { return nil }
            let frameInWindow = view.convert(view.bounds, to: nil)
            return (frameInWindow, GuestInputCoordinateSpace.boundedDisplaySize(geometry.pixelSize))
        }
        self.iosKeyboard.adbContext = { [weak self] in
            guard let self, let identity = self.adbIdentity else { return nil }
            return (identity, self.clock)
        }
        observeLifecycle()
        observeRotationPolicy()
        observeOverlay()
        preferences.start()
    }

    // MARK: Storage

    func create(_ guest: Guest, progress: @escaping @Sendable (Double) -> Void) async throws -> Guest {
        defer { model?.host.freeStorageBytes = AppEntry.freeStorageBytes() }
        return try await withGuestFiles {
            storageBusy = true
            defer {
                snapshotRevision += 1
                storageBusy = false
            }
            return try await storage.create(guest, progress: progress)
        }
    }

    func withdrawFaceIDConsent() async throws {
        try await withGuestFiles {
            storageBusy = true
            defer { storageBusy = false }
            // The generation first, as `erase` does: one that cannot be retired leaves the guest as it was.
            try retireFaceIDGeneration()
            try storage.withdrawFaceID()
        }
    }

    func readGuestBack() throws -> Guest? { try storage.load() }

    func erase(progress: @escaping @Sendable (Double) -> Void) async throws {
        defer { model?.host.freeStorageBytes = AppEntry.freeStorageBytes() }
        // The snapshots go with the guest: an operation on them finishes first,
        // and so does the preparation of a start that was stopped.
        try await withGuestFiles {
            storageBusy = true
            defer {
                snapshotRevision += 1
                storageBusy = false
            }
            // The next guest is a new one: no tag of the old one is made again. The generation is retired while the
            // guest is still whole, so that an erase that stops after its data went leaves none for a new Android to
            // find; one that cannot retire it leaves the guest as it was. The storage turns the switch off before
            // it removes anything.
            try retireFaceIDGeneration()
            try await storage.erase(progress: progress)
            partials.diskErased()
            // The next guest boots with a key of its own.
            keyStore.delete()
            adbIdentity = nil
        }
    }

    func setUpRefusal() -> SetUpRefusal? { storage.setUpRefusal() }

    func repairSettings(_ guest: Guest) async throws -> Guest {
        try await withGuestFiles {
            storageBusy = true
            defer {
                snapshotRevision += 1
                storageBusy = false
            }
            return try storage.repairSettings(guest)
        }
    }

    /// Changes the guest's files from Home. The change owns them from the
    /// moment it is asked for, before its first wait, so a start asked for
    /// after it does not begin until it has ended; it then waits until nothing
    /// else writes them, and refuses if a start or the run took them first (a
    /// start that was under way when it was asked for, and went on to the
    /// runtime): the end of a preparation does not say that the files are idle.
    private func withGuestFiles<Value>(_ change: () async throws -> Value) async throws -> Value {
        fileChanges += 1
        defer {
            fileChanges -= 1
            startIfReady()
        }
        await settleGuestFiles()
        guard
            !SnapshotRules.runtimeActive(running: runActive, pending: false, launching: launching, preparing: preparing)
        else { throw GuestFilesTaken() }
        return try await change()
    }

    /// What a change of the guest's files says when a start or the run holds
    /// them: the snapshots' own words.
    private struct GuestFilesTaken: LocalizedError {
        var errorDescription: String? { String(localized: "Not while the virtual machine is starting or running.") }
    }

    func save(_ guest: Guest) throws {
        try storage.save(guest)
    }

    // MARK: Starting

    func startPlan() -> StartPlan? {
        storage.startPlan()
    }

    func firstBootPending() -> Bool {
        storage.firstBootPending()
    }

    func measuredUsedBytes() -> UInt64 {
        storage.measuredUsedBytes()
    }

    func guestIdentifiers() -> GuestIdentifiers {
        GuestIdentifiers.reading(
            identityFile: InstanceFiles(directory: storage.locations.directory).identity,
            adbKey: adbIdentity?.publicKeyLine, timeZones: [bootTimeZone, GuestTimeZone.current()].compactMap { $0 })
    }

    /// The update's Restore: after the snapshot operation under way, as a
    /// start is. It changes the guest's files (it completes a snapshot
    /// restore that did not finish first), so what a screen has listed is stale.
    func restoreUpdate() async throws {
        defer { model?.host.freeStorageBytes = AppEntry.freeStorageBytes() }
        try await withGuestFiles {
            // A guest being set up or erased has no update to restore.
            guard !storageBusy else { return }
            defer { snapshotRevision += 1 }
            do {
                try storage.restoreUpdate()
                rollForwardFailure = nil
            } catch let unfinished as SnapshotRestoreUnfinished {
                rollForwardFailure = SnapshotFailure(unfinished.cause)
                throw unfinished
            }
        }
    }

    /// A restore that began in an earlier process and could not be finished
    /// at launch (`TwoDiskStorage.recoverSnapshots`): the listing says so.
    func snapshotRecoveryFailed(_ error: any Error) {
        let cause = (error as? SnapshotRestoreUnfinished)?.cause ?? error
        rollForwardFailure = SnapshotFailure(cause)
    }

    func begin(guest: Guest, mode: StartMode, kind: BootKind) {
        // The record of the run before moves aside, so that the one at its
        // place from here on is this run's (`RunRecord`).
        if let retirement = runRecord?.retire() { model?.bootRecord?.retired(retirement) }
        // The previous display is removed on return to Home. Wait for the
        // new boot's view to lay out before starting another runtime.
        view = nil
        geometry = nil
        launchGeneration += 1
        userStopped = false
        // A preparation of a start that was stopped is still the owner of
        // `launching` and of the guest's files: this start waits for it to end
        // (`startIfReady`, and the end of that preparation).
        pending = PendingRun(guest: guest, mode: mode, kind: kind)
        startIfReady()
    }

    /// The person stopped the start. The application states the intent at once
    /// and asks nothing of the runtime on the main actor: the guest is asked to
    /// write its storage back and then stopped, through the queue of the
    /// runtime's other waiting calls, and the stop is made again until the run
    /// ends (`RunStop`).
    func stopGuest() {
        userStopped = true
        // A boot that waits for the return is let go: it ends at its stop.
        pauseEffects.launchHold?.open()
        if runActive, let stop = runStop {
            faceIDLink?.guestIsGoingDown()
            // The run returns, and `finished` reports it as the person's.
            if stop.request() { pauseEffects.deliverStop(stop) }
            return
        }
        // The runtime has not run: the start ends here. A preparation under
        // way goes on to its end, since it is the guest's files that it
        // writes, and drops its launch.
        launchGeneration += 1
        // A start that waits at the JIT decision ends with it: its question is
        // answered Stop in this turn, and the await in `prepareAndLaunch`
        // returns to find the generation moved (it releases `launching`).
        model?.jitCoordinator.stopAskingStart()
        model?.jitQuestion = nil
        pending = nil
        userStopped = false
        model?.runEnded(RunEnd(result: 0, stoppedByUser: true, beforeRuntime: true), uptimeSeconds: nil)
    }

    /// The display view has a size. The first layout after a run is wanted
    /// starts it.
    func viewDidLayout(_ view: GuestMetalView, _ geometry: GuestDisplayGeometry) {
        // Where a request was shown may be gone: it ends where the window, the scene or the view changed.
        faceIDLink?.presentationMayHaveChanged()
        // Removing the guest screen can lay it out once more. A completed
        // run must not take ownership of that retired view again.
        guard pending != nil || launching else { return }
        if self.view !== view { view.resizeDidEnd = { [weak self] in self?.handNextBootItsValue() } }
        self.view = view
        if pending != nil, self.geometry == nil {
            model?.startTimeline?.reach(.layout, at: clock.seconds)
        }
        self.geometry = geometry
        // A resize that is under way reports the sizes it passes through; the size it ends at is handed on then.
        if !view.umlGuestResizeInProgress { handNextBootItsValue() }
        startIfReady()
    }

    /// The next boot's value is made from the display's size as well as from the shape Android holds: it follows a
    /// rotation or a resize of the window that leaves the shape as it is.
    private func handNextBootItsValue() {
        if model?.releaseTakesEdgesAtBoot == true { tellNextBoot(edges.link.held) }
    }

    private func startIfReady() {
        guard let run = pending, !launching, fileChanges == 0, view != nil, geometry != nil else { return }
        pending = nil
        speechCheck?.cancel()
        launching = true
        let generation = launchGeneration
        preparationGeneration = generation
        preparation = Task {
            await prepareAndLaunch(run, generation: generation)
            // A start asked for meanwhile has its own preparation by now.
            if preparationGeneration == generation { preparation = nil }
        }
    }

    /// The person stopped the start that this preparation is for.
    private func launchWasStopped(_ generation: Int) -> Bool {
        guard generation != launchGeneration else { return false }
        preparing = false
        launching = false
        model?.preparingDisk = false
        model?.diskProgress = nil
        // A start asked for since waits for this preparation to end.
        startIfReady()
        return true
    }

    private func prepareAndLaunch(_ run: PendingRun, generation: Int) async {
        // The JIT decision comes first: a person who is asked "Start without
        // JIT?" and stops leaves the guest's files as they were (no update
        // applied, no unfinished-update card).
        let decision = await decideJit(for: run, generation: generation)
        if launchWasStopped(generation) { return }
        guard let decision else {
            // The question ended without the application's Stop: the start
            // ends as one does.
            stopGuest()
            _ = launchWasStopped(generation)
            return
        }
        model?.startTimeline?.reach(.jit, at: clock.seconds)
        preparing = true
        do {
            try await prepareFiles(for: run.guest) { fraction in
                Task { @MainActor in self.preparingDisk(fraction) }
            }
        } catch {
            if launchWasStopped(generation) { return }
            preparing = false
            end(
                startFailure: "the disk could not be prepared: \(error.localizedDescription)",
                cause: isOutOfSpace(error) ? .noSpace : .unpreparedFiles)
            return
        }
        if launchWasStopped(generation) { return }
        model?.startTimeline?.reach(.files, at: clock.seconds)
        // The guest's adb key, made here when there is none: generating it
        // takes a moment and the main thread does not wait for it. Without
        // one the guest still boots; its adb features then say why they fail.
        let store = keyStore
        adbIdentity = await Task.detached(priority: .userInitiated) { () -> AdbKeyStore.Identity? in
            do {
                return try store.loadOrCreate()
            } catch {
                print("Andarium: the adb key could not be made: \(error)")
                return nil
            }
        }.value
        if launchWasStopped(generation) { return }
        model?.startTimeline?.reach(.adb, at: clock.seconds)
        preparing = false
        model?.preparingDisk = false
        await waitForDebuggerRequest(generation: generation)
        if launchWasStopped(generation) { return }
        model?.startTimeline?.reach(.debuggerSettled, at: clock.seconds)
        // The start goes on: the line about the JIT is written once, here.
        if let result = decision.result { model?.jitCoordinator.logStartDecision(result) }
        // The runtime states the release for the translated libraries, or an
        // automation launch leaves it out.
        let extras = StartExtras(
            jit: decision.jit, jitRecord: decision.record, jitChoice: decision.choice,
            translatedLibraries: Self.translatedLibrariesStart(of: model))
        guard let view, let geometry else {
            end(startFailure: "the display is not ready", cause: .screenNotReady)
            return
        }
        launch(run, view: view, geometry: geometry, extras: extras)
    }

    /// The guest's files, ready for the run: a snapshot operation under way
    /// finishes first, and the update rules then apply to what it left (a
    /// restore that did not finish completes here).
    func prepareFiles(for guest: Guest, progress: @escaping @Sendable (Double) -> Void) async throws {
        #if DEBUG
        if let prepareFilesOverride {
            try await prepareFilesOverride(guest)
            return
        }
        #endif
        await settleSnapshotOperation()
        do {
            try await storage.prepareStart(guest, progress: progress)
            rollForwardFailure = nil
        } catch let unfinished as SnapshotRestoreUnfinished {
            rollForwardFailure = SnapshotFailure(unfinished.cause)
            throw unfinished
        }
    }

    /// What a start decided about the JIT, with the words its record carries.
    private struct JitStartDecision {
        /// The coordinator's result, which writes the start's line when the
        /// start goes on; nil for a run with no model (nothing was decided).
        var result: JitCoordinator.AskingStartResult?
        var jit: Bool
        var record: StartRecord.Jit
        var choice: StartRecord.JitChoice?
    }

    /// Whether the guest boots on the JIT (`JitCoordinator.decideStartAsking`),
    /// asking a person who turned JIT on before it boots without. nil when the
    /// start was stopped at the question.
    ///
    /// Nothing is presented for a start that has been stopped since (the
    /// generation moved): the question is answered Stop at once and shows
    /// nothing. The boot screen's clock is held while the question shows.
    private func decideJit(for run: PendingRun, generation: Int) async -> JitStartDecision? {
        guard let model else { return JitStartDecision(result: nil, jit: false, record: .noDebugger) }
        let shape = JitShape(memoryMiB: run.guest.memoryMiB, processorCount: run.guest.cores)
        var shown: JitQuestion?
        let result = await model.decideStartOnJit(
            shape,
            isCurrent: { launchGeneration == generation },
            present: { question in
                guard launchGeneration == generation else {
                    question.answer(.stop)
                    return
                }
                shown = question
                model.jitQuestion = question
                holdStartClockForJitQuestion()
            })
        if let shown, model.jitQuestion === shown { model.jitQuestion = nil }
        releaseStartClockForJitQuestion()
        guard let words = result.startRecordWords else { return nil }
        if launchGeneration == generation { model.releaseRootChoicesAfterJitDecision() }
        // A start that goes on ends Home's call to StikDebug and the words of
        // its timeout; the decision above has read them.
        model.jitCoordinator.endStikDebugWait()
        return JitStartDecision(result: result, jit: result == .jit, record: words.jit, choice: words.choice)
    }

    /// The runtime stops every thread of the process while it serves a
    /// request of the debugger, and the guest must not run under the debugger:
    /// a start whose decision came while a request goes on (the person chose
    /// "Start without JIT" while it prepared) waits for the request's answer
    /// before the guest boots. The boot screen says "Preparing JIT" meanwhile,
    /// and a Stop ends the wait.
    private func waitForDebuggerRequest(generation: Int) async {
        guard let model, model.jitCoordinator.requestInFlight else { return }
        model.preparingJit = true
        defer { model.preparingJit = false }
        while model.jitCoordinator.requestInFlight, launchGeneration == generation {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    #if !NO_JIT
    func jitDebuggerAttached() -> Bool {
        #if DEBUG
        if let jitAttachedOverride { return jitAttachedOverride() }
        #endif
        return jitDebugger.attached()
    }

    func jitMemoryFits(_ shape: JitShape) -> Bool {
        jitDebugger.memoryFits(shape)
    }

    func prepareJit(wanted: Bool, shape: JitShape) async -> JitAnswer {
        #if DEBUG
        if let prepareJitOverride { return await prepareJitOverride(wanted, shape) }
        #endif
        return await jitDebugger.prepare(wanted: wanted, shape: shape, flavor: Self.androidFlavor)
    }
    #else
    // A build without the JIT has no debugger: nothing is attached, no prepared
    // memory holds a guest, and a request is never made (`jitAvailable` stays false).
    func jitDebuggerAttached() -> Bool { false }
    func jitMemoryFits(_ shape: JitShape) -> Bool { false }
    func prepareJit(wanted: Bool, shape: JitShape) async -> JitAnswer { .disabled }
    #endif

    private func preparingDisk(_ fraction: Double) {
        guard preparing, let model else { return }
        model.preparingDisk = true
        model.diskProgress = fraction
    }

    private func end(startFailure: String, memoryRefusedMiB: Int? = nil, cause: StartCause? = nil) {
        print("Andarium: cannot start the guest: \(startFailure)")
        // The start is over: nothing owns the launch any more.
        preparing = false
        launching = false
        // Every way here is before the runtime ran the guest: what the start changed beforehand, the
        // root choices, is put back as a Stop on the JIT question puts it back.
        model?.runEnded(
            RunEnd(
                result: -1, startFailure: startFailure, memoryRefusedMiB: memoryRefusedMiB, beforeRuntime: true,
                cause: cause),
            uptimeSeconds: nil)
    }

    /// What a start decides before the runtime runs, beyond the guest: on a
    /// device, whether the guest boots on the JIT engine.
    private struct StartExtras: Sendable {
        var jit = false
        /// What the start's record says of the decision about the JIT.
        var jitRecord: StartRecord.Jit?
        var jitChoice: StartRecord.JitChoice?
        /// The engine this start runs on: what the record names and the
        /// runtime is told.
        var engine: StartEngine { StartEngine(jit: jit) }
        /// What the start does about the translated libraries. It has no
        /// default, so that a start cannot forget to ask the row.
        var translatedLibraries: TranslatedLibrariesStart
    }

    /// What a start does about the translated libraries; a start with no model
    /// (none runs) has no framework to use.
    static func translatedLibrariesStart(of model: AppModel?) -> TranslatedLibrariesStart {
        model?.translatedLibrariesStart() ?? TranslatedLibrariesStart(buildCarries: false, keptOut: false)
    }

    /// What the boot request says of the translated libraries
    /// (`android_aot_disabled`): 1 keeps the release out of the launch, where a
    /// build with the framework has an automation launch that keeps them out,
    /// and 0 states it.
    nonisolated static func aotDisabled(for start: TranslatedLibrariesStart) -> UInt32 {
        start.statesRelease ? 0 : 1
    }

    /// Loads the runtime this application's guest runs on, and says whether it did.
    private func loadRuntime() -> Bool {
        #if DEBUG
        if let loadRuntimeOverride { return loadRuntimeOverride() }
        #endif
        return kernarium_runtime_loader_select(Self.androidFlavor) == 0
    }

    private func launch(
        _ run: PendingRun, view: GuestMetalView, geometry: GuestDisplayGeometry, extras: StartExtras
    ) {
        guard loadRuntime() else {
            end(startFailure: "the runtime could not be loaded", cause: .damagedApp)
            return
        }
        let timeline = model?.startTimeline
        let clock = clock
        timeline?.reach(.runtimeLoaded, at: clock.seconds)
        // The runtime is loaded and has no network yet: it holds the forwards
        // and the device search the start handed over before the network is made.
        livePortForwarding.runtimeLoaded()
        liveLocalDiscovery.runtimeLoaded()
        // The runtime refuses a size this host does not admit, and the
        // settings never offer one, so this is a safety net: say why rather
        // than end on the runtime's bare result.
        guard kernarium_runtime_loader_guest_memory_admitted(UInt32(clamping: run.guest.memoryMiB)) != 0 else {
            end(
                startFailure: MemoryRefusal.reason(
                    memoryMiB: run.guest.memoryMiB,
                    ceilingMiB: Int(kernarium_runtime_loader_guest_memory_ceiling_mib())),
                memoryRefusedMiB: run.guest.memoryMiB)
            return
        }
        // A denial of the network the notice is up for began before this run
        // loaded the runtime; its record notes it from the start.
        model?.reportNetworkDenial()
        // The runtime boots a guest that restarts itself again inside the
        // run, and says when. The loader delivers each event on the main
        // queue.
        kernarium_runtime_loader_set_restart_handler { @Sendable [weak self] event, restartCount in
            guard let restart = GuestRestartEvent(event: event, restartCount: restartCount) else { return }
            MainActor.assumeIsolated { self?.guestRestarted(restart) }
        }
        let sink = makeConsoleSink()
        console = sink
        kernarium_runtime_loader_set_console_output_handler { data in MainActor.assumeIsolated { sink.feed(data) } }
        // A Microphone setting the person turned on earlier follows the
        // guest while iOS still allows it; otherwise the guest hears nothing.
        model?.microphone?.guestStarting()

        let stop = RunStop()
        runStop = stop
        beginMedia()
        pause.guestDidStart()
        // A guest whose application is behind the screen when it starts has
        // been paused by the policy already: it boots when the application
        // returns, not before (`LaunchHold`).
        let hold = LaunchHold(held: pause.phase == .paused)
        pauseEffects.launchHold = hold
        runActive = true
        background.guestStarted()
        shuttingDown = false
        bootCompletionHeld = false
        bootReadyHeld = false
        bootStartedAt = Date()
        runStartedAt = Date()
        startThermalObservation()
        let size = GuestInputCoordinateSpace.boundedDisplaySize(geometry.pixelSize)
        let width = UInt32(size.width.rounded(.down))
        let height = UInt32(size.height.rounded(.down))
        view.setGuestDisplay(width: width, height: height)
        UIApplication.shared.isIdleTimerDisabled = true

        let dataDiskPath = storage.dataDiskPath
        let releasePath = storage.releaseDirectory.path
        let dataGiB = storage.dataGiB(for: run.guest)
        reachedBootCompleted = false
        bootIsRecovery = run.mode == .recovery
        androidIsGoingDown = false
        edgesMarkerArmedAfterCompletion = false
        normalRun = run.mode == .normal
        // The boot is watched for the space it writes into (`watchesSpace`).
        updateSpaceWatch()
        // What Android is told of the screen's shape at this boot: the shape the start decided, for the size the
        // guest's display has now, where the scene still needs it. Nothing Android was told in an earlier run
        // stands, and the person's dismissal of the notice was for that run.
        let edgesTold = model?.edgesBootTelling(width: Int(width), height: Int(height))
        toldToNextBoot = edgesTold?.payload
        edges.begin(told: edgesTold?.payload)
        model?.edgesBootToldAtStart = edgesTold != nil
        // A boot that was told the shape is not complete until Android says so: a relaunch that follows a crash
        // finds the file and tells none (`AppModel.edgesBootMarker`).
        let edgesMarkerToArm = edgesTold == nil ? nil : model?.edgesBootMarker
        beginPartialSweep()
        beginAudioHardening()
        // The 120 Hz display is asked for at the start, for the size it boots
        // at, and the runtime decides once whether the run has it: the run
        // has what it granted, which is read as soon as the guest's console
        // answers (`learnDisplayGrant`). It holds until the guest powers off;
        // Low Power Mode, or a screen that shows less, then holds what the
        // guest renders to what that screen shows.
        let asksForHighRefresh =
            model?.asksForHighRefresh(
                displaySize: (Int(width), Int(height))) == true
        // Wide colour is asked for at the start as well, for the run: the runtime decides once, against the
        // boot view's own screen, and every boot of the run states it alike. A window that moves to another screen
        // later changes nothing of it: the glass maps Display P3 for a standard screen at ten bits.
        let asksForWideColour = model?.asksForWideColour() == true
        runHasHighRefresh = false
        displayGrantKnown = false
        model?.runStarted(withHighRefresh: false)
        if normalRun { lowPowerMonitor.start() }
        updateThermal()
        if normalRun { thermalMonitor.start() }
        motionMount.begin(interface: interfaceMotionAxes)
        cameraRotationSent = nil
        updateCameraRotation(policy: rotationPolicy, starting: true)
        updateHaptics()
        updateGameControllers()
        updateLocation()
        inputRunReady = false
        stylus?.runBegan()
        updateKeyboardMouse()
        // The run's clipboard capability is fixed here, from the release, and every boot of the run carries it. What the
        // switch decides, whether copies go both ways by themselves, is fixed here too: not while iOS refuses the reads.
        let clipboardRequested = clipboardOffered
        let clipboardSyncs =
            run.guest.clipboard && model?.clipboardStopped == false && model?.clipboardRowShown == true
        beginClipboard(
            requested: clipboardRequested,
            receivesAndroidCopies: model?.clipboardReceivesAndroidCopies(switchOn: clipboardSyncs) == true,
            automatic: clipboardSyncs)
        beginSpeech()
        // The sensor exists for this run only when the release has it and the person turned Face ID on for this guest.
        let biometricRequested = beginFaceID(for: run.guest)
        beginAndroidTurn()
        let hostFeatures = Self.hostFeatures(
            hapticsAvailable: hapticsAvailable, followsDeviceOrientation: model?.followsDeviceOrientation == true,
            compassAvailable: motion.compassAvailable, highRefresh: asksForHighRefresh, clipboard: clipboardRequested,
            biometric: biometricRequested, wideColour: asksForWideColour)
        let stylusRequested = stylus != nil
        let cameraMode = cameraBootMode()
        let cameraPath = cameraDirectory.map { Self.prepareCalibrationDirectory($0) }?.path
        let bootMode: UInt32 = run.mode == .recovery ? 2 : 1
        // Root: the release's Magisk ramdisk for every normal boot of this run;
        // the model decided it before the start and wrote it with the guest.
        let rootBoot = run.mode == .normal && run.guest.root.startRooted && rootRelease != nil
        // The person's safe start: the run's first boot asks Android for safe mode,
        // and the runtime adds the argument to that boot alone.
        let safeBoot = rootBoot && run.guest.root.startSafe
        let memoryMiB = UInt32(run.guest.memoryMiB)
        runMemoryMiB = run.guest.memoryMiB
        let processorCount = UInt32(run.guest.cores)
        let dotsPerInch = geometry.dotsPerInch
        let adbKeyLine = adbIdentity?.publicKeyLine
        // The zone the host is in now, read at every start: the guest follows
        // it while its own automatic time zone is on.
        let timeZone = GuestTimeZone.current()
        bootTimeZone = timeZone
        // The language a new Android's Setup Wizard starts in: the first of the person's preferred languages Android
        // has, for a guest that has not finished its first start only (`GuestLanguage.forStart`). The guest takes it
        // only while it has never run Android and holds no language of its own, and nothing of it shows on screen.
        let language = GuestLanguage.forStart(
            kind: run.kind, mode: run.mode, firstBootPending: storage.firstBootPending(), safeBoot: safeBoot)
        let sessionRecordPath = sessionRecord?.path
        // What this start chose, and the engine it runs on (the JIT only when a
        // debugger prepared its memory, which `extras.jit` says), and whether
        // another application hosts the process, beside the runtime's record of
        // the session, for a bug report to say.
        // An uncaught exception that ends the process adds its name and reason
        // to the record: the crash report says only "abort() called".
        if let sessionRecord {
            let startRecord = sessionRecord.deletingLastPathComponent()
                .appendingPathComponent(BugReportAttachments.startRecord)
            StartRecord(
                translatedLibraries: extras.translatedLibraries.word, engine: extras.engine.record,
                processID: Int(getpid()), at: Date(), hosted: HostedRun.current,
                jit: extras.jitRecord, jitChoice: extras.jitChoice
            )
            .write(to: startRecord)
            UncaughtExceptionNote.install(startRecord: startRecord)
        }
        print("Andarium: AOT \(extras.translatedLibraries.word.rawValue)")
        // Settings' Stats rows and the capsule say the engine this run is on.
        model?.runStarted(on: extras.engine)
        // The start's one engine decision is stated to the runtime in
        // `runGuest` (`use_jit`), whatever `KERNARIUM_EXECUTION_ENGINE` says, so
        // that the emulator is never asked for a JIT nothing prepared.
        #if DEBUG
        statedEngine = extras.engine
        #endif
        // The run occupies its thread for the guest's whole life and the GPU
        // service reaches the main queue while it starts, so it must not be
        // the main thread. It owns a thread outright rather than a place on
        // the cooperative pool it would block for hours.
        #if DEBUG
        let runOverride = guestRunOverride
        #endif
        let worker = Thread {
            hold.wait()
            // A stop asked for since the launch began keeps the run out of the
            // runtime: the runtime drops a stop from before its run begins.
            guard stop.enter() else {
                stop.end()
                Task { @MainActor in self.finished(result: 0) }
                return
            }
            edgesMarkerToArm?.arm()
            #if DEBUG
            if let runOverride {
                let result = runOverride()
                stop.end()
                Task { @MainActor in self.finished(result: result) }
                return
            }
            #endif
            let result = Self.runGuest(
                view: view, dataDiskPath: dataDiskPath, releasePath: releasePath, dataGiB: dataGiB, bootMode: bootMode,
                width: width, height: height, dotsPerInch: dotsPerInch, memoryMiB: memoryMiB,
                processorCount: processorCount, adbKeyLine: adbKeyLine, timeZone: timeZone,
                sessionRecordPath: sessionRecordPath, hostFeatures: hostFeatures, cameraMode: cameraMode,
                cameraPath: cameraPath, extras: extras, rootBoot: rootBoot,
                safeBoot: safeBoot, edgesValue: edgesTold?.value, language: language, stylus: stylusRequested,
                timeline: timeline, clock: clock
            )
            stop.end()
            Task { @MainActor in self.finished(result: result) }
        }
        worker.name = "andarium-runtime"
        worker.start()
    }

    private nonisolated static func runGuest(
        view: GuestMetalView, dataDiskPath: String, releasePath: String, dataGiB: UInt32, bootMode: UInt32,
        width: UInt32, height: UInt32, dotsPerInch: UInt32, memoryMiB: UInt32,
        processorCount: UInt32, adbKeyLine: String?, timeZone: String?, sessionRecordPath: String?,
        hostFeatures: UInt32, cameraMode: UInt32, cameraPath: String?, extras: StartExtras, rootBoot: Bool,
        safeBoot: Bool, edgesValue: String?, language: String?, stylus: Bool, timeline: StartTimeline?,
        clock: GuestRunClock
    ) -> Int32 {
        // The text lives until the run returns, which is as long as the runtime reads the request.
        let edgesText = edgesValue.flatMap { strdup($0) }
        defer { free(edgesText) }
        let languageText = language.flatMap { strdup($0) }
        defer { free(languageText) }
        return dataDiskPath.withCString { dataDisk in
            releasePath.withCString { release in
                withOptionalCString(adbKeyLine) { adbKey in
                    withOptionalCString(timeZone) { zone in
                        withOptionalCString(sessionRecordPath) { record in
                            withOptionalCString(cameraPath) { calibration in
                                var request = kernarium_runtime_boot()
                                request.struct_size = UInt32(MemoryLayout<kernarium_runtime_boot>.size)
                                request.width = width
                                request.height = height
                                request.dots_per_inch = dotsPerInch
                                request.guest_memory_mib = memoryMiB
                                request.guest_processor_count = processorCount
                                request.android_boot_mode = bootMode
                                // The guest's display always follows the window.
                                request.auto_resize_guest = 1
                                request.android_data_disk_path = dataDisk
                                request.android_release_path = release
                                request.android_data_gib = dataGiB
                                // The conservative launch parameters the default memory was computed with.
                                let parameters = kernarium_runtime_loader_launch_memory_set()
                                request.gpu_budget_application_mib = parameters.application_mib
                                request.gpu_budget_engine_mib = parameters.engine_mib
                                request.gpu_budget_headroom_mib = parameters.headroom_mib
                                // The key adbd authorizes for this boot, or none.
                                request.android_adb_public_key = adbKey
                                // The host's time zone, which the guest applies while its
                                // own automatic time zone is on, or none.
                                request.android_time_zone = zone
                                // Where the runtime records how the session ends.
                                request.session_record_path = record
                                // What the host has that the guest is to find.
                                request.android_host_features = hostFeatures
                                // What the cameras do for the whole run, and where the
                                // colour data a Bayer still teaches is kept.
                                request.android_camera_mode = cameraMode
                                request.android_camera_calibration_path = calibration
                                // The translated libraries need the release stated to the
                                // emulator; an automation launch can keep it out.
                                request.android_aot_disabled = aotDisabled(for: extras.translatedLibraries)
                                // The engine this start runs on, stated either way: the JIT
                                // once its memory is prepared, the gadgets otherwise.
                                request.use_jit = extras.engine.statement
                                // The guest's stylus, on a device that has an Apple Pencil.
                                request.stylus = stylus ? 1 : 0
                                // The release's Magisk-patched ramdisk, or its own.
                                request.android_root = rootBoot ? 1 : 0
                                // The run's first boot starts in Android's safe mode (API 47).
                                request.android_safe_mode = safeBoot ? 1 : 0
                                // The shape of the screen's edges the run's first boot is told (API 53), or none.
                                request.android_display_edges = UnsafePointer(edgesText)
                                // The language a new guest's Setup Wizard starts in (API 68), or none.
                                request.android_language = UnsafePointer(languageText)
                                return withUnsafePointer(to: &request) {
                                    timeline?.reach(.runEntered, at: clock.seconds)
                                    let result = kernarium_runtime_loader_run(view, $0)
                                    timeline?.reach(.runReturned, at: clock.seconds)
                                    return result
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private nonisolated static func withOptionalCString<Output>(
        _ text: String?, _ body: (UnsafePointer<CChar>?) -> Output
    ) -> Output {
        guard let text else { return body(nil) }
        return text.withCString(body)
    }

    /// What the boot request tells the guest the host has
    /// (`android_host_features`): a vibrator, on a device with haptics, a
    /// device orientation to follow, where the guest follows it, a magnetic
    /// field, on a device that can give one, a 120 Hz display, where the
    /// person asked for it and the screen can show it, and the clipboard, where
    /// the release offers it, and the fingerprint sensor, where the release has
    /// it and the person turned Face ID on for this Android, and wide colour,
    /// where the release names it, the screen shows Display P3 and the setting
    /// is on: a run states it once, and every boot of the run carries it alike.
    nonisolated static func hostFeatures(
        hapticsAvailable: Bool, followsDeviceOrientation: Bool = false, compassAvailable: Bool = false,
        highRefresh: Bool = false, clipboard: Bool = false, biometric: Bool = false, wideColour: Bool = false
    ) -> UInt32 {
        (hapticsAvailable ? UInt32(KERNARIUM_RUNTIME_ANDROID_HOST_HAPTICS) : 0)
            | (followsDeviceOrientation ? UInt32(KERNARIUM_RUNTIME_ANDROID_HOST_ORIENTATION) : 0)
            | (compassAvailable ? UInt32(KERNARIUM_RUNTIME_ANDROID_HOST_COMPASS) : 0)
            | (highRefresh ? UInt32(KERNARIUM_RUNTIME_ANDROID_HOST_HIGH_REFRESH) : 0)
            | (clipboard ? UInt32(KERNARIUM_RUNTIME_ANDROID_HOST_CLIPBOARD) : 0)
            | (biometric ? UInt32(KERNARIUM_RUNTIME_ANDROID_HOST_BIOMETRIC) : 0)
            | (wideColour ? UInt32(KERNARIUM_RUNTIME_ANDROID_HOST_WIDE_COLOUR) : 0)
    }

    /// The camera mode the boot request states. iOS may have changed the
    /// camera's access since Home read it: the mode is what it allows at this
    /// moment, and it holds until the guest powers off.
    func cameraBootMode() -> UInt32 {
        model?.camera?.refresh()
        return Self.cameraRuntimeMode(model?.cameraMode ?? .blocked)
    }

    /// Where the colour data a Bayer still teaches is kept. It is derived from
    /// this device's own sensors and learned again at the next photo, so it
    /// stays out of iCloud and computer backups.
    nonisolated static func prepareCalibrationDirectory(_ directory: URL) -> URL {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var target = directory
        var excluded = URLResourceValues()
        excluded.isExcludedFromBackup = true
        try? target.setResourceValues(excluded)
        return directory
    }

    /// The policy with the memory a live camera session of this host holds out
    /// of each budget, as the runtime composes it before the boot: the layout
    /// of the cameras it discovers (which asks iOS for nothing and opens no
    /// session) and the colour data in `calibration`, which the boot reads.
    /// The runtime discovers the cameras for the first budget and keeps them
    /// for the rest. It is the loader's ceiling (which bounds the system
    /// cameras), and not exact, where no runtime can be loaded or it cannot
    /// discover the cameras. Off the main
    /// thread: loading the runtime and discovering the cameras are not quick.
    nonisolated static func cameraReservePlan(for policy: MemoryPolicy, calibration: URL?) -> CameraReservePlan {
        _ = kernarium_runtime_loader_select(androidFlavor)
        var exact = true
        var first: UInt32 = 1
        let planned = withOptionalCString(calibration?.path) { path in
            policy.withCameraReserve { budgetMiB in
                var figureIsExact: UInt32 = 0
                let reserve = kernarium_runtime_loader_plan_camera_reserve_mib(
                    UInt32(clamping: budgetMiB), path, first, &figureIsExact)
                first = 0
                exact = exact && figureIsExact != 0
                return Int(reserve)
            }
        }
        return CameraReservePlan(policy: planned, exact: exact)
    }

    /// The runtime's word for the session's camera mode (KernariumRuntime.h).
    nonisolated static func cameraRuntimeMode(_ mode: CameraMode) -> UInt32 {
        switch mode {
        case .blocked: UInt32(KERNARIUM_RUNTIME_ANDROID_CAMERA_BLOCKED)
        case .live: UInt32(KERNARIUM_RUNTIME_ANDROID_CAMERA_LIVE)
        }
    }

    /// What the runtime's camera state (KernariumRuntime.h) says the host is
    /// doing. A state this application does not know counts as an interruption,
    /// the safe reading: a notice follows only the multitasking one and a blocked
    /// guest's open of a camera.
    nonisolated static func cameraCapture(runtimeState state: Int32) -> CameraCapture {
        switch state {
        case Int32(KERNARIUM_RUNTIME_CAMERA_STATE_IDLE): .idle
        case Int32(KERNARIUM_RUNTIME_CAMERA_STATE_STREAMING): .streaming
        case Int32(KERNARIUM_RUNTIME_CAMERA_STATE_INTERRUPTED_BY_MULTITASKING): .interruptedByMultitasking
        case Int32(KERNARIUM_RUNTIME_CAMERA_STATE_INTERRUPTED_BY_SYSTEM_PRESSURE): .interruptedBySystemPressure
        case Int32(KERNARIUM_RUNTIME_CAMERA_STATE_BLOCKED_IN_USE): .blockedInUse
        default: .interrupted
        }
    }

    // MARK: Android operations

    /// One command in the guest's shell, for what the runtime itself asks of Android (the screen's shape and the
    /// display's rotation). `beforeSend` as in `AdbGuestOperations.shell`.
    private func runtimeShell(
        _ command: String, limit: Duration, beforeSend: (@MainActor @Sendable () throws -> Void)? = nil
    ) async throws -> ShellResult {
        #if DEBUG
        if let runtimeShellOverride { return try await runtimeShellOverride(command, limit, beforeSend) }
        #endif
        return try await operations.shell(command, limit: limit, beforeSend: beforeSend)
    }

    #if DEBUG
    /// A test's stand-in for the guest's shell, which the runtime asks for the screen's shape and the display's
    /// rotation; it is given `beforeSend` to run, as the shell does.
    var runtimeShellOverride:
        (@MainActor (String, Duration, (@MainActor @Sendable () throws -> Void)?) async throws -> ShellResult)?
    #endif

    /// What adb does for the screens, with the key this boot carries.
    var operations: AdbGuestOperations {
        AdbGuestOperations(
            identity: adbIdentity, clock: clock, device: model?.host.name ?? "device", hostFree: freeSpace,
            run: runMark, writeBack: GuestWriteBack(gate: writeBackGate, run: runMark))
    }

    /// The run has a new mark, which its write-back is told of as well: a
    /// request made under the mark before this one is over (`GuestWriteBack`).
    private func renewRunMark() {
        runMark = GuestRunMark.random()
        writeBackGate.begin(run: runMark)
    }

    /// A new run has its own mark, and a normal one sweeps the partial files
    /// that earlier runs left once Android is up, when the record says there
    /// may be some (`PartialFileSweep`). A recovery boot starts no Android to
    /// ask, and a guest that booted without the application's adb key cannot
    /// be asked either.
    private func beginPartialSweep() {
        partialSweep?.runEnded()
        renewRunMark()
        guard normalRun, adbIdentity != nil else {
            partialSweep = nil
            return
        }
        // Each step reads the operations when it runs: the mark it spares is
        // the one current then, which a restart of the guest has renewed.
        partialSweep = PartialFileSweep(
            owed: { [partials] in partials.isOwed },
            storageReady: { [weak self] in await self?.storageReady() },
            sweep: { [weak self] in try await self?.sweepPartialFiles() ?? 0 })
    }

    /// A run turns Android's audio hardening off at each boot that completes (`AudioHardeningOff`), in every
    /// background setting and in every start: a Recovery start boots Android after its "Reboot system now", and that
    /// boot completes in this run, while Recovery itself completes nothing and so asks nothing. A guest that booted
    /// without the application's adb key cannot be asked. The machine follows the run clock: a guest the host holds
    /// still answers nothing, and its attempts wait for the resume.
    private func beginAudioHardening() {
        endAudioHardening()
        guard adbIdentity != nil else { return }
        let clock = clock
        let machine = AudioHardeningOff(
            now: { clock.now }, isPaused: { clock.isPaused }, sleep: audioHardeningSleep)
        audioHardening = machine
        audioHardeningObservers = [
            clock.observePause { [weak machine] in machine?.guestPaused() },
            clock.observeResume { [weak machine] in machine?.guestResumed() },
        ]
    }

    private func endAudioHardening() {
        audioHardeningObservers.forEach { $0() }
        audioHardeningObservers = []
        audioHardening?.runEnded()
        audioHardening = nil
    }

    /// The guest's shell for the command of the boot that has just completed, made here on the main actor so that
    /// the command does not wait for the main actor later (the rest of `reached` runs first, and a boot that an
    /// update began removes its snapshot there).
    private func audioHardeningShell() -> AudioHardeningOff.Shell {
        let run: @Sendable (String, Duration) async throws -> ShellResult
        #if DEBUG
        if let override = audioHardeningShellOverride {
            run = override
        } else {
            let operations = operations
            run = { try await operations.shell($0, limit: $1) }
        }
        #else
        let operations = operations
        run = { try await operations.shell($0, limit: $1) }
        #endif
        return { AudioHardening.output(of: try await run($0, $1)) }
    }

    #if DEBUG
    /// A test's stand-in for the guest's shell, for the audio hardening's command alone.
    var audioHardeningShellOverride: (@Sendable (String, Duration) async throws -> ShellResult)?
    #endif

    /// The sweep, with the mark that is current when it runs. `walk` is what
    /// removes the leftovers in the guest and returns how many.
    func sweepPartialFiles(
        using walk: @Sendable (AdbGuestOperations) async throws -> Int = { try await $0.sweepPartialFiles() }
    ) async throws -> Int {
        let guest = operations
        return try await partials.sweeping(excluding: guest.run) { try await walk(guest) }
    }

    /// The file browser's backend: it reads the operations for each call, as
    /// the key changes with each boot.
    func makeGuestFiles(hostFree: @escaping @Sendable () -> UInt64) -> LiveGuestFiles {
        LiveGuestFiles(operations: { [unowned self] in operations }, partials: partials, hostFree: hostFree)
    }

    func createBugReport(update: @escaping @Sendable (BusyUpdate) -> Void) async throws -> URL {
        try await operations.createBugReport(update: update)
    }

    func guestStallFiles() async -> [BugReportArchive.Entry] {
        await operations.guestProcFiles()
    }

    /// The root the carried release holds, read at launch; nil for a release
    /// with none. The run asks the runtime for the release's own Magisk ramdisk
    /// only while `Guest.root.startRooted` says so.
    var rootRelease: RootRelease?

    var rootApkURL: URL? { rootRelease?.apkURL(in: storage.releaseDirectory) }

    /// The start's decision on the JIT comes before anything else of the preparation (`decideJit`).
    var releasesRootChoicesAtJitDecision: Bool { true }

    var guestShell: (any GuestShell)? { AdbGuestShell(operations: operations) }

    var portForwarding: (any PortForwardingSource)? { livePortForwarding }
    var localDiscovery: (any LocalDiscoverySource)? { liveLocalDiscovery }

    /// The records of this process's runs, where the runtime writes them.
    private lazy var runRecord: RunRecord? = {
        guard let sessionRecord, sessionRecord.lastPathComponent == BugReportAttachments.sessionRecord else {
            return nil
        }
        return RunRecord(in: sessionRecord.deletingLastPathComponent())
    }()

    func currentSessionRecord() -> SessionRecord? { runRecord?.read() }

    func retireRunRecord() { runRecord?.retire() }

    var retiredAnEarlierRun: Bool { runRecord?.retiredAnEarlierRun ?? false }

    func installRootApp() async throws {
        guard let release = rootRelease else { throw CancellationError() }
        let folder = storage.releaseDirectory
        try await operations.installReleaseApk(
            name: (release.apkPath as NSString).lastPathComponent,
            open: { try release.openApk(in: folder, capacity: ApkInstallOperation.chunkBytes) },
            update: { _ in })
    }

    func installApk(
        at url: URL, bypassLowTargetSdkBlock: Bool, update: @escaping @Sendable (BusyUpdate) -> Void
    ) async throws -> ApkInstallOutcome {
        try await operations.installApk(
            at: url, bypassLowTargetSdkBlock: bypassLowTargetSdkBlock, partials: partials, update: update)
    }

    func usbDebugging() async -> Bool? {
        await operations.usbDebugging()
    }

    func storageReady() async -> Bool? {
        await operations.storageReady()
    }

    // MARK: Recovery operations

    func rebootFromRecovery(to target: RecoveryRebootTarget) async throws -> RecoveryControlOutcome {
        try await operations.rebootFromRecovery(to: target)
    }

    func powerOffFromRecovery() async throws -> RecoveryControlOutcome {
        try await operations.powerOffFromRecovery()
    }

    func recoveryGuestLogs() async -> RecoveryGuestLogs {
        await operations.recoveryGuestLogs()
    }

    // MARK: Old app compatibility

    /// The image's `kernarium_oldapp` command, over the application's own adb channel.
    private var oldApps: OldAppCompatibility { OldAppCompatibility(shell: AdbGuestShell(operations: operations)) }

    func listOldApps(limit: Duration?) async -> OldAppListing {
        await oldApps.list(limit: limit ?? OldAppCompatibility.listLimit)
    }

    func setOldApp(_ package: String, on: Bool) async -> OldAppWrite {
        await oldApps.set(package: package, on: on)
    }

    func isOldAppOpen(_ package: String) async -> Bool? {
        await oldApps.isOpen(package: package)
    }

    // MARK: Add to Home Screen

    /// The image's `kernarium_apps` tool, over the application's own adb channel.
    var androidAppsTool: (any AndroidAppsTool)? {
        AndroidAppsCommands(shell: AdbGuestShell(operations: operations))
    }

    /// Android is ready for an app when its boot is complete, its storage is up,
    /// a home activity resolves and its first-run setup is not on the screen.
    /// The guest is asked only while it is awake (a guest being resumed is not
    /// asked), and the wait counts the guest's running time, so the time the
    /// application spends in the background does not run it out.
    func awaitAndroidReady(homeReached: Bool) async -> AndroidAppReadiness.Outcome {
        let shell = AdbGuestShell(operations: operations)
        let clock = clock
        return await AndroidAppReadiness.wait(
            check: { [weak self] in
                guard let self, pause.guestIsAwake else { return .notYet }
                return await AndroidAppReadiness.check(
                    shell: shell, storageReady: { await self.storageReady() }, homeReached: homeReached)
            },
            now: { clock.now },
            sleep: { try? await Task.sleep(for: $0) })
    }

    func smsSenderRules() async -> GuestSms.SenderRules? {
        await GuestSmsChannel(connector: TextMessageConnector()).senderRules()
    }

    func sendSms(_ request: GuestSmsRequest) async -> GuestSmsChannel.Outcome {
        await GuestSmsChannel(connector: TextMessageConnector()).send(request.payload)
    }

    // MARK: Android's screen reader

    func readScreenReader() async -> ScreenReaderState? {
        await operations.screenReader()
    }

    func changeScreenReader(_ on: Bool, services: [String]) async throws -> ScreenReaderState {
        try await operations.changeScreenReader(on, services: services)
    }

    func openAccessibilitySettings() async throws {
        try await operations.openAccessibilitySettings()
    }

    // MARK: ADB over network

    /// The listener on the network addresses, whose every connection is
    /// joined to a fresh stream to the guest's adbd. A listener that ends on
    /// its own is opened again by the model while the application is active.
    private lazy var network = AdbNetworkBridge(
        opener: VsockConnector(),
        onListenerEnded: { [weak self] in
            Task { @MainActor in self?.model?.reopenAdbListenerIfLost() }
        })

    func startAdbOverNetwork(authenticateWithHostKey: Bool, loopbackOnly: Bool) throws {
        if authenticateWithHostKey {
            guard let signer = adbIdentity?.signer else { throw AdbError.keyRejected }
            network.setGuestSigner(signer)
        } else {
            network.setGuestSigner(nil)
        }
        network.setBindScope(loopbackOnly ? .loopbackOnly : .allInterfaces)
        try network.start()
    }

    func stopAdbOverNetwork() {
        network.stop()
        network.setGuestSigner(nil)
        network.setBindScope(.allInterfaces)
    }

    var adbListening: Bool { network.isListening }

    /// The run's own thread publishes its end (`RunStop.end`) before the main
    /// actor hears of it, and a resume that is under way has not woken the
    /// guest: neither gets a listener. The bind is made inside the run's
    /// lock, which the end waits for, so no bind begins after the end is
    /// published.
    func reopenAdbOverNetwork() throws -> Bool {
        guard runActive, pause.guestIsAwake, let stop = runStop else { return false }
        return try stop.whileLive {
            try network.start()
            return true
        } ?? false
    }

    func localNetworkAddress() -> String? {
        LanAddress.current()
    }

    // MARK: Events

    /// The sink of a run's console, which the loader feeds on the main queue in
    /// the order the runtime wrote it. It applies what it finds there and
    /// then, synchronously, so that a report of an old boot cannot overtake the
    /// restart that follows it: the loader delivers the console and the
    /// restart events on the same queue, and any hop of the report's own
    /// would run after the restart's.
    func makeConsoleSink() -> ConsoleSink {
        let timeline = model?.startTimeline
        let clock = clock
        #if FEEDBACK_MAIL
        let retainOutput = true
        #else
        let retainOutput = false
        #endif
        return ConsoleSink(
            report: { [weak self] milestones, bootCompleted, recovery in
                if case .booting = self?.model?.phase, let timeline {
                    let reading = clock.seconds
                    if recovery { timeline.reach(.recovery, at: reading) }
                    for milestone in milestones {
                        if let stage = StartTimeline.Stage(milestone) { timeline.reach(stage, at: reading) }
                    }
                }
                self?.reached(milestones, bootCompleted: bootCompleted, recoveryStarted: recovery)
            },
            goingDown: { [weak self] in
                self?.androidGoingDown()
            },
            zygoteStarted: { [weak self] in
                if case .booting = self?.model?.phase { timeline?.reach(.zygote, at: clock.seconds) }
                self?.zygoteStarted()
            },
            firstByte: { timeline?.reach(.firstByte, at: clock.seconds) },
            retainOutput: retainOutput)
    }

    func bootScreenClosed() { console?.bootScreenClosed() }

    #if FEEDBACK_MAIL
    func startConsoleOutput() -> String? { console?.outputTail }
    #endif

    /// init accepted a request to power off or restart (`ConsoleScanner.shutdownStartedCount`): its adb goes first, so
    /// what runs into its end is no failure of the run's own. The screen's shape is asked no more (`EdgesRuntime`) and
    /// the display's rotation, which asks the same shell, is not set or reported on (`rotation`). The restart that
    /// follows, the run's end, or Android completing its boot again begins anew.
    func androidGoingDown() {
        guard runActive, !androidIsGoingDown else { return }
        androidIsGoingDown = true
        updateAndroidTurnWatch()
        edges.androidGoingDown()
        faceIDLink?.guestIsGoingDown()
        updateGuestRotation()
    }

    /// init started the zygote. At a boot's start that comes before the completion, and the machine of the audio
    /// hardening, which waits for the completion, does nothing. After the boot completed it is the framework
    /// restarting without a new kernel (the watchdog's kill of system_server, a rooted guest's soft reboot): Android
    /// builds its audio service anew without the override, and the completion that follows is a boot of its own
    /// for the machine.
    func zygoteStarted() {
        audioHardening?.guestRestarting()
    }

    /// The application is away while a start is being prepared, before the
    /// runtime runs (a guest that runs is held by `PauseController`, which
    /// stops the clock): the span is not the start's.
    private func holdStartClock() {
        guard !runActive, pending != nil || launching else { return }
        startClockHeld = true
        clock.pause()
    }

    private func releaseStartClock() {
        guard startClockHeld else { return }
        startClockHeld = false
        if !jitQuestionClockHeld { clock.resume() }
    }

    /// The question is on the boot screen: the time it is open is not the
    /// start's.
    private func holdStartClockForJitQuestion() {
        jitQuestionClockHeld = true
        clock.pause()
    }

    /// The question was answered, or its start ended, whichever the answer.
    private func releaseStartClockForJitQuestion() {
        guard jitQuestionClockHeld else { return }
        jitQuestionClockHeld = false
        if !startClockHeld { clock.resume() }
    }

    func reached(_ milestones: [BootMilestone], bootCompleted: Bool, recoveryStarted: Bool) {
        guard let model else { return }
        // The guest's display exists, so the runtime has decided what it
        // granted the run: before the screen the run is shown on is.
        learnDisplayGrant()
        // The guest console answers, so the emulator exists and takes requests
        // for the keyboard and the mouse.
        if !inputRunReady {
            inputRunReady = true
            updateKeyboardMouse()
        }
        let seconds = Int(Date().timeIntervalSince(bootStartedAt))
        // Before the milestones: the boot screen ends at `.ready` and shows
        // what the guest turned out to be.
        if recoveryStarted {
            bootIsRecovery = true
            model.bootTracker.noteRecovery()
            // Recovery is told no shape (the runtime leaves the argument out): what a restart in place carried over
            // is not its, so the guest stands in the safe area and nothing is kept for the boot after it.
            tellNextBoot(nil)
            edges.begin(told: nil)
            model.edgesBootToldAtStart = false
            // The mark is cleared only if this restart armed it for the boot that turned out to be Recovery.
            if edgesMarkerArmedAfterCompletion { model.edgesBootMarker?.disarm() }
            edgesMarkerArmedAfterCompletion = false
        }
        if bootCompleted {
            // A restart of Android's framework completes again in the same boot.
            if !reachedBootCompleted { bootCompletedAt = clock.now }
            reachedBootCompleted = true
            androidIsGoingDown = false
            updateAndroidTurnWatch()
            // A guest the person is shutting down is asked for nothing more: its completion is recorded below, and
            // what it starts on the guest waits for a shut-down that does not end the run.
            let shutDownUnderWay = shuttingDown
            if shutDownUnderWay { bootCompletionHeld = true }
            if !shutDownUnderWay {
                clipboard?.guestDidBoot()
                writeSpeechDefaultIfEligible()
                // First, so that the command is on its way before a player makes a track.
                audioHardening?.guestBooted(shell: audioHardeningShell())
            }
            // Android's completion is the end of what a told boot owed (`AppModel.edgesBootMarker`): a boot that
            // told nothing leaves what an earlier boot owes alone.
            if model.edgesBootToldAtStart { model.edgesBootMarker?.disarm() }
            edgesMarkerArmedAfterCompletion = false
            if !shutDownUnderWay {
                edges.androidIsUp()
                partialSweep?.guestBooted()
            }
            updateThermal()
            updateGuestRotation()
            updateSpaceWatch()
            updateIosKeyboard()
            // An update counts as applied once its start has booted, whatever
            // happens to the application after that.
            do {
                try storage.bootCompleted()
                // The sensor connects for a normal boot whose record says it booted, never before: until then the
                // data is tentative, and a tag made on it would outlive an update that is restored. Recovery has no
                // sensor, whatever its console says.
                if !bootIsRecovery && !shutDownUnderWay { faceIDLink?.guestDidBoot() }
            } catch {
                print("Andarium: the guest's record was not updated: \(error.localizedDescription)")
                if !bootIsRecovery { faceIDLink?.bootNotRecorded() }
            }
        }
        for milestone in milestones {
            // The boot screen's end is Android's: the root app step and the start of the session follow it, and
            // neither is made while the guest is being shut down.
            if milestone == .ready && shuttingDown {
                bootReadyHeld = true
                continue
            }
            if model.bootTracker.reach(milestone, atSeconds: seconds) {
                print("Andarium: boot reached \(milestone) at \(seconds) s")
            }
        }
    }

    /// A shut-down that does not end the run leaves the guest as it was, and a completion that arrived meanwhile
    /// is taken up now (`reached`), unless the person has stopped the guest or Android is going down, which the
    /// completion would take back.
    private func takeUpHeldBoot() {
        let completed = bootCompletionHeld
        let ready = bootReadyHeld
        bootCompletionHeld = false
        bootReadyHeld = false
        guard runActive, !userStopped, !androidIsGoingDown, completed || ready else { return }
        reached(ready ? [.ready] : [], bootCompleted: completed, recoveryStarted: false)
    }

    /// Gives the runtime the value that the guest's next boot in this run carries (API 53): what Android is taken
    /// to hold, for the guest display's size now, or none where it is unknown, forgotten or failed, or the release
    /// does not take the shape at boot. A race with the restart's composition is harmless: the framework checks the
    /// size against its display's, and the exchange after boot checks the rest.
    func tellNextBoot(_ held: EdgesPayload?) {
        guard runActive else { return }
        var value: String?
        if model?.releaseTakesEdgesAtBoot == true, let held, let geometry {
            let size = GuestInputCoordinateSpace.boundedDisplaySize(geometry.pixelSize)
            value = EdgesBootValue.value(
                for: held, width: Int(size.width.rounded(.down)), height: Int(size.height.rounded(.down)))
        }
        toldToNextBoot = value == nil ? nil : held
        nextBootEdgesSink(value)
    }

    func guestRestarted(_ event: GuestRestartEvent) {
        print("Andarium: \(event)")
        // The old guest is gone as the restart begins, and the replacement
        // registers before its console answers: work queued for the old one
        // starts on neither.
        if case .began = event { pauseEffects.owner.advance() }
        if case .booted = event { guestRestartedMedia() }
        guard case let .began(restartCount) = event, let model else { return }
        model.guestRestartsCounted(restartCount)
        // The boot that follows is another one: it ends an update only by
        // reaching sys.boot_completed itself, and its console is read afresh.
        let previousBootCompleted = reachedBootCompleted
        reachedBootCompleted = false
        // What a shut-down held was the old boot's.
        bootCompletionHeld = false
        bootReadyHeld = false
        // The ramdisk of the boot that follows is picked again, so it is Recovery only if its console says so.
        bootIsRecovery = false
        androidIsGoingDown = false
        updateAndroidTurnWatch()
        // The boot that follows is told what Android held (`tellNextBoot`), so the guest keeps its area across it.
        edges.begin(told: toldToNextBoot)
        model.edgesBootToldAtStart = edges.link.outcome == .boot
        if model.edgesBootToldAtStart { model.edgesBootMarker?.arm() }
        edgesMarkerArmedAfterCompletion = model.edgesBootToldAtStart && previousBootCompleted
        console?.restarted()
        // No import outlives the restart (the browser stops its transfer
        // below and the guest's adb connections end with it), so the files of
        // the run so far are leftovers to the boot that follows. Only the
        // removal of a cut-off import's own partial file waits for that boot,
        // and it names its file.
        renewRunMark()
        partialSweep?.guestRestarting()
        audioHardening?.guestRestarting()
        spaceAlertOpen = false
        motion.stop()
        haptics.restart()
        gameControllers.restart()
        thermal.restart()
        location.guestRestarted()
        // The guest of the clipboard's session is gone, and the one that boots next starts a new session.
        clipboard?.guestDidStop()
        clipboard?.guestWillStart()
        // The sensor's link ends with the boot it served, and the next boot gets a new one.
        faceIDLink?.guestDidStop()
        faceIDLink?.guestWillStart()
        speech?.guestDidStop()
        speech?.guestWillStart()
        cancelSpeechDefaultWrite()
        keyboardMouse.guestRestarted()
        // The stylus of the guest that restarts is gone with it.
        stylus?.release()
        updateThermal()
        updateGuestRotation()
        updateSpaceWatch()
        updateIosKeyboard()
        switch model.phase {
        case .running, .booting:
            bootStartedAt = Date()
            model.restart()
        default:
            break
        }
    }

    private func finished(result: Int32) {
        edgesMarkerArmedAfterCompletion = false
        partialSweep?.runEnded()
        partialSweep = nil
        endAudioHardening()
        edges.end()
        normalRun = false
        runActive = false
        inputRunReady = false
        endClipboard()
        endFaceID()
        endAndroidTurn()
        speech?.end()
        speech = nil
        cancelSpeechDefaultWrite()
        stylus?.release()
        shuttingDown = false
        bootCompletionHeld = false
        bootReadyHeld = false
        spaceAlertOpen = false
        motion.stop()
        updateGuestRotation()
        updateSpaceWatch()
        updateThermal()
        updateIosKeyboard()
        thermalMonitor.stop()
        // A run that has ended holds nothing: the hold goes with the grant.
        runHasHighRefresh = false
        displayGrantKnown = false
        lowPowerMonitor.stop()
        stopThermalObservation()
        kernarium_runtime_loader_set_restart_handler(nil)
        kernarium_runtime_loader_set_console_output_handler(nil)
        console = nil
        background.guestEnded()
        pause.guestDidEnd()
        endMedia()
        runStop = nil
        pauseEffects.launchHold = nil
        view = nil
        geometry = nil
        launching = false
        UIApplication.shared.isIdleTimerDisabled = false
        print(ConsoleReport.runtimeReturned(result))
        // A start that reached sys.boot_completed and ended with Android's own
        // power-off is a completed one (`lastCompleted`); the pending update it
        // may have started ended when the start booted.
        if result == 0, reachedBootCompleted {
            do { try storage.completeRun() } catch {
                print("Andarium: the guest's record was not updated: \(error.localizedDescription)")
            }
        }
        let uptime = runStartedAt.map { Int(Date().timeIntervalSince($0)) }
        runStartedAt = nil
        // The run wrote to the data disk, so the device has less free space
        // than before it.
        model?.host.freeStorageBytes = freeSpace()
        let stopped = userStopped
        userStopped = false
        model?.runEnded(
            Self.runEnd(
                result: result, memoryMiB: runMemoryMiB, stoppedByUser: stopped,
                boot: model?.bootTracker.milestone ?? .starting),
            uptimeSeconds: uptime)
    }

    /// How a run that returned `result` ended, as the screens tell it.
    /// `memoryMiB` is the size the run asked for, and `boot` how far the last
    /// boot got. The runtime says the host would not give the guest's memory
    /// with a result of its own: the run never started its kernel, and a
    /// smaller size is what starts. A bare out-of-memory status of the library
    /// (-2) is not that.
    static func runEnd(result: Int32, memoryMiB: Int, stoppedByUser: Bool, boot: BootMilestone) -> RunEnd {
        RunEnd(
            result: result,
            restartedInALoop: result == Int32(KERNARIUM_RUNTIME_RESULT_RESTART_LOOP),
            startFailure: startFailure(result: result),
            stoppedByUser: stoppedByUser,
            memoryRefusedMiB: result == Int32(KERNARIUM_RUNTIME_RESULT_MEMORY_REFUSED) ? memoryMiB : nil,
            cause: startCause(result: result, stoppedByUser: stoppedByUser, boot: boot))
    }

    /// What the report says of a status that names its own cause, beside the number; nil for any other, which the
    /// report names by its number alone. The words are for whoever reads a report: the screen's own words come from
    /// the cause.
    private static func startFailure(result: Int32) -> String? {
        let met: String? =
            switch result {
            case Int32(KERNARIUM_RUNTIME_RESULT_IMAGE_DATA_DISK_NO_SPACE): "no room for the data disk"
            case Int32(KERNARIUM_RUNTIME_RESULT_IMAGE_DATA_DISK_UNUSABLE): "the data disk could not be prepared"
            case Int32(KERNARIUM_RUNTIME_RESULT_ANDROID_CAMERA_GPU_MEMORY): "the cameras leave no graphics memory"
            case Int32(KERNARIUM_RUNTIME_RESULT_ANDROID_ROOT_IMAGE): "the root boot image could not be used"
            case Int32(KERNARIUM_RUNTIME_RESULT_SYSTEM_DAMAGED): "the system is missing or damaged"
            default: nil
            }
        return met.map { "\($0): runtime result \(result)" }
    }

    /// What the start that returned `result` met, where the failure screen says
    /// something of its own for it.
    private static func startCause(result: Int32, stoppedByUser: Bool, boot: BootMilestone) -> StartCause? {
        switch result {
        case Int32(KERNARIUM_RUNTIME_RESULT_IMAGE_DATA_DISK_NO_SPACE): .noSpace
        case Int32(KERNARIUM_RUNTIME_RESULT_IMAGE_DATA_DISK_UNUSABLE): .unpreparedFiles
        case Int32(KERNARIUM_RUNTIME_RESULT_ANDROID_CAMERA_GPU_MEMORY): .cameraMemory
        case Int32(KERNARIUM_RUNTIME_RESULT_ANDROID_ROOT_IMAGE): .rootImage
        case Int32(KERNARIUM_RUNTIME_RESULT_SYSTEM_DAMAGED): .damagedApp
        // The loader refused the kernel, which then never ran: the same status later is the guest's own.
        case 126 where boot == .starting: .damagedApp
        // The library's own statuses (UML_EMULATOR_INVALID_ARGUMENT to UML_EMULATOR_RUNTIME_ERROR of
        // uml/emulator.h, negated): before Android booted they are a start that failed.
        case -2 where boot != .ready && !stoppedByUser: .outOfMemory
        case -3 where boot != .ready && !stoppedByUser: .unsupportedSetup
        case -4 where boot != .ready && !stoppedByUser: .setupFailed
        case -1 where boot != .ready && !stoppedByUser: .unexplained
        default: nil
        }
    }

    // MARK: Keys

    func press(_ key: GuestKey) {
        guard !holdsGuestStill else { return }
        kernarium_runtime_loader_send_key(key.rawValue, 1)
        kernarium_runtime_loader_send_key(key.rawValue, 0)
    }

    /// Holds the key down for `seconds`, as Power is for Android's power menu.
    func hold(_ key: GuestKey, seconds: Double = LiveRuntime.powerMenuHold) {
        guard !holdsGuestStill else { return }
        kernarium_runtime_loader_send_key(key.rawValue, 1)
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            kernarium_runtime_loader_send_key(key.rawValue, 0)
        }
    }

    // MARK: Motion sensors

    /// The interface orientation of the guest's window; nil while the display
    /// is not in a scene, which leaves the mount as it is.
    private var interfaceMotionAxes: MotionSample.Axes? {
        guard let scene = view?.window?.windowScene else { return nil }
        return switch scene.effectiveGeometry.interfaceOrientation {
        case .landscapeLeft: .landscapeLeft
        case .landscapeRight: .landscapeRight
        case .portraitUpsideDown: .portraitUpsideDown
        default: .portrait
        }
    }

    private var rotationPolicy: GuestRotationPolicy {
        model?.hostDrivesGuestRotation == true ? .host : .guest
    }

    /// The scene's geometry changed, which may include its interface
    /// orientation. The hosting controller coalesces its triggers into one call
    /// per turn, and the mount restarts the sensors only when it moves.
    func sceneGeometryDidChange() {
        guard normalRun else { return }
        // The scene may have moved to another screen, which shows a different
        // number of frames a second than the last one did.
        updateSixtyHertzHold()
        updateGuestRotation()
    }

    private func updateGuestRotation() {
        let policy = rotationPolicy
        // Where the guest owns rotation (an iPhone, which is portrait-only) a
        // new period mounts the virtual device to the orientation UIKit holds
        // and keeps that frame; where the host does (an iPad session, in a
        // window or full screen) the guest is drawn upright in the scene and
        // the mount follows the scene's orientation. Never remap per sensor
        // sample.
        if motionMount.update(policy: policy, interface: interfaceMotionAxes) { motion.restart() }
        updateCameraRotation(policy: policy)
        rotation.update(
            policy: policy,
            ready: normalRun && reachedBootCompleted && !androidIsGoingDown && active && !holdsGuestStill)
        updateMotionSensors()
        updateHaptics()
        updateGameControllers()
        updateLocation()
        updateKeyboardMouse()
        updateIosKeyboard()
    }

    /// Tells the camera the turn of the device body: where the host owns the
    /// rotation (an iPad window) the window's orientation says it, else it is
    /// zero (`CameraRotation`). The guest hears the turn at its start, for each
    /// camera's SENSOR_ORIENTATION, and a later change turns the picture. The
    /// runtime keeps the figure across runs, so a run that starts without a
    /// scene to read says zero rather than leave an earlier run's turn; only a
    /// change is sent.
    private func updateCameraRotation(policy: GuestRotationPolicy, starting: Bool = false) {
        guard runActive else { return }
        let degrees: UInt32
        if let axes = interfaceMotionAxes {
            degrees = CameraRotation.degrees(policy: policy, interface: axes)
        } else if starting {
            degrees = 0
        } else {
            return
        }
        guard degrees != cameraRotationSent else { return }
        if kernarium_runtime_loader_set_camera_rotation(degrees) == 0 { cameraRotationSent = degrees }
    }

    func setNetworkNotice(_ denial: NetworkDenial?) {
        // The runtime has the value only once a run has loaded it; the run
        // says it again then (`launch`).
        _ = kernarium_runtime_loader_set_network_notice(Self.networkNoticeCause(denial))
    }

    /// The runtime's word for the denial in force (KernariumRuntime.h).
    static func networkNoticeCause(_ denial: NetworkDenial?) -> Int32 {
        switch denial {
        case nil: Int32(KERNARIUM_RUNTIME_NETWORK_NOTICE_NONE)
        case .cellular?: Int32(KERNARIUM_RUNTIME_NETWORK_NOTICE_CELLULAR_DENIED)
        case .wifi?: Int32(KERNARIUM_RUNTIME_NETWORK_NOTICE_WIFI_DENIED)
        }
    }

    /// The sensors are the guest's wherever the device has them, while the
    /// guest is in front; a sensor is read only while an application in the
    /// guest uses it (`MotionSession`).
    private func updateMotionSensors() {
        let foreground =
            normalRun && reachedBootCompleted && active && !holdsGuestStill
            && rotation.applied == rotationPolicy
        // Where the interface does not turn and the guest owns rotation, Android
        // follows the device's orientation as iOS reports it, which already
        // includes the person's Portrait Orientation Lock. That is the display's
        // own behaviour, not a reading an application takes, so the sensors do
        // not decide it.
        let follows = model?.followsDeviceOrientation == true && rotationPolicy == .guest
        motion.update(
            foreground: foreground,
            axes: motionMount.axes,
            followsOrientation: follows
        )
        deviceOrientation.observe(follows && foreground)
    }

    /// The device's orientation changed, or nil once it is no longer observed.
    /// The guest is given it if its image takes orientations.
    func deviceOrientationChanged(_ orientation: GuestOrientation?) {
        motion.setOrientation(orientation)
    }

    // MARK: Keyboard and mouse

    /// The guest's keyboard and mouse follow the run and the foreground: they
    /// exist from the first word the guest's console says to its end, and the
    /// display's keys and pointer reach them while the application is in front
    /// and the guest is not held still.
    private func updateKeyboardMouse() {
        keyboardMouse.update(
            running: runActive && inputRunReady, foreground: active && !holdsGuestStill,
            overlaid: !(model?.guestHasKeys ?? true))
        // The Pencil reaches the guest on the same terms, and only once the guest
        // is awake: a resume that has not run yet leaves its input ring disabled,
        // which discards a stroke drawn meanwhile. Going without them lets go of
        // what it held.
        stylus?.isActive =
            GuestStylusAdmission(
                runIsLive: runActive && inputRunReady, applicationIsActive: active, guestIsAwake: pause.guestIsAwake,
                heldElsewhere: holdsGuestStill || !(model?.guestHasKeys ?? true)
            ).isOpen
    }

    /// A sheet, an alert, Settings or the share sheet over the guest takes the
    /// keys, and with them the pointer lock the guest's capture asked for.
    /// A cover that leaves the keys to the guest (the busy overlay, the low-space screen, the screen reader's
    /// card) still hides the picture.
    private func observeOverlay() {
        guard let model else { return }
        withObservationTracking {
            _ = model.overlayBlocksGuest
            _ = model.guestHasKeys
            _ = model.guestPictureUncovered
        } onChange: {
            Task { @MainActor in
                guard let model = self.model else { return }
                if model.overlayBlocksGuest {
                    self.iosKeyboard.dismissForOverlay()
                }
                self.updateKeyboardMouse()
                self.updateIosKeyboard()
                // What a person was asked cannot be seen under the cover: the request is over.
                if self.model?.guestPictureUncovered == false { self.faceIDLink?.presentationLost() }
                self.observeOverlay()
            }
        }
    }

    private func updateIosKeyboard() {
        let enabled = model?.iosKeyboard ?? false
        let blocked = model?.overlayBlocksGuest ?? false
        iosKeyboard.update(
            enabled: enabled,
            running: normalRun,
            booted: reachedBootCompleted && !androidIsGoingDown,
            foreground: active && !holdsGuestStill,
            overlayBlocking: blocked
        )
    }

    func setIosKeyboard(_ on: Bool) {
        updateIosKeyboard()
    }

    func setPointerAsTouch(_ on: Bool) {
        keyboardMouse.setPointerAsTouch(on)
    }

    /// A UI test's launch (`InputProbeLaunch`) has no guest: the session is
    /// treated as one whose run has started, so the guest's keyboard and mouse
    /// can be exercised. Nothing else of a run (rotation, sensors, haptics)
    /// starts, because nothing answers it.
    func beginInputProbe() {
        runActive = true
        inputRunReady = true
        updateKeyboardMouse()
    }

    /// A probe launch that states iOS's thermal state (`ThermalOverride`)
    /// runs the thermal session as a normal run does, against the probe's own
    /// stand-in for the guest's HAL (`ThermalProbeHal`): the policy, the
    /// notice, Settings' choice and what Android would be told all work.
    func beginThermalProbe() {
        runActive = true
        thermalProbe = true
        updateThermal()
        thermalMonitor.start()
    }

    func pointerLockDidChange(_ locked: Bool) {
        keyboardMouse.pointerLockChanged(locked)
    }

    // MARK: Haptics

    /// The guest's vibrator plays while a normal run is in front and holds
    /// the guest running; the connection is made from the run's start, because
    /// the guest's HAL starts early. Android's own settings decide what it
    /// asks for, and the Haptics switch (or a launch that silences them,
    /// `HapticsLaunch`) whether the device plays it: the guest keeps its
    /// vibrator either way, and while they are off the session holds no
    /// connection and the player no engine for the device. A game controller's
    /// rumble is not governed by either.
    private func updateHaptics() {
        haptics.update(
            available: hapticsAvailable, enabled: model?.hapticsPlays ?? true, running: normalRun,
            booted: reachedBootCompleted, foreground: active && !holdsGuestStill)
    }

    func setHaptics(_ on: Bool) {
        updateHaptics()
    }

    // MARK: Game controllers

    private func makeGameControllers() -> GameControllers {
        let controllers = GameControllers(player: hapticPlayer, engines: controllerEngines)
        controllers.onControllerKindsChanged { [weak self] kinds in
            MainActor.assumeIsolated { self?.guideButtonControllersChanged(kinds) }
        }
        return controllers
    }

    /// The Guide button notice, made when a controller first shows, which is after this launch's virtual machine
    /// is chosen: each is told on its own.
    private func guideButtonControllersChanged(_ kinds: [GamepadControllerKind]) {
        guard let model else { return }
        if model.guideButtonNotice == nil, !kinds.isEmpty {
            model.guideButtonNotice = .system(scope: model.machines?.inUse?.id.rawValue)
        }
        model.guideButtonNotice?.controllersChanged(kinds)
    }

    /// The game controllers are the guest's while a normal run is in front and
    /// holds the guest running, and are looked for from the run's start to its
    /// end. The guest's relay starts early, so the connection is made at once.
    private func updateGameControllers() {
        gameControllers.update(
            running: normalRun, booted: reachedBootCompleted, foreground: active && !holdsGuestStill)
        // The person may have been to Settings.
        if active { model?.guideButtonNotice?.refresh() }
    }

    // MARK: Location

    /// Sets the location session to what is wanted now: the switch as the
    /// screens show it, what iOS allows, whether Andarium is in front and not
    /// holding the guest still, and whether a normal run goes on. The guest's
    /// own receiver decides the rest, and the session ends it all the moment
    /// a run does.
    private func updateLocation() {
        guard let model else { return }
        location.update(
            enabled: model.locationShownOn, authorization: model.locationAuthorization,
            foreground: active && !holdsGuestStill, running: normalRun)
    }

    // MARK: Speech

    private func beginSpeech() {
        guard speechOffered else { return }
        let bridge = makeSpeech()
        speech = bridge
        bridge.attach(hint: SpeechUseHint(files: InstanceFiles(directory: storage.locations.directory)))
        bridge.setAskable(pause.guestCanBeAsked)
        bridge.guestWillStart()
    }

    func observeSpeechCheck(appVersion: String) {
        guard speechOffered, speechCheck == nil else { return }
        let check = SpeechCheckRunner(
            version: SpeechSilentCheck.Version(
                app: appVersion, os: ProcessInfo.processInfo.operatingSystemVersionString))
        speechCheck = check
        check.observeThermalChanges { [weak self] in self?.updateSpeechCheck() }
        observeSpeechHome()
    }

    private func observeSpeechHome() {
        guard speechCheck != nil else { return }
        withObservationTracking {
            updateSpeechCheck()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeSpeechHome() }
        }
    }

    private func updateSpeechCheck() {
        guard let speechCheck else { return }
        speechCheck.update(
            home: model?.phase == .home, runActive: runActive,
            foreground: active, thermal: ThermalSource.current())
    }

    private var speechCheckPassed: Bool {
        #if DEBUG
        if let speechCheckPassedOverride { return speechCheckPassedOverride }
        #endif
        return speechCheck?.passed == true
    }

    /// Sends the default speech engine where it is owed and Android can be asked: at a boot's end, and again at a
    /// return to the front, when the guest can be asked again and when the screen about space goes, all within
    /// `SpeechDefaultWrite.attemptWindow` of the boot's end.
    private func writeSpeechDefaultIfEligible() {
        guard speechOffered, speechCheckPassed,
            normalRun, runActive, reachedBootCompleted, pause.guestCanBeAsked,
            speechDefaultWriteTask == nil
        else { return }
        let boot = runMark
        speechDefaultWriteTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.runMark == boot else { return }
            defer { if self.runMark == boot { self.speechDefaultWriteTask = nil } }
            await self.applySpeechDefault(passed: true)
        }
    }

    func applySpeechDefault(passed: Bool) async {
        guard speechOffered, passed, normalRun, runActive, reachedBootCompleted else { return }
        let writer = speechDefaultWriter ?? SpeechDefaultWriter()
        speechDefaultWriter = writer
        let boot = runMark
        await writer.apply(
            in: InstanceFiles(directory: storage.locations.directory), offered: speechOffered, passed: passed,
            canAskGuest: {
                self.runMark == boot && self.runActive && self.pause.guestCanBeAsked
                    && !self.androidIsGoingDown && !self.holdsGuestStill
                    && self.clock.now - self.bootCompletedAt <= SpeechDefaultWrite.attemptWindow
            }, shell: { try await self.runtimeShell($0, limit: $1, beforeSend: $2) })
    }

    private func cancelSpeechDefaultWrite() {
        speechDefaultWriteTask?.cancel()
        speechDefaultWriteTask = nil
    }

    // MARK: Clipboard

    /// The run begins: its bridge exists when the run has the capability, whatever the run's mode, and not otherwise.
    /// The session offers the Paste control for a copy made on this device. The keyboard's keys go to Android as they
    /// are: the bridge's key gate (`GuestKeyGate`) is not installed.
    private func beginClipboard(requested: Bool, receivesAndroidCopies: Bool, automatic: Bool) {
        endClipboard()
        guard requested else { return }
        let sync = makeClipboard(receivesAndroidCopies, automatic) { [keyboardMouse] usage, pressed in
            // What Android is to see: not through the gate again.
            keyboardMouse.hardwareKey(usage: usage, pressed: pressed)
        }
        clipboard = sync
        model?.clipboardPaste = sync
        // A paste that fails, and a tap of the control that went through, are said over the session; a copy on this
        // device is offered on a card (not while Settings covers it), which the end of its time or the bridge ends.
        sync.pasteFailed = { [weak model] in model?.clipboardPasteFailed() }
        sync.pasteConfirmed = { [weak model] in model?.clipboardPasteSent() }
        if let model { sync.offer(on: model) }
        // H0a, before Android boots.
        sync.guestWillStart()
        sync.setGuestPaused(!pause.guestCanBeAsked)
        // The run starts with the application in front and the display holding the keys, which no edge will say again.
        if active { sync.didBecomeActive() }
    }

    /// The run is over: the guest has stopped, and the connection and the Paste control are gone.
    private func endClipboard() {
        guard let sync = clipboard else { return }
        // The end of a run says nothing of a paste it took away.
        sync.pasteFailed = nil
        sync.pasteConfirmed = nil
        sync.stopOffering()
        model?.endClipboardNotice()
        // H5.
        sync.guestDidStop()
        model?.clipboardPaste = nil
        sync.stop()
        clipboard = nil
    }

    // MARK: Face ID

    /// The run begins: its half of the sensor exists when the run asks for the sensor, and the answer is whether it
    /// does (`biometric` in the product name). The run's consent is what the guest says now, whatever mode the run
    /// starts in: the runtime leaves the sensor out of every Recovery boot (`kernarium::hostfeatures::forBoot`), and
    /// the link opens only for a normal boot that was recorded (`reached`), so the normal boot a person reboots into
    /// from Recovery has the sensor the run asked for.
    func beginFaceID(for guest: Guest) -> Bool {
        endFaceID()
        guard let model, model.faceIDRequested(for: guest), let generations = faceIDGenerations() else {
            return false
        }
        let sync = makeFaceIDLink(
            model, faceIDMachine, generations, { [weak self] in self?.faceIDSeat.read() },
            { [weak self] in self?.faceIDSeat.window })
        faceIDLink = sync
        model.faceIDChecker = sync
        model.faceIDRunBegan()
        attachFaceIDInputs(to: model)
        // Before Android boots.
        sync.guestWillStart()
        sync.setGuestPaused(!pause.guestCanBeAsked)
        // The run starts with the application in front, which no edge will say again.
        if active { sync.didBecomeActive() }
        return true
    }

    /// The run is over: the link, its timer and what a person had before them are gone.
    func endFaceID() {
        guard let sync = faceIDLink else { return }
        sync.stop()
        detachFaceIDInputs()
        model?.faceIDChecker = SystemFaceIDCheck()
        faceIDLink = nil
    }

    /// What answers the control besides a tap: Command-Return on a hardware keyboard (through the display's key gate),
    /// the Home button of a game controller, and what the control shows of them. Each is the control's only while a
    /// request can take a tap.
    private func attachFaceIDInputs(to model: AppModel) {
        let gate = FaceIDKeyGate(
            deliver: { [keyboardMouse] usage, pressed in keyboardMouse.hardwareKey(usage: usage, pressed: pressed) },
            claims: { [weak model] in model?.faceIDTapShown },
            use: { [weak model] shown in model?.useFaceID(expected: shown) })
        faceIDKeyGate = gate
        keyboardMouse.input.gate = gate
        model.faceID.keyboard = keyboardMouse.keyboardConnected
        keyboardMouse.keyboardPresenceChanged = { [weak model] present in model?.faceID.keyboard = present }
        model.faceID.controller = gameControllers.hasControllers
        gameControllers.onControllersChanged { [weak model] present in
            MainActor.assumeIsolated { model?.faceID.controller = present }
        }
        model.faceIDRequestDidChange = { [weak self] in self?.faceIDRequestChanged() }
    }

    private func detachFaceIDInputs() {
        model?.faceIDRequestDidChange = nil
        keyboardMouse.keyboardPresenceChanged = nil
        gameControllers.onControllersChanged(nil)
        gameControllers.claimHome(false)
        if let gate = faceIDKeyGate {
            // Nothing the gate held back stays held back, and the keys it lifted are not Android's.
            gate.gateKeysReleased()
            if keyboardMouse.input.gate === gate { keyboardMouse.input.gate = nil }
            faceIDKeyGate = nil
        }
        guard let model else { return }
        model.faceID.keyboard = false
        model.faceID.controller = false
    }

    /// A request appeared, changed its stage or went: the Home button of a controller is the control's while it can
    /// take a tap.
    private func faceIDRequestChanged() {
        guard let model, faceIDLink != nil else { return }
        // The press names the showing that was up when the claim was made, which is the one a person saw when
        // they pressed: the press runs later on the main queue, after whatever Android sent in between.
        let shown = model.faceIDTapShown
        gameControllers.claimHome(shown != nil) { [weak model] in
            MainActor.assumeIsolated {
                guard let shown else { return }
                model?.useFaceID(expected: shown)
            }
        }
    }

    /// This virtual machine's tags end with its Android: the generation they were made under is retired. Where it
    /// cannot be (the store cannot be opened, the file cannot be removed) the erase does not go on.
    private func retireFaceIDGeneration() throws {
        guard let generations = faceIDGenerations(), generations.retire(faceIDMachine) else {
            throw POSIXError(.EIO)
        }
    }

    // MARK: Android's turn

    /// The run begins: its watch on how Android has turned its screen exists, and asks for nothing until Android is
    /// up (`updateAndroidTurnWatch`).
    private func beginAndroidTurn() {
        endAndroidTurn()
        guard let model else { return }
        var surroundings = AndroidTurnRunner.Surroundings(
            stream: { [identity = adbIdentity, clock] opened, line in
                // A short wait to connect: a guest that cannot be reached is tried again after a pause of the watch's
                // own, and nothing waits on it.
                let limit = Duration.seconds(4)
                try await AdbOperationRunner.run(identity: identity, clock: clock, connectLimit: limit) { session in
                    try session.run { connection in
                        try AndroidTurnStream.run(on: connection, opened: opened, line: line)
                    }
                }
            },
            read: { [weak self] in
                guard let self,
                    let result = try? await self.runtimeShell(AndroidDisplayRotation.command, limit: .seconds(3)),
                    result.exitCode == 0
                else { return nil }
                return AndroidDisplayRotation.quarterTurns(in: result.text)
            })
        #if DEBUG
        if let androidTurnSurroundings { surroundings = androidTurnSurroundings }
        #endif
        androidTurnRunner = AndroidTurnRunner(surroundings: surroundings) { [weak model] turn in
            model?.androidTurned(to: turn)
        }
        model.androidTurnEnded()
        updateAndroidTurnWatch()
    }

    /// The run is over: the stream is closed and the views are upright.
    private func endAndroidTurn() {
        guard let runner = androidTurnRunner else { return }
        runner.end()
        androidTurnRunner = nil
        model?.androidTurnEnded()
    }

    /// What the run wants of the watch (`AndroidTurnWatch.wanted`), asked at every change of what it reads.
    func updateAndroidTurnWatch() {
        guard let runner = androidTurnRunner else { return }
        runner.wish(
            AndroidTurnWatch.wanted(
                normalRun: normalRun, androidIsUp: reachedBootCompleted, androidIsGoingDown: androidIsGoingDown,
                hostTurnsGuest: rotationPolicy != .guest, inBackground: inBackground,
                guestCanBeAsked: pause.guestCanBeAsked))
    }

    // MARK: Microphone

    // MARK: Statistics

    private struct PairedGraphicsMemory {
        let reading: GraphicsMemoryReading
        let minimumIdle: Duration
        let minimumBytes: UInt64
        let taken: ContinuousClock.Instant
    }

    private let readings = GuestReadings(queueLabel: "com.imxieyi.andarium.stats")
    private var pairedGraphicsMemory: PairedGraphicsMemory?

    func readStatistics() async -> StatsSample? {
        await readings.readStatistics()
    }

    func readGraphicsRefusals() async -> UInt64? {
        // Share one GPU-memory read with the reclaim check that follows in the
        // same 2 s poll: avoids both read_statistics's task_threads walk and
        // locking the GPU ledger twice back-to-back.
        let minimumIdle = GraphicsReclaim.minimumIdle
        let minimumBytes = GraphicsReclaim.minimumHolderBytes
        if let reading = await readings.readGraphicsMemory(
            minimumIdle: minimumIdle, minimumBytes: minimumBytes)
        {
            pairedGraphicsMemory = PairedGraphicsMemory(
                reading: reading,
                minimumIdle: minimumIdle,
                minimumBytes: minimumBytes,
                taken: .now)
            return reading.refusals
        }
        pairedGraphicsMemory = nil
        return await readings.readGraphicsRefusals()
    }

    func readGuestMemory() async -> GuestMemorySample? {
        await readings.readGuestMemory()
    }

    func readGraphicsMemory(minimumIdle: Duration, minimumBytes: UInt64) async -> GraphicsMemoryReading? {
        if let cached = pairedGraphicsMemory {
            pairedGraphicsMemory = nil
            if cached.minimumIdle == minimumIdle,
                cached.minimumBytes == minimumBytes,
                cached.taken.duration(to: .now) < .milliseconds(500)
            {
                return cached.reading
            }
        }
        return await readings.readGraphicsMemory(minimumIdle: minimumIdle, minimumBytes: minimumBytes)
    }

    func reclaimGraphicsMemory(_ reading: GraphicsMemoryReading, using policy: GraphicsReclaim) async
        -> GraphicsReclaimResult
    {
        await policy.reclaim(from: reading, shell: AdbGuestShell(operations: operations))
    }

    #if !NO_BACKGROUND_MODES
    /// The freezer of the processes that wait on the held GPU, for the run
    /// that holds it: its shell is the guest's, its readings come off the main
    /// thread from the runtime, and it asks the guest only while the guest can
    /// be asked.
    func makeHeldGPUFreezing() -> HeldGPUFreezeSession {
        let queue = readings.queue
        // Read off the main actor with no hop to it: the main actor may be
        // busy with an edge's own work when the freezer asks.
        let askability = pause.askability
        return HeldGPUFreezeSession(
            shell: AdbGuestShell(operations: operations),
            readWaiters: {
                await withCheckedContinuation { continuation in
                    queue.async { continuation.resume(returning: Self.gpuWaitersReading()) }
                }
            },
            guestCanBeAsked: { askability.canBeAsked },
            log: { print($0) })
    }

    /// The processes with a request waiting behind the held GPU: the guest's
    /// own names, cut to the room the runtime gave them.
    nonisolated static func gpuWaitersReading() -> GPUWaiterReading? {
        var reading = kernarium_runtime_gpu_waiters()
        reading.struct_size = UInt32(MemoryLayout<kernarium_runtime_gpu_waiters>.size)
        guard kernarium_runtime_loader_read_gpu_waiters(&reading) == 0 else { return nil }
        let count = Int(min(reading.count, UInt32(KERNARIUM_RUNTIME_GPU_WAITERS)))
        let waiters = withUnsafeBytes(of: &reading.waiters) { raw -> [GPUWaiter] in
            let table = raw.bindMemory(to: kernarium_runtime_gpu_waiter.self)
            return (0..<count).compactMap { index in
                var entry = table[index]
                guard entry.pid != 0 else { return nil }
                let command = withUnsafeBytes(of: &entry.command) { bytes in
                    String(
                        decoding: bytes.prefix(Int(KERNARIUM_RUNTIME_GPU_WAITER_COMMAND_BYTES) - 1).prefix { $0 != 0 },
                        as: UTF8.self)
                }
                return GPUWaiter(pid: entry.pid, command: command)
            }
        }
        return GPUWaiterReading(held: reading.held != 0, waiters: waiters)
    }
    #endif

    // MARK: Thermal state

    // Two readers of the thermal state. The guest's thermal HAL is told how
    // hot the device is in every build (`ThermalSession`). The state and the
    // uptime also go to the console for the iPad harness
    // (`Shared/ConsoleReport.swift`).

    /// Reads what the runtime granted the run's display, once: the 120 Hz
    /// display (the screen of the display's own view, the host and the size
    /// were checked at the start, once, for everything that depends on it) or
    /// the 60 Hz one. The run has that, whatever the start asked, and so does
    /// the hold.
    private func learnDisplayGrant() {
        guard runActive, !displayGrantKnown, let rate = Self.displayRefreshReading() else { return }
        displayGrantKnown = true
        runHasHighRefresh = rate >= 120
        model?.runStarted(withHighRefresh: runHasHighRefresh)
        updateSixtyHertzHold()
    }

    /// Android is held to 60 Hz while the run has the 120 Hz display and what
    /// the screen shows is 60 at the most: iOS in Low Power Mode, or a screen
    /// the window moved to that shows less than 100 frames a second.
    private func updateSixtyHertzHold() {
        thermal.setSixtyHertzHold(
            HighRefresh.holdsAtSixty(
                displayIs120: runHasHighRefresh, lowPowerMode: lowPowerModeOn,
                screenMaximumFramesPerSecond: model?.screenMaximumFramesPerSecond ?? 60))
    }

    /// The rate the runtime granted the run's display, nil while there is no
    /// display (before the guest's kernel starts).
    private nonisolated static func displayRefreshReading() -> UInt32? {
        var reading = kernarium_runtime_statistics()
        reading.struct_size = UInt32(MemoryLayout<kernarium_runtime_statistics>.size)
        guard kernarium_runtime_loader_read_statistics(&reading) == 0, reading.display_refresh_hz != 0 else {
            return nil
        }
        return reading.display_refresh_hz
    }

    /// The guest's thermal HAL is told while a normal run goes on; Recovery
    /// has none.
    private func updateThermal() {
        thermal.setLimit(model?.heatLimitOn ?? true)
        if thermalProbe {
            thermal.update(running: true, booted: true)
            return
        }
        thermal.update(running: normalRun, booted: reachedBootCompleted)
    }

    /// Settings' "When hot" changed: Android is told nothing hot at once, or
    /// the policy's severity at once.
    func setHeatLimit(_ on: Bool) {
        updateThermal()
    }

    var androidMediaPlays: Bool { pause.mediaState.sessionPlaysMedia }

    func setAudioOutputMix(_ mix: AudioOutputMix) {
        let result = kernarium_runtime_loader_set_audio_output_mix(Int32(mix.rawValue))
        if result != 0 { print("Andarium: guest sound could not be told its mix \(mix) (\(result))") }
    }

    /// Android starts to lower its frame rate: the first time in the run that
    /// the device is hot enough and the HAL has heard of it.
    private func thermalCapStarted() {
        guard runActive, normalRun || thermalProbe else { return }
        model?.thermalCapStarted()
    }

    private func reportThermalState(_ phase: ConsoleReport.ThermalPhase) {
        // `uptime=` counts awake seconds from the process's first reading of
        // the clock, not from boot: a reader may only subtract two of them.
        print(
            ConsoleReport.thermal(
                phase: phase, state: ProcessInfo.processInfo.thermalState,
                uptime: MonotonicClock.suspendingSeconds(), heatLimitOn: model?.heatLimitOn ?? true
            ))
    }

    private func startThermalObservation() {
        reportThermalState(.start)
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportThermalState(.change) }
        }
    }

    private func stopThermalObservation() {
        reportThermalState(.finish)
        if let thermalObserver {
            NotificationCenter.default.removeObserver(thermalObserver)
            self.thermalObserver = nil
        }
    }

    // MARK: Free space

    /// A guest paused for space, or going down after it, is asked nothing: a
    /// request to it would wait, or fail as it goes. Nor is one the screen
    /// says the space is short for: the person decides what happens to it.
    private var holdsGuestStill: Bool { pause.isPausedForSpace || shuttingDown || spaceAlertOpen }

    /// The space is watched while the guest runs a normal start: in front, and
    /// behind the screen for its media, for the Picture in Picture window,
    /// where it writes all the same. A boot is watched too: the first one
    /// writes the most, and a disk that fills before Android is up would hold
    /// the guest's writes with no word of why. A guest the application paused
    /// for the background or for space needs no watching.
    nonisolated static func watchesSpace(
        runActive: Bool, normalRun: Bool, holdsStill: Bool, phase: PauseController.Phase
    ) -> Bool {
        guard runActive, normalRun, !holdsStill else { return false }
        switch phase {
        case .foreground, .media, .pictureInPicture: return true
        case .paused: return false
        }
    }

    private var wantsSpaceWatch: Bool {
        Self.watchesSpace(
            runActive: runActive, normalRun: normalRun, holdsStill: holdsGuestStill, phase: pause.phase)
    }

    func updateSpaceWatch() {
        guard wantsSpaceWatch else {
            spaceWatchTask?.cancel()
            spaceWatchTask = nil
            return
        }
        guard spaceWatchTask == nil else { return }
        spaceWatchGeneration += 1
        let generation = spaceWatchGeneration
        spaceWatchTask = Task { [weak self] in
            await self?.watchSpace()
            if let self, self.spaceWatchGeneration == generation { self.spaceWatchTask = nil }
        }
    }

    /// Reads the space now and then, as often as the guest could write what
    /// is left before the pause (`RunSpace.nextCheck`), and stops once it
    /// has paused the guest.
    private func watchSpace() async {
        while !Task.isCancelled {
            guard wantsSpaceWatch else { return }
            let free = freeSpace()
            model?.host.freeStorageBytes = free
            if RunSpace.verdict(freeBytes: free) == .pause {
                pauseForSpace(freeBytes: free)
                return
            }
            try? await Task.sleep(for: RunSpace.nextCheck(freeBytes: free))
        }
    }

    private func pauseForSpace(freeBytes: UInt64) {
        guard pause.beginSpacePause() else { return }
        background.spacePauseChanged()
        print(
            "Andarium: the guest is pausing: \(Formats.size(bytes: freeBytes, in: nil)) of the device's space is free")
        spaceAlertOpen = true
        motion.stop()
        updateGuestRotation()
        model?.guestPausingForSpace(freeBytes: freeBytes)
        Task { [weak self] in await self?.settleSpacePause() }
    }

    /// Suspends the guest and says what came of it: the screen offers Resume
    /// over a guest that holds still, and Shut down over one that did not.
    private func settleSpacePause() async {
        guard let outcome = await pause.settleSpacePause() else { return }
        switch outcome {
        case .held:
            print("Andarium: the guest is paused")
            model?.guestPausedForSpace()
        case .running:
            print("Andarium: the guest could not be paused")
            model?.guestNotPausedForSpace()
        }
    }

    /// The person asks to check the space and pause again, over a guest that
    /// did not pause. Returns whether there is enough space for it to run on,
    /// which takes the screen away; otherwise the guest is paused again.
    func checkSpaceAfterPauseFailed() async -> Bool {
        let free = freeSpace()
        model?.host.freeStorageBytes = free
        guard !RunSpace.allowsResume(freeBytes: free) else {
            // What the pause let go of comes back as after an ordinary resume:
            // the window the mode needs is armed again.
            background.spacePauseChanged()
            spaceAlertOpen = false
            updateGuestRotation()
            updateSpaceWatch()
            return true
        }
        guard pause.beginSpacePause() else { return false }
        background.spacePauseChanged()
        await settleSpacePause()
        return false
    }

    func resumeAfterSpacePause() async -> Bool {
        let free = freeSpace()
        model?.host.freeStorageBytes = free
        guard RunSpace.allowsResume(freeBytes: free) else { return false }
        await wakeGuest()
        guard !pause.isPausedForSpace else { return false }
        print("Andarium: the guest resumes: \(Formats.size(bytes: free, in: nil)) of the device's space is free")
        background.spacePauseChanged()
        spaceAlertOpen = false
        updateGuestRotation()
        updateSpaceWatch()
        return true
    }

    func shutDownAfterSpacePause() async throws {
        // A run that has ended has nothing to shut down, and `stopGuest` would end the start it takes this for.
        guard runActive else { return }
        shuttingDown = true
        // Whether Android was up when the person asked decides the way down: a boot that completes while the
        // guest wakes is stopped as the boot it was asked to stop, which needs no shell.
        let androidWasUp = reachedBootCompleted
        await wakeGuest()
        // The woken guest may have ended on its own meanwhile (`finished` reports that and says why).
        guard runActive else { return }
        guard !pause.isPausedForSpace else {
            shuttingDown = false
            takeUpHeldBoot()
            throw AdbFailure(message: String(localized: "Android is still paused."))
        }
        do {
            if androidWasUp {
                let result = try await operations.shell("reboot -p", limit: .seconds(30))
                if let code = result.exitCode, code != 0 {
                    throw AdbFailure(message: String(localized: "Android refused to power off (\(code))."))
                }
            } else {
                // Android is not up, so there is no shell to ask: the boot is stopped as the person's
                // Stop stops it, and the run's end says whose choice it was.
                stopGuest()
            }
            // Android powers off after the command returns, which ends the
            // run; the screen goes with it. Until it has, it is going down.
            try await waitForRunToEnd(.seconds(120))
        } catch {
            // The shell's stream can end because the guest is already going
            // down: the run ending says so.
            if runActive { try? await waitForRunToEnd(.seconds(5)) }
            guard runActive else { return }
            shuttingDown = false
            takeUpHeldBoot()
            spaceAlertOpen = false
            updateGuestRotation()
            updateSpaceWatch()
            throw error
        }
    }

    private func waitForRunToEnd(_ limit: Duration) async throws {
        let deadline = ContinuousClock.now + limit
        while runActive {
            guard ContinuousClock.now < deadline else {
                throw AdbFailure(message: String(localized: "Android did not power off."))
            }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Wakes the guest the pause holds and returns once it is back.
    private func wakeGuest() async {
        #if DEBUG
        if let wakeGuestOverride { return await wakeGuestOverride() }
        #endif
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            if !pause.resumeFromSpacePause(finished: { continuation.resume() }) { continuation.resume() }
        }
    }

    // MARK: Lifecycle

    private func observeLifecycle() {
        let edges: [(Notification.Name, @MainActor (LiveRuntime) -> Void)] = [
            (
                UIApplication.willResignActiveNotification,
                {
                    // First: the rotation and keyboard updates below let go of the keys through the gate, which runs the
                    // clipboard's due work, and nothing may be written to the pasteboard once the application is inactive.
                    $0.clipboard?.willResignActive()
                    $0.faceIDLink?.willResignActive()
                    print(ConsoleReport.application(active: false))
                    $0.active = false
                    $0.speechCheck?.cancel()
                    $0.model?.applicationActive = false
                    $0.stylus?.release()
                    $0.motion.stop()
                    $0.updateGuestRotation()
                    $0.pause.willResignActive()
                    // A finger on one of Andarium's views does not end with a touch event now.
                    $0.model?.ownTouchesLost()
                }
            ),
            (
                UIApplication.didEnterBackgroundNotification,
                {
                    // Whatever keeps the guest running meanwhile (a call, audio, a window), a request a person was
                    // asked is over, and so is an iOS question that was for it.
                    $0.clipboard?.didEnterBackground()
                    $0.faceIDLink?.presentationLost()
                    #if !NO_BACKGROUND_MODES
                    // The output's state as it is now, which the edge decides by.
                    $0.media.audio?.sync()
                    #endif
                    $0.stylus?.release()
                    $0.model?.localDiscoveryEnteredBackground()
                    $0.pause.didEnterBackground()
                    $0.inBackground = true
                    $0.updateAndroidTurnWatch()
                    $0.holdStartClock()
                    $0.updateSpaceWatch()
                }
            ),
            (
                UIApplication.willEnterForegroundNotification,
                {
                    $0.pause.willEnterForeground()
                    $0.inBackground = false
                    $0.updateAndroidTurnWatch()
                    $0.releaseStartClock()
                    $0.updateSpaceWatch()
                }
            ),
            (UIApplication.willTerminateNotification, { $0.pause.willTerminate() }),
            // A guest kept running behind its screen is what iOS ends first
            // when memory runs short: what it wrote is on disk before.
            (
                UIApplication.didReceiveMemoryWarningNotification,
                {
                    $0.speechCheck?.cancel()
                    $0.speech?.memoryWarning()
                    #if !NO_BACKGROUND_MODES
                    $0.memoryWarning()
                    #endif
                }
            ),
            (UIApplication.didBecomeActiveNotification, { $0.didBecomeActive() }),
            // The wall clock was set: what the location session judged by it
            // is in doubt (`LocationSession.clockChanged`).
            (.NSSystemClockDidChange, { $0.location.clockChanged() }),
        ]
        observers = edges.map { name, edge in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    if let self { edge(self) }
                }
            }
        }
        // The scene's own edges and the window's key state, for the scene and the window the guest's picture is
        // in: the scene may go inactive or active before or after the application, and a window that is no
        // longer the key one is no place for a person to act (`FaceIDWindow.acts`).
        let seat: [(Notification.Name, @MainActor (LiveRuntime) -> Void)] = [
            (UIScene.willDeactivateNotification, { $0.faceIDLink?.willResignActive() }),
            (UIScene.didActivateNotification, { $0.faceIDLink?.didBecomeActive() }),
            (UIWindow.didResignKeyNotification, { $0.faceIDLink?.presentationMayHaveChanged() }),
            (UIWindow.didBecomeKeyNotification, { $0.faceIDLink?.presentationMayHaveChanged() }),
        ]
        observers += seat.map { name, edge in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let scene = (note.object as? UIScene) ?? (note.object as? UIWindow)?.windowScene
                    if self.faceIDSeat.isTheScene(scene) { edge(self) }
                }
            }
        }
    }

    /// The person may have changed the permissions or the storage while
    /// Andarium was away.
    private func didBecomeActive() {
        print(ConsoleReport.application(active: true))
        active = true
        // What iOS allows now is read before anything starts from the old
        // grant: updating the guest's rotation also sets the location session.
        model?.location?.refresh()
        updateGuestRotation()
        if normalRun {
            thermalMonitor.refresh()
            lowPowerMonitor.refresh()
        }
        guard let model else { return }
        model.applicationActive = true
        edges.foreground()
        // A Picture in Picture window that is still up has done its work.
        pause.didBecomeActive()
        // Whether the guest is awake is the pause's to say, after its edges.
        updateKeyboardMouse()
        clipboard?.didBecomeActive()
        faceIDLink?.didBecomeActive()
        model.refreshFaceIDAvailability()
        updateSpeechCheck()
        writeSpeechDefaultIfEligible()
        let free = freeSpace()
        model.host.freeStorageBytes = free
        // A guest paused for space waits for the person, who may have made
        // room while Andarium was away: the screen says what is free now.
        if model.spacePause != nil { model.spacePause?.freeBytes = free }
        model.microphone?.refresh()
        model.camera?.refresh()
    }

    private func observeRotationPolicy() {
        guard let model else { return }
        withObservationTracking {
            _ = model.hostDrivesGuestRotation
        } onChange: {
            Task { @MainActor in
                guard self.model != nil else { return }
                self.updateGuestRotation()
                self.updateAndroidTurnWatch()
                self.observeRotationPolicy()
            }
        }
    }
}

/// Pausing the guest on the real runtime. The runtime calls run on one serial
/// queue, in the order asked, so a quick return to the app resumes behind a
/// quiesce still in flight.
@MainActor
final class LivePauseEffects: PauseEffects {
    let queue = DispatchQueue(label: "com.imxieyi.andarium.guest-sync", qos: .userInitiated)
    /// The bound on the hold the edge arms (`MediaBackgroundEffects`): the
    /// hold or the release that comes first withdraws it.
    private let bound: GuestGPUHoldBound
    /// The runtime's hold (1), hold at once (2) and release (0).
    private let gpuHold: @Sendable (Int32) -> Int32
    /// Which guest run work that waits on the queue is for.
    let owner: GuestRunOwner
    /// The boot of the run that is starting, when it waits for the application
    /// to return to the foreground.
    var launchHold: LaunchHold?
    /// The runtime's write-back (false) or quiesce (true) of the guest.
    private let settleCall: @Sendable (Bool) -> GuestSettle
    /// The host's GPU and video work settled for the termination, with the
    /// time the edge's wait leaves, after the guest was quiesced for it.
    private let hostSettleCall: @Sendable (DispatchTime?) -> Int32

    /// The reason of the quiesce that precedes the process's end.
    static let terminatingReason = "terminating"

    init(
        bound: GuestGPUHoldBound = GuestGPUHoldBound(),
        owner: GuestRunOwner = GuestRunOwner(),
        gpuHold: @escaping @Sendable (Int32) -> Int32 = { kernarium_runtime_loader_set_gpu_hold($0) },
        settleCall: @escaping @Sendable (Bool) -> GuestSettle = { $0 ? GuestSettle.quiesce() : GuestSettle.sync() },
        hostSettleCall: @escaping @Sendable (DispatchTime?) -> Int32 = {
            GuestSettle.settleHostForTermination(until: $0)
        }
    ) {
        self.bound = bound
        self.owner = owner
        self.gpuHold = gpuHold
        self.settleCall = settleCall
        self.hostSettleCall = hostSettleCall
    }

    func holdGuestGPU() {
        // The bound is withdrawn after the hold, not before: the hold waits
        // for a camera's video to end, and the bound still takes the gate at
        // its deadline meanwhile.
        let result = gpuHold(1)
        bound.withdraw()
        print("Andarium: guest GPU requests held on background (\(result))")
    }

    func releaseGuestGPU() {
        // The release is the last word: a hold of the bound under way finishes
        // before the withdrawal returns, and none lands after it.
        bound.withdraw()
        let result = gpuHold(0)
        print("Andarium: guest GPU requests released (\(result))")
    }

    func flushGuest(until deadline: DispatchTime?) {
        settle(reason: "inactive", quiesce: false, until: deadline)
    }

    /// Writes the guest's storage back and leaves it running, for a reason of
    /// its own: a guest kept running behind its screen is written back every
    /// minute and at a memory warning, since iOS may end it without a word.
    func syncGuest(reason: String) {
        // For the run that asks: a write-back that waits its turn while the
        // run ends is not made on the guest that replaced it.
        settle(reason: reason, quiesce: false, until: nil, ownedBy: owner.current)
    }

    func quiesceGuest(reason: String, until deadline: DispatchTime?) {
        // A boot that waits for the return waits again, if the application
        // left once more before it went.
        launchHold?.close()
        settle(reason: reason, quiesce: true, until: deadline)
    }

    func resumeGuest(finished: @escaping @MainActor () -> Void) {
        // The return resumes a guest that was never started: its boot goes now.
        launchHold?.open()
        queue.async {
            kernarium_runtime_loader_resume()
            Task { @MainActor in finished() }
        }
    }

    /// Asks the runtime to stop the run `stop` belongs to, off the main actor:
    /// the request may wait for a guest being restored or for the runtime's
    /// own lock. It goes through the queue of the other runtime calls that
    /// wait, so it comes after a hold that was asked for before it, and is made
    /// again until the run ends, with the guest's write-back before the first
    /// that reaches one (`GuestStopDelivery`).
    ///
    /// `settle` and `request` are the runtime's, and `interval` how long after
    /// a request it is made again; `settle` returns whether it reached a guest.
    /// A test supplies its own.
    func deliverStop(
        _ stop: RunStop, every interval: DispatchTimeInterval = GuestStopDelivery.interval,
        settle: (@Sendable () -> Bool)? = nil,
        request: @escaping @Sendable () -> Void = { kernarium_runtime_loader_request_stop() }
    ) {
        let settle = settle ?? { Self.settleBeforeStop(for: stop) }
        GuestStopDelivery.deliver(stop, on: queue, every: interval, settle: settle, request: request)
    }

    /// The runtime's write-back of the guest's storage, for the Stop of the run
    /// `stop` belongs to. Returns whether a guest was reached.
    nonisolated static func settleBeforeStop(for stop: RunStop) -> Bool {
        GuestStopDelivery.settleBeforeStop(for: stop, logPrefix: "Andarium: ")
    }

    /// Writes the guest's storage back and suspends it with its RAM left in
    /// the process: the device is short of the space an image of it takes.
    func suspendGuestResident(reason: String, finished: @escaping @MainActor () -> Void) {
        launchHold?.close()
        let assertion = PauseTaskAssertion(named: "guest-sync")
        queue.async {
            let settle = GuestSettle.quiesceResident()
            Task { @MainActor in
                print("Andarium: " + settle.logLine(reason: reason, kept: "RAM kept"))
                assertion.end()
                finished()
            }
        }
    }

    /// Settles the host's GPU and video work for the termination of a guest
    /// that is suspended already, paused for space or in the background: its
    /// storage is written back, and a quiesce would write its RAM to a device
    /// that may be short of space.
    func settleHostForTermination(until deadline: DispatchTime?) {
        settle(reason: Self.terminatingReason, quiesce: false, hostOnly: true, until: deadline)
    }

    /// Set by the runtime that owns this: where the guest's statistics come
    /// from, on their own queue.
    var statistics: (@MainActor () async -> StatsSample?)?

    func guestProcessorTime() async -> UInt64? {
        await statistics?()?.processorTimeNanoseconds
    }

    /// Writes the guest's storage back, and suspends the guest when asked,
    /// under an assertion that keeps the process scheduled until it is done.
    private func settle(
        reason: String, quiesce: Bool, hostOnly: Bool = false, until deadline: DispatchTime?, ownedBy run: Int? = nil
    ) {
        let assertion = PauseTaskAssertion(named: "guest-sync")
        let finished = DispatchSemaphore(value: 0)
        let owner = owner
        let call = settleCall
        let hostSettle = hostSettleCall
        let terminating = hostOnly || (quiesce && reason == Self.terminatingReason)
        queue.async {
            if let run, !owner.owns(run) {
                finished.signal()
                Task { @MainActor in assertion.end() }
                return
            }
            let settle = hostOnly ? nil : call(quiesce)
            // The process ends after this: what the host's GPU and video work
            // holds is settled while the edge still waits.
            let host = terminating ? hostSettle(deadline) : nil
            finished.signal()
            Task { @MainActor in
                if let settle { print("Andarium: " + settle.logLine(reason: reason)) }
                if let host {
                    print("Andarium: the host's GPU and video work settled on \(reason) (\(host))")
                }
                assertion.end()
            }
        }
        if let deadline {
            _ = finished.wait(timeout: deadline)
        }
    }
}

/// A background-task assertion that keeps the process scheduled until it ends:
/// the caller ends it, or iOS expires it. Ending it twice is harmless.
@MainActor
final class PauseTaskAssertion {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(named name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}

// MARK: Snapshots

/// The guest's data snapshots. The application's own state is the lock on the
/// disk: no file lock says on iOS that a guest holds it, so an operation runs
/// only while the guest is stopped (`SnapshotRules.gate`), one at a time, off
/// the main actor, and a start, an erase or the update's Restore waits for the
/// one under way.
extension LiveRuntime: SnapshotDriver {
    var snapshotGate: SnapshotRefusal? {
        guard let model else { return .guestNotStopped }
        return SnapshotRules.gate(
            phase: model.phase, runtimeActive: activity.runtimeActive, operationUnderWay: activity.operation != nil)
    }

    /// Tells the model what the driver is doing when it changed.
    fileprivate func publishSnapshotActivity() {
        let now = SnapshotActivity(
            runtimeActive: SnapshotRules.runtimeActive(
                running: runActive, pending: pending != nil, launching: launching, preparing: preparing),
            operation: snapshotWork ?? (storageBusy ? .guestStorage : nil), revision: snapshotRevision)
        guard now != activity else { return }
        activity = now
        activityChanged?(now)
    }

    func snapshotListing(measured: Bool) async -> SnapshotListing {
        let storage = self.storage
        while true {
            // A caller that was cancelled wants no answer: it gets what the
            // files say now, unmeasured, without waiting or reading again.
            // Waiting on a cancelled task would return at once and spin here.
            let cancelled = Task.isCancelled
            if !cancelled { await settleSnapshotOperation() }
            // A guest being set up or erased changes the files under a listing.
            while storageBusy, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
            let revision = snapshotRevision
            let quick = cancelled || Task.isCancelled
            // A cancellation reaches the measure, which stops between two
            // files and answers unmeasured.
            let reading = Task.detached(priority: .utility) { storage.snapshotListing(measured: measured && !quick) }
            var listing = await withTaskCancellationHandler {
                await reading.value
            } onCancel: {
                reading.cancel()
            }
            // An operation that started or finished while this one read makes
            // it older than the files: read again.
            guard quick || (snapshotOperation == nil && !storageBusy && snapshotRevision == revision) else { continue }
            listing.revision = revision
            listing.whileNotStopped = snapshotGate
            if var unfinished = listing.unfinishedRestore {
                unfinished.lastFailure = rollForwardFailure
                listing.unfinishedRestore = unfinished
            }
            return listing
        }
    }

    func createSnapshot(named name: String) async -> SnapshotResult<SnapshotSummary> {
        await performSnapshot(.create, gated: true) { try $0.createSnapshot(named: name) }
    }

    func restoreSnapshot(_ id: SnapshotID, guest: Guest) async -> SnapshotResult<Guest> {
        await performSnapshot(.restore, gated: true) { try $0.restoreSnapshot(id, guest: guest) }
    }

    func deleteSnapshot(_ id: SnapshotID) async -> SnapshotResult<Void> {
        await performSnapshot(.delete, gated: true) { try $0.deleteSnapshot(id) }
    }

    func renameSnapshot(_ id: SnapshotID, to name: String) async -> SnapshotResult<Void> {
        await performSnapshot(.rename, gated: false) { try $0.renameSnapshot(id, to: name) }
    }

    /// Waits for the snapshot operation under way, if any.
    fileprivate func settleSnapshotOperation() async {
        while let operation = snapshotOperation { await operation.value }
    }

    /// Waits for the preparation of a start, if one is in hand: it writes the
    /// guest's files, and goes on to its end after the person stopped the
    /// start. Not for the preparation's own use (it settles the snapshot
    /// operation itself).
    fileprivate func settlePreparation() async {
        while let task = preparation { await task.value }
    }

    /// Waits until nothing else writes the guest's files: the preparation of a
    /// start and the snapshot operation under way, which may follow one
    /// another. What changes the files, besides a start, begins after it.
    fileprivate func settleGuestFiles() async {
        while preparation != nil || snapshotOperation != nil {
            await settlePreparation()
            await settleSnapshotOperation()
        }
    }

    /// Runs `body` on the storage off the main actor as the one operation
    /// under way. A gated one refuses unless the guest is stopped and idle;
    /// one that is not (Rename) waits its turn, and refuses only while a guest
    /// is being set up or erased.
    private func performSnapshot<Value: Sendable>(
        _ work: SnapshotWork, gated: Bool, _ body: @escaping @Sendable (TwoDiskStorage) throws -> Value
    ) async -> SnapshotResult<Value> {
        if gated {
            if let refusal = snapshotGate { return .refused(refusal) }
        } else {
            await settleGuestFiles()
            if storageBusy { return .refused(.busy) }
        }
        let storage = self.storage
        let working = Task.detached(priority: .userInitiated) { () -> SnapshotResult<Value> in
            do {
                return .done(try body(storage))
            } catch let unfinished as SnapshotRestoreUnfinished {
                // The data is in place and the intent stands: the caller is told as a value, and the cause is kept.
                return .failed(unfinished)
            } catch let refusal as SnapshotRefusal {
                return .refused(refusal)
            } catch {
                return .failed(error)
            }
        }
        // The operation clears itself before it ends, so what waits for it
        // never sees it set once it has finished.
        let operation = Task { [weak self] in
            _ = await working.value
            self?.snapshotWork = nil
            self?.snapshotRevision += 1
            self?.snapshotOperation = nil
        }
        snapshotWork = work
        snapshotOperation = operation
        var result = await working.value
        await operation.value
        if case .failed(let error) = result, let unfinished = error as? SnapshotRestoreUnfinished {
            rollForwardFailure = SnapshotFailure(unfinished.cause)
            result = .refused(.restoreUnfinished)
        } else if work == .restore, result.value != nil {
            rollForwardFailure = nil
        }
        // A restore or a delete changes what the device has free.
        model?.host.freeStorageBytes = AppEntry.freeStorageBytes()
        return result
    }
}
