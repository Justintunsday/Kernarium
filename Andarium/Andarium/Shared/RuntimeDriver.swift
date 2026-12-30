// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import GuestHostCore
#if FEEDBACK_MAIL
import UIKit
#endif

/// What the Cancel button of a long task does. Two are equal when they are the
/// same button, so a state that only changes its words stays equal to itself.
struct BusyCancel: Equatable {
    let id = UUID()
    let action: @MainActor () -> Void

    static func == (lhs: BusyCancel, rhs: BusyCancel) -> Bool { lhs.id == rhs.id }
}

/// How an operation ended, when its overlay stays up to say so until the
/// person closes it.
struct BusyResult: Equatable {
    /// How the card presents the end: the operation did what was asked (a
    /// check), did it but not all of it (a warning, in the colour the app's
    /// cautions have), or did not do it (a failure).
    enum Style: Equatable {
        case success, warning, failure
    }

    var style: Style
    /// Closes the overlay.
    let dismiss: BusyCancel

    /// The operation did not do what was asked.
    var failed: Bool { style == .failure }

    init(style: Style, dismiss: BusyCancel) {
        self.style = style
        self.dismiss = dismiss
    }

    init(failed: Bool, dismiss: BusyCancel) {
        self.init(style: failed ? .failure : .success, dismiss: dismiss)
    }
}

/// The words an operation ends with on its card, and how the card presents them.
struct BusyWords: Equatable {
    var title: String
    var detail: String
    var style = BusyResult.Style.success
}

/// A long task the screens wait for: creating or erasing a guest, or one of
/// the guest's own operations.
struct BusyState: Equatable {
    var title: String
    var detail: String
    /// 0 to 1, or nil while the length of the task is not known.
    var progress: Double?
    /// Shows a Cancel button that does this; nil for a task that cannot stop.
    var cancel: BusyCancel?
    /// Set once the task is over: the overlay then shows how it ended and a
    /// button that closes it, in place of the progress and Cancel.
    var result: BusyResult?
}

/// What a running operation tells the overlay: any part may be left out.
nonisolated struct BusyUpdate: Sendable {
    var progress: Double?
    var detail: String?
    /// False once the task is past the point where it can stop. True again is
    /// sent only by an install that has finished installing and goes on to copy
    /// the app's data, which can be stopped.
    var cancellable: Bool?

    init(progress: Double? = nil, detail: String? = nil, cancellable: Bool? = nil) {
        self.progress = progress
        self.detail = detail
        self.cancellable = cancellable
    }
}

/// Something the person should know and acknowledge.
struct AppAlert: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var message: String
    /// The alert also offers to open Settings at ADB over network.
    var opensAdbSettings = false
}

/// What the alert says when ADB over network turns itself on at a boot.
enum AdbStartupWords {
    static let title = String(
        localized: "ADB over network is on",
        comment: "Title of the alert after ADB over network turned on at a start of Android.")
    static let message = String(
        localized: "Start with Android turned it on. Android asks before a new computer or app connects.",
        comment: "Text of the alert titled ADB over network is on. Start with Android is the switch in Settings.")
    /// Opens Andarium's own Settings; `Open Settings` elsewhere opens the iOS
    /// app, which some translations name.
    static let openSettings = String(
        localized: "adbAlert.openSettings", defaultValue: "Open Settings",
        comment:
            "Button of the alert titled ADB over network is on. It opens Andarium's own Settings, not the iOS Settings app."
    )
}

/// Settings' Install APK asks whether to install an app Android refused for
/// the version it was built for, with the versions when Android named them.
struct LegacyInstallQuestion: Identifiable, Equatable {
    let id = UUID()
    var target: LegacyTarget
}

/// How far the system lets Andarium use the microphone.
enum MicrophoneState: Equatable {
    case notAsked, denied, granted
}

/// A question about a permission iOS has already refused, which only the
/// person can change in Settings.
enum PermissionPrompt: Identifiable, Equatable {
    case microphone
    /// The camera is refused or restricted; the words follow the access
    /// (`CameraWords.alert`).
    case camera
    /// The location is refused, restricted, off or approximate; the words
    /// follow the access (`LocationWords.alert`).
    case location
    /// The local network is refused, which only the person can change in
    /// Settings.
    case localNetwork

    var id: Self { self }
}

/// What the device application does behind the screens: the guest's files and
/// its run. The Simulator preview has no driver, and the model then plays the
/// same steps against mock data.
@MainActor
protocol RuntimeDriver: AnyObject, OldAppsSource, AndroidAppsSource, JitDriver {
    func create(_ guest: Guest, progress: @escaping @Sendable (Double) -> Void) async throws -> Guest
    /// Deletes the guest and everything it stored, its choices included.
    func erase(progress: @escaping @Sendable (Double) -> Void) async throws
    /// Erase's first step: the guest's Face ID consent is turned off in its settings on disk, and the generation
    /// its tags were made under is retired, before anything is deleted. Throws, with nothing deleted, where that
    /// cannot be done; the model publishes the switch off once it returns, before `erase`.
    func withdrawFaceIDConsent() async throws
    /// The guest's choices as the disk says them now; nil where there are none. Throws where they cannot be read.
    func readGuestBack() throws -> Guest?
    /// Incomplete storage's Repair: writes the settings file and nothing else.
    func repairSettings(_ guest: Guest) async throws -> Guest
    /// What Set Up would be refused over, without changing anything; nil when
    /// it would go on.
    func setUpRefusal() -> SetUpRefusal?
    func save(_ guest: Guest) throws
    /// What a start would be, from the guest's files; nil when they cannot be
    /// read, which a start then reports.
    func startPlan() -> StartPlan?
    /// Whether the guest's first Android boot has not been seen to complete,
    /// which outlasts a start that ended before it: the next start is long by
    /// its nature (`SlowStart`) though its disk exists.
    func firstBootPending() -> Bool
    /// The values that tell this installation from another (its serial number,
    /// its hardware address, the adb key and the time zone it was given), which
    /// a text the guest printed has taken out wherever they stand
    /// (`SendFeedbackStartLog.masked`); none for a driver with no guest.
    func guestIdentifiers() -> GuestIdentifiers
    /// What the guest's data disk occupies now, measured from its file; the
    /// guest changes it while it runs.
    func measuredUsedBytes() -> UInt64
    /// A run is wanted. The runtime starts once the guest's display has its
    /// size, after the disk is ready.
    func begin(guest: Guest, mode: StartMode, kind: BootKind)
    /// The boot screen no longer needs the live console quote.
    func bootScreenClosed()
    /// The person stops the start under way, from the boot screen's notice
    /// for a slow start. A run that is under way has its guest asked to write
    /// its storage back (for `StopSettle.bound` at most), then is asked to
    /// stop, and ends through the runtime's result, which the model reports as
    /// the person's (`RunEnd.stoppedByUser`); a start that has not reached the
    /// runtime yet is ended here, and the model hears it as a run that ended.
    func stopGuest()
    /// Puts the data back to what the update that did not finish started
    /// from; the guest does not start. It waits for a snapshot operation under
    /// way, as a start does.
    func restoreUpdate() async throws
    /// The person resumes a guest paused for want of space. Reads the space
    /// again and wakes the guest when it is at least `RunSpace.resumeAtBytes`;
    /// returns whether it did. The guest stays paused otherwise.
    func resumeAfterSpacePause() async -> Bool
    /// The person asks to check again over a guest that could not be paused:
    /// reads the space, and returns true when there is enough for the guest
    /// to run on; otherwise pauses the guest again, and the model hears how
    /// that came out.
    func checkSpaceAfterPauseFailed() async -> Bool
    /// The person shuts down a guest paused for want of space: wakes it
    /// without watching the space again and asks Android to power off, which
    /// ends the run. Throws when Android cannot be asked; the guest runs on
    /// and the watch starts again then.
    func shutDownAfterSpacePause() async throws
    /// Says which denial of the network the notice is up for (nil: none), for
    /// the session record. The runtime keeps it; saying it again changes
    /// nothing.
    func setNetworkNotice(_ denial: NetworkDenial?)
    /// Lets the guest play its haptics on the device, or not: the Haptics
    /// switch, which applies at once.
    func setHaptics(_ on: Bool)
    /// Settings' "When hot" changed (`AppModel.heatLimitOn`): Android is told
    /// how hot the device is, or nothing, at once.
    func setHeatLimit(_ on: Bool)
    /// Whether Android's media plays, as its session was last read.
    var androidMediaPlays: Bool { get }
    /// Whether the guest's playback mixes with other audio
    /// (`AppModel.updateOutputMix`): told as it changes.
    func setAudioOutputMix(_ mix: AudioOutputMix)
    /// The choice in force changed while the guest runs (Settings has Home's
    /// row): what stood on the old one is let go of, and the next leave reads
    /// the new one (`PauseController.backgroundModeChanged`).
    func backgroundModeChanged()
    /// Settings' "Use the pointer as touch" changed: the guest has no mouse
    /// while it is on.
    func setPointerAsTouch(_ on: Bool)
    /// Settings' "Use iOS keyboard" changed: on, Android's on-screen keyboard
    /// is replaced by the native iOS keyboard via the bridge IME.
    func setIosKeyboard(_ on: Bool)
    /// The scene's pointer lock was granted or released.
    func pointerLockDidChange(_ locked: Bool)
    /// The scene's geometry changed, which may include its interface
    /// orientation.
    func sceneGeometryDidChange()
    /// Asks the guest for a bug report and copies it into `BugReportStaging`.
    /// Returns the staged file; cancelling the task stops the report.
    func createBugReport(update: @escaping @Sendable (BusyUpdate) -> Void) async throws -> URL
    /// The guest kernel's counters that bear on a stall (`GuestProcFiles`), as
    /// entries for the bug report; empty when the guest cannot be read now.
    func guestStallFiles() async -> [BugReportArchive.Entry]
    /// Installs the app at `url`, which the caller can read, into the guest:
    /// an .apk, or a file that holds an app in parts (.apks, .xapk, .apkm).
    /// Its size is read once the file is in hand, since an iCloud file has
    /// none before. Cancelling the task stops it while the file is still being
    /// sent (an archive's parts go into an install session, which the stop
    /// abandons). `bypassLowTargetSdkBlock` is true only for the second
    /// attempt of Settings' Install APK, after the person chose to install an
    /// app Android refused for the version it was built for; without it that
    /// refusal throws `LegacyApkRefused`.
    func installApk(
        at url: URL, bypassLowTargetSdkBlock: Bool, update: @escaping @Sendable (BusyUpdate) -> Void
    ) async throws -> ApkInstallOutcome
    /// Whether the guest's USB debugging setting is on; nil when it cannot be
    /// read now.
    func usbDebugging() async -> Bool?
    /// Whether Android has mounted its internal storage (`InternalStorage`);
    /// nil when it cannot be read now. Android's boot ends before it does.
    func storageReady() async -> Bool?
    /// The sender rules declared by the running SMS service.
    func smsSenderRules() async -> GuestSms.SenderRules?
    /// Delivers a text message to the guest as if from the network, over the
    /// service's own channel (`GuestSmsChannel`), and returns what is known of
    /// the request. The request's identifier and attempt are the message's
    /// (`GuestSms.Retries`); `GuestSms.result` says what the outcome means.
    /// Cancelling the task ends the exchange at once.
    func sendSms(_ request: GuestSmsRequest) async -> GuestSmsChannel.Outcome
    /// What the bar owes the person about a message whose result was not yet
    /// shown (`TextMessageNotice`), in this instance's directory.
    var textMessageNotice: TextMessageNotice { get }
    /// Android's screen reader in the guest; nil when the guest did not
    /// answer (a read that fails is not a state).
    func readScreenReader() async -> ScreenReaderState?
    /// Turns the screen reader on or off, keeping every other accessibility
    /// service the guest has on, and returns the state Android reports after
    /// the same command. `services` are the components of one reader, to add
    /// when turning on and to take out when turning off. Throws
    /// `ScreenReaderRefusal.notInstalled` where a service to turn on has no
    /// package in the guest (nothing is written then), and another error when
    /// the command or its answer failed.
    func changeScreenReader(_ on: Bool, services: [String]) async throws -> ScreenReaderState
    /// Opens Android's Accessibility page on the guest's screen.
    func openAccessibilitySettings() async throws
    /// Opens the listener of ADB over the network on the device's network
    /// addresses. When `authenticateWithHostKey` is true (Recovery mode),
    /// incoming connections perform host-key authentication against the
    /// guest's `adbd` so external clients can connect without a prompt.
    /// When `loopbackOnly` is true, the listener binds `127.0.0.1` only.
    func startAdbOverNetwork(authenticateWithHostKey: Bool, loopbackOnly: Bool) throws
    /// Closes the listener and every computer's connection through it.
    func stopAdbOverNetwork()
    /// The listener is open. It is not after it ended on its own (iOS can end
    /// a listening socket while the application is suspended); starting it
    /// again opens a new one and keeps the connections already made. One that
    /// failed before accepting anyone still counts while the bridge waits out
    /// the pause before it reports the loss, which is what paces the reopens.
    var adbListening: Bool { get }
    /// Opens the listener again, which the model asks when the one it had
    /// ended on its own, and only for a run that has not ended and whose guest
    /// is awake, not suspended or being resumed. Returns false, opening
    /// nothing, when it is not: the driver tells the model
    /// (`reopenAdbListenerIfLost`) once a guest that was not awake is. The
    /// check and the open are one step, and the run's end cannot be
    /// published while it is under way, so no listener is opened after the
    /// runtime's thread has ended the run, whenever the model hears of it.
    func reopenAdbOverNetwork() throws -> Bool
    /// The device's IPv4 address on a local network, which a computer
    /// connects to; nil without one.
    func localNetworkAddress() -> String?
    /// One reading of the running guest's host-side figures, taken off the
    /// main thread; nil when no guest runs.
    func readStatistics() async -> StatsSample?
    /// How many graphics allocations the host has refused the running guest,
    /// since its display was made; nil when no guest runs. It reads one
    /// counter, never waits for the guest and may be asked while the
    /// statistics are not shown.
    func readGraphicsRefusals() async -> UInt64?
    /// The guest's graphics memory budget and who holds it: only holders
    /// quiet for `minimumIdle` and holding `minimumBytes` or more are listed.
    /// nil when no guest runs or its GPU has not started. It reads counters,
    /// never waits for the guest and may be asked while the statistics are not
    /// shown.
    func readGraphicsMemory(minimumIdle: Duration, minimumBytes: UInt64) async -> GraphicsMemoryReading?
    /// Frees graphics memory by asking Android to end the cached app that
    /// holds the most of it (`GraphicsReclaim.reclaim`), within the guest's
    /// shell; nothing is ended that the activity manager does not list under
    /// the holder's process.
    func reclaimGraphicsMemory(_ reading: GraphicsMemoryReading, using policy: GraphicsReclaim) async
        -> GraphicsReclaimResult
    /// The guest kernel's own memory figures; nil when they could not be
    /// had: the kernel does not answer the request yet, or asking could wake
    /// a guest that sleeps. The caller keeps the last figures then. It may
    /// wait up to half a second, and never on the main thread.
    func readGuestMemory() async -> GuestMemorySample?
    #if FEEDBACK_MAIL
    /// The running boot's bounded console tail, from this driver's own callback.
    func startConsoleOutput() -> String?
    /// The guest's display as the host presents it now, as a PNG file at the
    /// pixels of the display view and nothing of the application's screens
    /// over it; nil when no guest runs, the display is not there or the
    /// picture could not be made.
    func captureGuestDisplay() async -> Data?
    /// Seconds the guest has run in this session; nil while none runs.
    func runningSeconds() -> Int?
    #endif
    /// Whether the runtime decides the start's JIT question before it lets the
    /// start go on and says so to the model (`releaseRootChoicesAfterJitDecision`):
    /// only then does the start hold the root choices until that decision
    /// (`AppModel.holdRootChoicesForJitDecision`), since nothing else lets them go.
    var releasesRootChoicesAtJitDecision: Bool { get }
    /// The root the carried release holds (`RootRelease`), nil when it holds
    /// none: the boot screen's Magisk app step needs it.
    var rootRelease: RootRelease? { get }
    /// The release's own copy of the official Magisk app, which the step puts
    /// in the guest; nil with no root.
    var rootApkURL: URL? { get }
    /// Puts the release's own copy of the Magisk app in the guest, reading it
    /// from the file it opens without following a link (`RootRelease.openApk`).
    /// Throws when that file is not the release's regular file or the install
    /// fails. A driver with no root has none to put in.
    func installRootApp() async throws
    /// The runtime's record of the run the last `begin` asked for, as it stands:
    /// which ramdisk the boot used (`SessionRecord.ramdisk`), how far it got
    /// and how it ended. Nil until the runtime has begun that run's session:
    /// the record of an earlier run is moved aside as the run is asked for
    /// (`RunRecord`), so none is ever taken for it.
    func currentSessionRecord() -> SessionRecord?
    /// Moves the record of the run that ended aside for the bug report, once
    /// what was decided from it is saved (`RunRecord`): a launch that comes
    /// before the next run begins reads no record of a run that was settled.
    func retireRunRecord()
    /// Whether the earlier run's record kept beside the others is this
    /// process's own: a retirement moved one aside (`RunRecord`).
    var retiredAnEarlierRun: Bool { get }
    /// The guest's shell, for the short questions about the Magisk app; nil
    /// when there is none to ask.
    var guestShell: (any GuestShell)? { get }
    /// The runtime's port forwarding; nil where the driver carries none, and
    /// Settings then offers none.
    var portForwarding: (any PortForwardingSource)? { get }
    /// The runtime's device search on the local network; nil where the driver
    /// carries none, and Settings then offers none.
    var localDiscovery: (any LocalDiscoverySource)? { get }
    /// Asks Recovery to reboot to Android or back into Recovery.
    func rebootFromRecovery(to target: RecoveryRebootTarget) async throws -> RecoveryControlOutcome
    /// Asks Recovery to power off via ADB shell.
    func powerOffFromRecovery() async throws -> RecoveryControlOutcome
    /// Reads Recovery's diagnostic logs over ADB shell when available.
    func recoveryGuestLogs() async -> RecoveryGuestLogs
}

extension RuntimeDriver {
    func setIosKeyboard(_ on: Bool) {}
    /// A driver with no files has no consent to withdraw and nothing to read back.
    func withdrawFaceIDConsent() async throws {}
    func readGuestBack() throws -> Guest? { nil }
    func smsSenderRules() async -> GuestSms.SenderRules? { .legacy }
    /// A driver with no image to ask lists no old app: the feature is not offered.
    func listOldApps(limit: Duration?) async -> OldAppListing { .unavailable }
    func setOldApp(_ package: String, on: Bool) async -> OldAppWrite { .failed }
    func isOldAppOpen(_ package: String) async -> Bool? { nil }
    /// A driver with no image to ask has no apps to offer and cannot open one.
    var androidAppsTool: (any AndroidAppsTool)? { nil }
    func awaitAndroidReady(homeReached: Bool) async -> AndroidAppReadiness.Outcome { .timedOut }
    /// A driver with no guest to read adds nothing.
    func guestStallFiles() async -> [BugReportArchive.Entry] { [] }
    /// A driver with no session record has nothing to tell.
    func setNetworkNotice(_ denial: NetworkDenial?) {}
    /// A driver with no thermal session tells Android nothing either way.
    func setHeatLimit(_ on: Bool) {}
    /// A driver with no media reader and no runtime sound has neither.
    var androidMediaPlays: Bool { false }
    func setAudioOutputMix(_ mix: AudioOutputMix) {}
    func backgroundModeChanged() {}
    /// A driver with no JIT decision of its own holds no root choices for one.
    var releasesRootChoicesAtJitDecision: Bool { false }
    /// Convenience overloads defaulting `authenticateWithHostKey` / `loopbackOnly` to false.
    func startAdbOverNetwork() throws { try startAdbOverNetwork(authenticateWithHostKey: false, loopbackOnly: false) }
    func startAdbOverNetwork(authenticateWithHostKey: Bool) throws {
        try startAdbOverNetwork(authenticateWithHostKey: authenticateWithHostKey, loopbackOnly: false)
    }
    func rebootFromRecovery(to target: RecoveryRebootTarget) async throws -> RecoveryControlOutcome { .acknowledged }
    func powerOffFromRecovery() async throws -> RecoveryControlOutcome { .acknowledged }
    func recoveryGuestLogs() async -> RecoveryGuestLogs { RecoveryGuestLogs() }
    /// A driver with no release to read has no root to offer.
    var rootRelease: RootRelease? { nil }
    var rootApkURL: URL? { nil }
    func installRootApp() async throws { throw CancellationError() }
    var guestShell: (any GuestShell)? { nil }
    var portForwarding: (any PortForwardingSource)? { nil }
    var localDiscovery: (any LocalDiscoverySource)? { nil }
    func currentSessionRecord() -> SessionRecord? { nil }
    func retireRunRecord() {}
    func bootScreenClosed() {}
    var retiredAnEarlierRun: Bool { false }
    /// A driver with no guest has no values that tell an installation apart.
    func guestIdentifiers() -> GuestIdentifiers { .none }
    #if FEEDBACK_MAIL
    func startConsoleOutput() -> String? { nil }
    /// A driver with no display has no picture, and no run to time.
    func captureGuestDisplay() async -> Data? { nil }
    func runningSeconds() -> Int? { nil }
    #endif
}

/// What a screen needs from its launch arguments to open a state directly.
struct ScreenHints {
    var scrollTarget: String?
    var infoPage: InfoPage?
}
