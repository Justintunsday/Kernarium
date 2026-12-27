// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import GuestHostCore
import Observation
import SwiftUI

/// A view that shows the guest's statistics.
enum StatisticsViewer: Hashable {
    /// The statistics over the session: the capsule, or the figures in the
    /// cover's strip.
    case pill
    /// The Stats rows of the session's Settings.
    case settings
}

/// Set Up refused to go on over the guest's folder (`SetUpRefusal`), with the
/// guest it was asked to create.
struct IncompleteStorage: Equatable {
    var refusal: SetUpRefusal
    var guest: Guest
}

enum SheetKind: String, Identifiable, Hashable, CaseIterable {
    case create, resize, info, system, display, whatsNew, snapshots, profiles, appUpdate

    var id: String { rawValue }
}

/// What a launch argument asks the session to show first.
struct SessionPreset: Equatable {
    /// Android's volume panel, as after a volume key press.
    var volumePanel = false
    var settings = false
    /// Settings opens at full height instead of half.
    var settingsLarge = false
    /// Settings scrolls to the section with this identifier ("stats" or
    /// "capabilities").
    var settingsScroll: String?
    /// Settings opens on the Old app compatibility page (the preview).
    var oldAppsPage = false
    /// Settings opens on the Add to Home Screen page (the preview), and on the
    /// guide of the app with this identifier when one is stated.
    var addToHomePage = false
    var addToHomeGuide: String?
    /// The text the Add to Home Screen page's search starts with (the preview).
    var addToHomeQuery: String?
    /// Settings opens on the Port forwarding page (the preview), on the page of
    /// the forward at this index when one is stated, or on the add sheet.
    var portForwardPage = false
    var portForwardOpen: Int?
    var portForwardAdd = false
    /// Settings opens with the confirmation of a Recovery control up (the preview):
    /// "reboot", "reboot-recovery", "power-off" or "force-stop".
    var recoveryConfirm: String?
    var powerMenu = false
    var leftEdge = false
    var guestScreen: GuestScreen = .home
}

enum GuestScreen: Equatable {
    /// Android's home screen.
    case home
    /// The launcher's search with Android's own keyboard up.
    case search
    /// Android's first-run setup.
    case setup
    /// Android's screen asleep.
    case off
}

/// What the running guest offers through Settings (ADB and the stats
/// overlay) and whether its side keys are open. It lasts for one run.
@Observable
final class SessionState {
    /// ADB over network is on: the listener runs.
    var adb = false
    /// In Recovery, whether ADB forwarding binds to `127.0.0.1` only (USB `iproxy`
    /// & this device) or all IPv4 interfaces (`0.0.0.0`). Defaults to loopback-only.
    var recoveryAdbScope: AdbBindScope = .loopbackOnly
    /// The device's address on the local network while `adb` is on; nil
    /// without one.
    var adbAddress: String?
    /// Why ADB over network did not start, in words.
    var adbProblem: String?
    /// The guest's USB debugging setting as last read; nil until it has
    /// been. ADB over network needs it on.
    var usbDebugging: Bool?
    /// Whether the guest's internal storage is up, as last read; nil until it
    /// has been. Android ends its boot some seconds before it, and the file
    /// browser waits for it.
    var storageReady: Bool?
    /// What the session knows of Old app compatibility (`OldApps.swift`).
    let oldApps = OldAppsState()
    /// What the session knows of port forwarding (`PortForwarding.swift`).
    let portForwarding = PortForwardingState()
    /// iOS refuses Andarium the local network, as the device search's row on
    /// Home last heard (`AppModel+LocalDiscovery.swift`).
    var localNetworkRefused = false
    var showStats = false
    var readout = Readout()
    /// The side keys are open. The session owns it because a touch on the
    /// guest's display, which is another view, closes them.
    var iosKeyboardActive = false
    var iosKeyboardStatus: IosKeyboardStatus = .off
    var sideKeysOpen = false
    /// How often VoiceOver was asked to go to Android's screen, which the display follows as this rises
    /// (`GuestDisplayAccessibility.focusRequests`).
    var displayFocusRequests = 0
    /// The side the closed side keys are on, as they last chose it. They
    /// report it as they appear and move, in whatever form the keys are at the
    /// moment, so that a change of form that ends where it began leaves it.
    var keysSide: KeysEdge = .right
    /// Whether the keys are in a form that has a side: on an edge, and not the
    /// cover's column or the deck's row. The plan says it (`SessionPlan.keys`).
    var keysOnAnEdge = false
    /// The edge the words that send a person back to the keys name
    /// (`ScreenReaderWords.wayBack`), derived from the form, the side and
    /// whether the keys are open: the side the closed keys are on. None where
    /// the keys have no side (the column, the deck), and none while they are
    /// open: the open group stands beside the edge, and a touch on the edge
    /// itself reaches the guest and closes them. Setting it is the keys
    /// reporting a side.
    var keysEdge: KeysEdge? {
        get { keyBarShowing ? .bottom : keysOnAnEdge && !sideKeysOpen ? keysSide : nil }
        set {
            keysOnAnEdge = newValue != nil
            if let newValue { keysSide = newValue }
        }
    }
    /// The key bar is up under Android's screen, in place of the side keys
    /// (`AppModel.keyBarShown`); then the way back names it.
    var keyBarShowing = false
    /// Android's screen reader in this session: what Android last said of it,
    /// a change under way and the card that asks about it.
    let reader = ScreenReaderSession()
    /// The text message being written in the bar over Android, and how the
    /// last send went. It lasts for this run.
    let textMessage = TextMessageState()
    /// What the run keeps of the key bar: its space, once VoiceOver has run in it
    /// (`AppModel+KeyBar.swift`).
    var keyBarRun = KeyBarRun()
    /// The key bar's Volume channel; made as the bar first shows (from a view's body, so not
    /// observed), ended with the run.
    @ObservationIgnored var keyBarVolume: KeyBarVolume?
    /// The navigation exchange under way for the bar.
    @ObservationIgnored var keyBarNavigationTask: Task<Void, Never>?
    /// The end in time of the bar's request for VoiceOver's focus on its Settings key, which starts with the
    /// ask (`AppModel.settingsDismissed`).
    @ObservationIgnored var keyBarAskTimer: Task<Void, Never>?
    /// The sentence that says what the keys are now, which the bar's coming up in this run owes the person,
    /// held while an alert is up (`AppModel.followVoiceOver`).
    @ObservationIgnored var keyBarSentenceWaiting: String?
    /// VoiceOver's focus is on the Volume key, by its own notice of where it landed or by an adjustment
    /// made there: a level read as it landed is said only meanwhile.
    @ObservationIgnored var keyBarFocusOnVolume = false
    /// What of the window the open text message bar and its keyboard cover (`KeyBar.textBarCovers`); the
    /// key bar's keys under it are out of the accessibility tree. A bar that closes in the moment it came up can leave
    /// what it covered here, for iOS drops a view's second change within one frame: `openTextBarCovers` is asked.
    var textBarCovers: [CGRect] = []
    /// What the text message bar covers now: nothing while it is closed.
    var openTextBarCovers: [CGRect] { textMessage.isOpen ? textBarCovers : [] }

    /// The address the preview shows, from the range reserved for examples.
    static let previewAddress = "198.51.100.23"

    /// Puts the side keys away. A touch that begins on the guest's display
    /// calls it, so the touch both reaches Android and closes the keys.
    func closeSideKeys() {
        guard sideKeysOpen else { return }
        withAnimation(SideKeysOverlay.motion) { sideKeysOpen = false }
    }
}

/// What the screens read and change. The guest's life (create, start, boot,
/// erase, how a run ends) is `Lifecycle` in AndariumCore; this adds what only
/// a screen holds: the open sheet, display options and the session's state.
@Observable
final class AppModel {
    var lifecycle: Lifecycle {
        // The readings run while the guest does.
        didSet {
            if lifecycle.phase != oldValue.phase {
                // The notice belongs to the boot screen: any other screen has
                // no start under way to call slow.
                if case .booting = lifecycle.phase {
                } else {
                    if case .booting = oldValue.phase { driver?.bootScreenClosed() }
                    slowStart.finish()
                    confirmingStop = false
                }
                refreshStatistics()
                refreshGraphicsNotice()
                showThermalNoticeIfWaiting()
                refreshLocationNotice()
            }
            if (lifecycle.guest == nil) != (oldValue.guest == nil) { refreshNetworkWatch() }
            // The switch is the guest's choice: another guest, or none, brings its own.
            if lifecycle.guest?.faceID != oldValue.guest?.faceID { faceID.on = lifecycle.guest?.faceID ?? false }
            if lifecycle.phase != oldValue.phase, lifecycle.phase == .home { refreshFaceIDAvailability() }
            // A call to StikDebug that waits for a debugger has nothing to start
            // once Home is left or the virtual machine is erased.
            if case .waiting = jit.call, lifecycle.phase != .home || lifecycle.guest == nil {
                jitCoordinator.endStikDebugWait()
                androidAppsStikDebugWaitEnded()
            }
        }
    }
    var host: HostDevice
    /// Whether the iPad app runs on a Mac or on an Apple Vision Pro, and what
    /// its system offers: this process's.
    private let processPadAppHost = IPadAppHost.system
    var padAppHost: IPadAppHost {
        if let playedPadAppHost { return playedPadAppHost }
        return processPadAppHost
    }
    /// The guest's files, when the runtime behind the screens can reach them.
    var fileBrowser: FileBrowserModel? {
        didSet {
            fileBrowser?.isAvailable = { [weak self] in self?.filesAvailable ?? false }
            fileBrowser?.mayPick = { [weak self] in self?.refusesSheets == false }
        }
    }
    /// The system this build of Andarium carries.
    var system: SystemInfo
    /// Whether Android's media is passed through to iOS on this system
    /// (`MediaPassthrough`): the system's own answer, which a preview or a test
    /// that plays another sets. A build without background modes
    /// (`NO_BACKGROUND_MODES`) has no use for the passthrough: false.
    var mediaPassthroughOffered: Bool
    #if NO_BACKGROUND_MODES
    /// The AltStore configuration has no background mode: the modes that keep
    /// Android running behind the screen are never offered, and nothing lets
    /// the guest's stored choice reach the mode in force.
    let backgroundModes = BackgroundModeAvailability.off
    #else
    /// Whether the two modes that keep Android running behind the screen are
    /// offered (`BackgroundModeAvailability`): on, unless a test's launch turns
    /// them off. Off, nothing lets the guest's stored choice reach the mode in
    /// force or the section that offers it.
    var backgroundModes = BackgroundModeAvailability.on
    #endif
    /// What the runtime behind the screens can do; a screen shows only the
    /// controls whose capability exists.
    var capabilities: Capabilities
    /// Free space a new guest needs, which the storage behind the screens
    /// decides.
    var createRequirementBytes: UInt64
    /// The largest data disk the carried system accepts, in GiB; the storage
    /// rulers stop there when it is below `Limits.capacityRangeGiB`.
    var releaseMaximumGiB = Limits.capacityRangeGiB.upperBound
    /// The sizes the storage rulers offer, in steps of 4 GiB.
    var capacityStopsGiB: [Int] { Limits.capacityStopsGiB(releaseMaximumGiB: releaseMaximumGiB) }
    /// Storage only grows, so a guest at the last of `capacityStopsGiB` has
    /// nothing for Resize to offer.
    var guestIsAtLargestStorageSize: Bool {
        guard let guest else { return false }
        return guest.capacityGiB >= (capacityStopsGiB.last ?? Limits.capacityRangeGiB.upperBound)
    }
    /// The size Home names when Resize is asked at the largest size: the last
    /// stop, which is below the ruler's end where the release or the device
    /// allows no more.
    var largestStorageGiB: Int {
        capacityStopsGiB.last ?? guest?.capacityGiB ?? Limits.capacityRangeGiB.upperBound
    }
    /// Resize was asked at the largest size and Home says so (an alert).
    var largestStorageSizeShowing = false
    /// Home's Resize: the sheet where there is a larger size to choose, the
    /// alert where there is none.
    func resizeStorage() {
        if guestIsAtLargestStorageSize {
            largestStorageSizeShowing = true
        } else {
            sheet = .resize
        }
    }
    var sheet: SheetKind? {
        didSet {
            if sheet != nil { displayCovered() }
            if oldValue == nil, sheet != nil, refusesSheets { sheet = nil }
        }
    }
    /// This copy of the application carries no usable system, so no runtime was
    /// made (`driver` stays nil) and nothing can run a guest: a start would
    /// only act out a boot, as the preview app does, and end on a blank
    /// session. Start and Set Up are off; the launch's alert says why.
    var carriesNoSystem = false
    var startBlocked = false
    /// The free space the refused start asked for, which the alert names: the
    /// verdict's own figure, so the alert never says another one than refused it.
    var startBlockedNeededBytes: UInt64 = Limits.startReserveBytes
    /// Erase guest is asking to be confirmed.
    var confirmingErase = false
    /// Set Up was refused over files that are already there (UI owed: the key
    /// store's screens T22, T22b and T22c; a plain alert shows this until
    /// they exist). It keeps the guest Set Up was asked to create, for Repair
    /// and Try Again.
    var incompleteStorage: IncompleteStorage?
    /// What Set Up would be refused over, from the folder as it was last
    /// looked at (`refreshExistingStorage`). Files that are there make Create
    /// available whatever the free space says, so that its refusal, and the
    /// way on it offers, can be reached.
    private(set) var existingStorage: SetUpRefusal?
    /// What a start would be, from the guest's files: Home words Start and
    /// shows the update notices by it.
    var plan: StartPlan = .normal
    /// The release the running boot updates from, where it is known.
    var bootFrom: String?
    /// Whether the guest's first Android boot had not been seen to complete
    /// when the start under way began (`InstanceFiles.firstBootPending`): an
    /// ordinary start of such a guest is its first Android boot still.
    private(set) var bootStartedUnfinished = false
    /// The preview's plan after Restore; a device reads it from the files.
    var planAfterRestore: StartPlan?

    // App-wide display option, set on the home screen: how densely the guest
    // draws, from one guest pixel to a point to one to each pixel of the
    // screen. The guest's display always follows the window.
    /// What the person chose for the resolution; nil until they do. Until
    /// then it follows the device (`DisplayOptions.defaultScale`: 240 dpi on a
    /// low-memory one, else 320), and once they have the default never
    /// replaces it. A Retina mode an earlier version stored is no choice.
    var chosenScale: GuestDisplayScale?
    /// The resolution the launch states (automation): that run's alone, so it
    /// is not kept and what the person chose stays stored.
    var launchScale: GuestDisplayScale?
    /// What the system holds this application's memory to (`MemoryLimit`),
    /// which the default resolution follows (`DisplayOptions.isLowMemory`);
    /// zero where it sets none.
    var memoryLimitBytes: UInt64 = 0
    /// The native scale of the screen the window is on, as last read.
    var screenNativeScale = 1.0
    /// The size of the display the next start gives the guest, in points: the
    /// window less the session's safe area (`SessionDisplayArea`); on a folding
    /// display the session plan's guest (`SessionPlan`). Nil until Home has
    /// laid out and read it.
    var displayPoints: CGSize?
    /// What this screen offers.
    var resolutionChoices: ResolutionChoices { ResolutionChoices(nativeScale: screenNativeScale) }
    /// The resolution the guest draws at: the launch's, else the person's
    /// choice, else the default, as a choice of this screen (a number that is
    /// none goes to the nearest).
    var resolution: GuestDisplayScale {
        let choices = resolutionChoices
        return launchScale.map(choices.resolve)
            ?? displayOptions.scale(memoryLimitBytes: memoryLimitBytes, choices: choices)
    }
    /// The guest's display as the next start lays it out at the choice at
    /// `index` of `resolutionChoices`; nil until the display's size is known.
    func resolutionLayout(at index: Int) -> GuestDisplayLayout? {
        resolutionLayout(of: resolutionChoices.scale(at: index), points: displayPoints)
    }
    /// The guest's display at `scale` on a display `points` large; nil while
    /// the size is not known.
    func resolutionLayout(of scale: GuestDisplayScale, points: CGSize?) -> GuestDisplayLayout? {
        points.flatMap { GuestDisplayLayout(scale: scale, points: $0, nativeScale: screenNativeScale) }
    }
    /// The index of `resolution` among the choices.
    var resolutionIndex: Int { resolutionChoices.index(nearest: resolution) }
    /// The guest's display as the next start lays it out; nil until the
    /// display's size is known.
    var resolutionLayout: GuestDisplayLayout? { resolutionLayout(at: resolutionIndex) }
    /// A screen and a display the Simulator preview states to show other
    /// devices; nothing in the application does.
    var statedNativeScale: Double?
    var statedDisplayPoints: CGSize?
    var statedMaximumFramesPerSecond: Int?
    var statedDisplayGamutIsP3: Bool?
    /// What the scene reads of the screen the window is on. A caller that
    /// does not read the frame rate or the gamut leaves it as it was.
    func screenDidChange(
        nativeScale: Double, maximumFramesPerSecond: Int? = nil, displayGamutIsP3: Bool? = nil
    ) {
        let scale = statedNativeScale ?? nativeScale
        if screenNativeScale != scale { screenNativeScale = scale }
        if let rate = statedMaximumFramesPerSecond ?? maximumFramesPerSecond,
            screenMaximumFramesPerSecond != rate
        {
            screenMaximumFramesPerSecond = rate
        }
        if let gamut = statedDisplayGamutIsP3 ?? displayGamutIsP3, screenShowsDisplayP3 != gamut {
            screenShowsDisplayP3 = gamut
        }
    }
    /// What Home reads of the window: the display's size as the guest will
    /// get it.
    func displayPointsDidChange(_ points: CGSize) {
        let points = statedDisplayPoints ?? points
        if displayPoints != points { displayPoints = points }
    }
    /// The person's choice of resolution on Home.
    func chooseResolution(_ scale: GuestDisplayScale) {
        chosenScale = scale
    }
    /// What is kept of the display options across launches.
    var displayOptions: DisplayOptions { DisplayOptions(chosenScale: chosenScale) }
    /// The display options to keep; nil where the launch stated the
    /// resolution, so what the person chose stays stored.
    var displayOptionsToKeep: DisplayOptions? { launchScale != nil ? nil : displayOptions }
    /// The host owns the guest's display rotation: in an iPad session the guest
    /// is held at rotation zero and its display follows the scene. The scene's
    /// root sets it (`SessionOrientationPolicy`). Never a saved guest setting.
    var hostDrivesGuestRotation = false
    /// How Android has turned its screen, and which turn the views over its picture draw (`AppModel.androidTurn`).
    /// Only the turn drawn is observed (`shownAndroidTurn`): a finger on one of Andarium's own views counts here and
    /// redraws nothing.
    @ObservationIgnored var turnPresenter = AndroidTurnPresenter()
    /// The turn the views draw, as the presenter has it; written only where it changes.
    var shownAndroidTurn = AndroidTurn.upright
    /// The session's cards, keys and message bar over Android's picture, which are asked where they are.
    let touchCoverViews = TouchCovers()
    /// The guest follows the device's orientation, as iOS reports it: the device
    /// is an iPhone, whose interface stays portrait while the guest turns with
    /// the device, or the launch states it (a Mac test). Where the interface
    /// turns (a folding iPhone's inner display) the host drives the guest
    /// instead. Set once, when the model is made (`AppEntry`).
    var followsDeviceOrientation = false
    /// What the system says of the folding display the scene is on (the iPhone
    /// Duo); nil on every device that reports no hinge, which keeps every
    /// layout it has. The scene's root reads it (`FoldSceneReader`) and the
    /// layout decisions are `AndariumCore`'s (`FoldLayout.swift`).
    var fold: FoldReading?
    /// Where the scene is: `.plain` unless the display folds.
    var foldPose: FoldPose { fold?.pose ?? .plain }
    /// The session's layout on a folding display; nil elsewhere. The guest takes the
    /// area the rule gives it (`guestAreaKind`), and the cover's guest takes its
    /// camera's column only under the whole screen (`EdgesAreaRule`). The cover's keys
    /// are the closed ones of its edge from the start of a run under the whole screen,
    /// and its column only once an exchange has failed (`coverKeysOnTheEdge`).
    var sessionPlan: SessionPlan? {
        fold.flatMap {
            SessionPlan(
                $0, area: planArea, housingCovered: guestAreaKind == .whole, keysOnTheDisplayEdge: coverKeysOnTheEdge)
        }
    }

    /// Whether the cover's keys are on the display's edge whatever the guest takes
    /// (`EdgesAreaRule.coverKeysOnTheEdge`): where the session defers the bottom edge,
    /// as the whole screen needs.
    private var coverKeysOnTheEdge: Bool {
        sessionDefersBottomEdge
            && EdgesAreaRule.coverKeysOnTheEdge(
                option: areaInForce, helper: displayEdges >= 1, outcome: edgesLink.outcome)
    }

    /// The option the folding display's guest takes now, where the session defers
    /// the bottom edge.
    private var planArea: ScreenArea {
        guard sessionDefersBottomEdge else { return .safeArea }
        switch guestAreaKind {
        case .safe: return .safeArea
        case .bottom: return .bottom
        case .whole: return .whole
        }
    }

    /// The layout the folding display will have once Android has been told,
    /// which Home states the guest's size from: option 2's area, the whole cover
    /// with an image that tells Android the camera under option 3, the
    /// safe-area width beside it without.
    var statedSessionPlan: SessionPlan? { statedSessionPlan(for: areaInForce) }

    /// The same under `option`, the option in force.
    private func statedSessionPlan(for option: ScreenArea) -> SessionPlan? {
        fold.flatMap {
            SessionPlan($0, area: sessionDefersBottomEdge ? option : .safeArea, housingCovered: displayEdges >= 1)
        }
    }
    /// Home's "Screen area" as the person chose it, one value for every
    /// display (`ScreenAreaPreference`). What the guest takes from it depends
    /// on the display and the release (`areaInForce`), and only where the
    /// session defers the bottom edge's system gesture
    /// (`sessionDefersBottomEdge`), which a swipe from the bottom reaches the
    /// guest by.
    var screenArea = ScreenAreaPreference.defaultArea
    /// The launch decided the choice for its own run, so what the person
    /// stored stays (`ScreenAreaPreference.launch`).
    var screenAreaDecidedByLaunch = false
    /// The choice to keep, or nil where the launch decided it.
    var screenAreaToKeep: ScreenArea? { screenAreaDecidedByLaunch ? nil : screenArea }
    /// What the display in use has to show of the choices: nil while neither
    /// the window nor the fold has been read, and on a display that is not
    /// offered one.
    var screenAreaDisplay: ScreenAreaDisplay? {
        if let screen { return screen.areaDisplay }
        switch foldPose {
        case .plain: return nil
        case .cover: return .withHousing
        case .upright, .turned: return .withoutHousing
        }
    }
    /// The choice ticked in Home's list for the display in use: the option in
    /// force on a display with a housing, and on one without, the whole screen
    /// for any value that extends the area. Nil where no choice is offered.
    var screenAreaTicked: ScreenArea? {
        screenAreaDisplay.map { screenArea.ticked(on: $0, releaseHasHelper: displayEdges >= 1) }
    }
    /// The option the guest runs with: the stored choice on the display in
    /// use, for the release (`ScreenArea.inForce`). Option 1 until the display
    /// is known.
    var areaInForce: ScreenArea {
        guard let display = screenAreaDisplay else { return .safeArea }
        return screenArea.inForce(on: display, releaseHasHelper: displayEdges >= 1)
    }
    /// Whether a run in this scene defers the bottom edge's system gesture
    /// (`SessionGestureDeferral.defersBottomEdge`), which the scene's root
    /// reads. A swipe from the bottom reaches the guest only then, so only
    /// then does the guest take the strip the home indicator keeps. True until
    /// the root says otherwise.
    var sessionDefersBottomEdge = true
    /// Home's "Screen area", which can only change between runs (Home shows
    /// only while no guest runs). The plan reads the value live, so a change
    /// during a run would resize the guest: the change is not animated, since
    /// an animation would take the guest's display through every size in
    /// between, and each is a resize of Android. The guest is resized once, as
    /// a turn of the display does it; Andarium's own pieces stay where they are
    /// (`SessionPlan.controls`).
    func setScreenArea(_ area: ScreenArea) {
        screenArea = area
    }

    // MARK: The screen area on every device (`GuestEdges`)

    /// What the system says of the scene's window, which the scene's root reads
    /// at every layout (`ScreenSceneReader`); nil before it has.
    var screen: ScreenReading?
    /// The helper's version in the installed release (`SystemInfo.displayEdges`):
    /// 0 for a release that carries none, which is told nothing.
    var displayEdges: Int { system.displayEdges }

    /// Whether Home's Display offers "Screen area": on every device that has a sensor
    /// housing, a home indicator's strip or corners to gain from (a folding
    /// iPhone, an iPhone with a strip, an iPad), whatever the release; a Mac, a
    /// Vision Pro and an iPhone with a home button keep the safe area.
    var offersScreenArea: Bool {
        if foldPose.folds { return true }
        guard let screen else { return false }
        return GuestEdges.isOffered(screen)
    }

    /// What the boot's exchanges with the helper have come to, which the runtime
    /// publishes (`EdgesRuntime`).
    var edgesLink = EdgesLink()
    /// The need the scene had at its last settle (`EdgesRuntime`): what the area goes
    /// by while the readings disagree, if it was for the same kind of display, and
    /// what a probe's reading that moves by a point leaves as it was
    /// (`GuestEdges.need`).
    var lastSettledNeed: EdgesNeed?
    /// The person dismissed the notice that Android was not told what the guest
    /// takes; it shows until then, in the boot it belongs to.
    var edgesNoticeDismissed = false

    /// What this scene needs of the guest's rectangle and of Android under the
    /// option in force, whether or not the release can be told anything; nil
    /// while the readings disagree.
    private var areaNeed: EdgesNeed? { areaNeed(for: areaInForce) }

    /// The same under `option`, the option in force.
    private func areaNeed(for option: ScreenArea) -> EdgesNeed? {
        // Every input is read before the screen is looked at: a watch that starts with no screen
        // (`EdgesRuntime`) then watches the rest too, and a change of any of them reaches it.
        let bottomDeferred = sessionDefersBottomEdge
        _ = screenArea
        let pixelsPerPoint = resolution.resolved(nativeScale: screenNativeScale) ?? 1
        let previous = lastSettledNeed?.layout?.shape
        guard let screen else { return nil }
        return GuestEdges.need(
            for: screen, bottomDeferred: bottomDeferred, area: option, pixelsPerPoint: pixelsPerPoint,
            previous: previous, keyBar: keyBarGivesRoom)
    }

    /// What this scene needs of Android, which the runtime states to it; nil with a
    /// release that carries no helper (nothing is asked of it) and while the
    /// readings disagree.
    var edgesNeed: EdgesNeed? {
        displayEdges >= 1 ? areaNeed : nil
    }

    /// The need the area and the notice go by: what the scene needs now, or while
    /// the readings disagree what it needed at the last settle, if that was for the
    /// same kind of display; none otherwise.
    var needForArea: EdgesNeed? {
        if let need = areaNeed { return need }
        guard let last = lastSettledNeed, let screen,
            last.displayClass == screen.edgesClass(bottomDeferred: sessionDefersBottomEdge, area: areaInForce)
        else { return nil }
        return last
    }

    /// Extend to bottom's rectangle on this scene, whatever the option in force:
    /// the safe area carried down to the bottom edge. A folding display's is its
    /// plan's.
    private var bottomRect: CGRect? {
        if let fold { return SessionPlan(fold, area: .bottom)?.guest }
        guard let screen, screen.fillsScreen else { return nil }
        return GuestEdges.bottomArea(for: screen, bottomDeferred: sessionDefersBottomEdge)
    }

    /// The bottom area is the safe area: in a window the system draws, in Recovery,
    /// and where the display has no strip.
    private var bottomIsSafe: Bool {
        guard sessionDefersBottomEdge, let bottom = bottomRect else { return true }
        if let fold { return bottom.maxY <= fold.sessionSafeArea.maxY + 0.5 }
        guard let safe = screen?.safeArea else { return true }
        return bottom.maxY <= safe.maxY + 0.5
    }

    /// How much of the screen the guest takes now: the option in force, with what
    /// the boot's exchanges have come to (`EdgesAreaRule`).
    var guestAreaKind: EdgesAreaRule.Area {
        EdgesAreaRule.area(
            option: areaInForce, helper: displayEdges >= 1, bottomIsSafe: bottomIsSafe, outcome: edgesLink.outcome,
            covered: edgesLink.covered(needForArea?.payload))
    }

    /// The rectangle the guest's display takes, in the window's coordinates, where
    /// it is not the scene's own layout: on a folding display the plan's guest,
    /// elsewhere the area the rule gives (the safe area carried down to the bottom
    /// edge, or the whole window). Nil keeps today's layout, the guest in the
    /// scene's safe area.
    var guestArea: CGRect? {
        if let plan = sessionPlan { return plan.guest }
        let area = guestAreaBeforeKeyBar
        // The key bar's room comes off whichever area the rule gave, the safe area
        // included, which the scene's layout then no longer places by itself.
        guard keyBarGivesRoom, let screen else { return area }
        return KeyBar.guest(area ?? screen.safeArea, safeArea: screen.safeArea, pad: screen.device == .pad)
    }

    /// Android's picture along the glass's height, which is the person's width while Android is sideways, where it is
    /// not the safe area: the side its prompt leaves free is the glass's top in both turns.
    var sidewaysPictureSpan: PictureSpan? {
        guard sessionPlan == nil, let screen, let area = guestArea else { return nil }
        return PictureSpan(length: area.height, past: screen.safeArea.minY - area.minY)
    }

    private var guestAreaBeforeKeyBar: CGRect? {
        guard let screen, screen.fillsScreen else { return nil }
        switch guestAreaKind {
        case .safe: return nil
        case .bottom: return bottomRect
        case .whole: return needForArea?.layout?.guest
        }
    }

    /// How far above its ordinary place (the safe area's top edge and the margin) the
    /// statistics capsule and the notices below it hang in a session that is not on a
    /// folding display: while the guest has the whole screen, they hang below the sensor
    /// housing Android was told (`HudPlacement`, `WholeScreenLayout.hud`); 0 otherwise. A
    /// folding display's plan places them itself (`SessionPlan.hud`).
    var hudLift: CGFloat {
        guard sessionPlan == nil, guestAreaKind == .whole, let screen, screen.fillsScreen,
            let layout = needForArea?.layout
        else { return 0 }
        return layout.hudLift
    }

    /// The session says that Android was not told what the guest takes, in the words
    /// of the option in force, unless the person dismissed it.
    var edgesNoticeKind: EdgesNotice.Kind? {
        EdgesAreaRule.notice(
            option: areaInForce, helper: displayEdges >= 1, outcome: edgesLink.outcome, area: guestAreaKind,
            dismissed: edgesNoticeDismissed)
    }

    var edgesNoticeShowing: Bool { edgesNoticeKind != nil }

    /// Says that iOS keeps a connected controller's Guide button (`GamepadGuideButtonNotice`), made by the runtime
    /// once a controller shows. Nil before iOS 27, which leaves the button to the application.
    var guideButtonNotice: GamepadGuideButtonNotice?

    var guideButtonNoticeShowing: Bool { guideButtonNotice?.isShowing == true }

    func dismissEdgesNotice() {
        edgesNoticeDismissed = true
    }

    /// A run begins: nothing of an earlier one stands, and the person's dismissal
    /// of the notice was for that run. `told` is the shape the start tells Android at
    /// its boot (`edgesToldAtBoot`): the link holds it from the start, so the guest
    /// takes the area it gives from its first frame (`EdgesAreaRule`).
    func edgesRunBegan(told: EdgesPayload? = nil) {
        edgesLink = EdgesLink()
        lastSettledNeed = nil
        edgesNoticeDismissed = false
        if let told { edgesLink.startTold(told) }
    }

    // MARK: The screen's shape at boot

    /// Whether the installed release takes the screen's shape at boot: its manifest
    /// names `edges` among the boot options (`ReleaseBootOptions.edges`), so that the
    /// framework reads the kernel argument that carries it. A release that does not
    /// is told nothing at boot, and the exchange after boot is its only way.
    var releaseTakesEdgesAtBoot = false
    /// The boot under way was told Android's shape (`edgesToldAtBoot`, and the runtime's launch and restarts, which
    /// say what they told). It is the one the guest's first layout and the runtime's boot request are both made from,
    /// so it is decided as the start is accepted.
    var edgesBootToldAtStart = false
    /// A boot that told Android its shape has not reached Android's completion: the file is there from just before the
    /// guest runs until the boot completes, or the guest is erased. The next start that would tell a shape finds it
    /// and tells none, once, so that a value the guest cannot boot with does not keep it from booting, whatever ended
    /// the boot (a crash that needed a relaunch, the person's stop, a power-off). Nil where nothing keeps it.
    var edgesBootMarker: PauseMarker?

    /// The shape a start in `mode` tells Android at its boot, nil where it tells
    /// none: a release that does not take it, a recovery start, a release with no
    /// helper, a scene that needs nothing told or whose readings disagree, a window,
    /// and the start after a boot that did not reach Android's completion
    /// (`edgesBootMarker`). The value is
    /// `EdgesBootValue`, made at the launch from this shape and the guest display's
    /// size, which the guest's framework applies only where it is its display's own.
    func edgesToldAtBoot(for mode: StartMode) -> EdgesPayload? {
        guard releaseTakesEdgesAtBoot, mode == .normal, displayEdges >= 1, let need = edgesNeed,
            need.layout != nil, need.payload.body != nil
        else { return nil }
        // A window keeps the safe rectangle the system draws, and takes its corners after boot.
        if let screen, !screen.fillsScreen { return nil }
        if edgesBootMarker?.consume() == true {
            print(
                "Andarium: the last start told Android the screen's shape at boot and ended before Android was up: this start tells none"
            )
            return nil
        }
        return need.payload
    }

    /// The guest was erased: nothing of the boots before it stands.
    func edgesGuestErased() {
        edgesBootToldAtStart = false
        edgesBootMarker?.disarm()
    }

    /// How long a start that no person asked for waits for the scene's first reading before it starts as it is
    /// (`awaitSceneReading`).
    var sceneReadingBound = Duration.milliseconds(500)
    /// How long, in all, it waits where the reading is of a folding iPhone whose hinge has not reported
    /// (`FoldReportWait`).
    var hingeReportBound = FoldReportWait.bound

    /// Whether a start in `mode` would tell Android nothing at boot only because the scene has not been read yet: the
    /// release takes the shape, the host is offered one, and the readings that need is made from are not here. A
    /// folding iPhone's reading is not complete before its hinge has reported: without it the pose is plain, and the
    /// shape made from it is not the one the display's pose needs.
    func edgesBootAwaitsScene(for mode: StartMode) -> Bool {
        guard releaseTakesEdgesAtBoot, mode == .normal, displayEdges >= 1, screenArea != .safeArea else { return false }
        if FoldReportWait.awaitsHinge(screen) { return true }
        guard edgesNeed == nil else { return false }
        guard let screen else { return true }
        return GuestEdges.isOffered(screen)
    }

    /// A start at launch (the automated one, a request to open an Android app) comes before the scene's first layout,
    /// which brings the reading the shape is made from. It waits for the reading, within `sceneReadingBound`: with it
    /// the start tells Android the shape at its boot, and without it the start is today's (nothing is told, the
    /// exchange after boot is the only way) and nothing records a shape as told. On a folding iPhone it waits for the
    /// hinge's first report and for a settled reading with it, within `hingeReportBound` in all; without them the
    /// start is made from the reading it has. A person's tap on Home is after the first layout, and a release, a
    /// host or a mode that is told nothing waits for nothing.
    func awaitSceneReading(for mode: StartMode) async {
        guard edgesBootAwaitsScene(for: mode) else { return }
        let began = ContinuousClock.now
        // One bound serves the whole wait: once it has seen a folding phone without its hinge it stays the hinge's,
        // so that a hinge that reports late, with a reading that has not settled, is still waited for.
        var bound = sceneReadingBound
        while edgesBootAwaitsScene(for: mode), !Task.isCancelled {
            let waited = ContinuousClock.now - began
            if FoldReportWait.awaitsHinge(screen) { bound = max(bound, hingeReportBound) }
            if waited >= bound {
                if FoldReportWait.awaitsHinge(screen) {
                    print(
                        "Andarium: the hinge did not report within \(Self.milliseconds(waited)) ms: this start is made from the scene as it is"
                    )
                } else {
                    print(
                        "Andarium: the scene was not read within \(Self.milliseconds(waited)) ms: this start tells Android nothing at boot"
                    )
                }
                return
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard !Task.isCancelled else { return }
        print("Andarium: the scene was read \(Self.milliseconds(ContinuousClock.now - began)) ms into the start")
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        Int(duration.components.seconds * 1000 + duration.components.attoseconds / 1_000_000_000_000_000)
    }

    /// Starts as `start(_:)` does, once the scene has been read or the wait for it is over. What the launch checked
    /// before the wait is checked again: an alert that came up meanwhile is not started over.
    func startAfterSceneReading(_ mode: StartMode) async {
        await awaitSceneReading(for: mode)
        guard alert == nil else { return }
        start(mode)
    }

    /// What this launch tells Android of the screen's shape at boot, for a guest display of
    /// `width` by `height` pixels: the shape the start decided, where the scene still needs
    /// it and lays the guest out at that size, with the text of the kernel argument. Nil
    /// otherwise: a launch whose display is another size than the layout's, or whose scene
    /// changed since the start, tells nothing, and the guest starts as it does without it.
    func edgesBootTelling(width: Int, height: Int) -> (payload: EdgesPayload, value: String)? {
        guard edgesLink.outcome == .boot, let held = edgesLink.held, let need = edgesNeed, need.payload == held,
            let layout = need.layout,
            let expected = GuestDisplayLayout(
                scale: resolution, points: layout.guest.size, nativeScale: screenNativeScale),
            expected.width == width, expected.height == height,
            let value = EdgesBootValue.value(for: held, width: width, height: height)
        else { return nil }
        return (held, value)
    }

    /// The Simulator preview plays a failure: it has no helper to fail.
    func previewEdgesNotice() {
        var link = EdgesLink()
        link.guestStarted()
        if let ticket = link.androidIsUp(.off) { link.finished(ticket, .unreachable, need: nil) }
        edgesLink = link
        edgesNoticeDismissed = false
    }

    /// The size Home states for the guest's display where the next start
    /// gives the guest more than the scene's safe area; nil keeps the scene's.
    var statedGuestSize: CGSize? { statedGuestSize(for: areaInForce) }

    private func statedGuestSize(for option: ScreenArea) -> CGSize? {
        if let plan = statedSessionPlan(for: option) { return plan.guest.size }
        guard let screen, screen.fillsScreen, let layout = areaNeed(for: option)?.layout else { return nil }
        return layout.guest.size
    }

    /// The size, in points, of the display the next start would give the guest
    /// with `choice` as "Screen area": what Home states now (`displayPoints`)
    /// where `choice` changes nothing or the preview states the size.
    func displayPoints(for choice: ScreenArea) -> CGSize? {
        guard statedDisplayPoints == nil, let display = screenAreaDisplay else { return displayPoints }
        let option = choice.inForce(on: display, releaseHasHelper: displayEdges >= 1)
        guard option != areaInForce else { return displayPoints }
        if let size = statedGuestSize(for: option) { return size }
        // Option 1 on a display that does not fold, which nothing states: the session's safe area.
        if option == .safeArea, let screen, screen.fillsScreen { return sizeLessKeyBar(screen.safeArea.size) }
        return displayPoints
    }

    var sessionPreset = SessionPreset()
    var session = SessionState() {
        // The new session shows no figures: the next reading is published
        // whatever it draws. The old one's reader ends, and with it the work it began.
        didSet {
            statisticsGate.reset()
            if oldValue !== session { oldValue.reader.end() }
            updateOutputMix()
        }
    }
    /// The release notes: Info's history and the ribbon above Start after an
    /// update.
    var whatsNew = WhatsNewModel()
    /// The notice that a newer version of Andarium exists, in a build that
    /// has an address for its updates and a launch that is the person's own;
    /// nil elsewhere, where Home and Info show nothing of it.
    var appUpdate: UpdateNotice?
    /// The launch decided whether the statistics show (automation, see
    /// `StatsPreference.launch`): the value belongs to that run and is not kept.
    var statsDecidedByLaunch = false
    /// What is kept of Settings' "Show on screen" across launches
    /// (`StatsPreference`); nil where the launch decided it.
    var showStatsToKeep: Bool? { statsDecidedByLaunch ? nil : session.showStats }
    // AOT: Android's system libraries run from the code translated from them
    // ahead of time, at every start, in a build that carries the translated-code
    // framework. There is no switch.
    /// This build carries the translated-code framework (what Acknowledgements
    /// reads, `Acknowledgements.carries`).
    var translatedLibrariesAvailable = false
    /// An automation launch keeps the libraries out of its starts
    /// (`ANDARIUM_AOT=0`, `TranslatedLibrariesLaunch`); nothing else does.
    var translatedLibrariesKeptOut = false
    /// What a start does about the translated libraries, for the runtime's boot
    /// request and the start record. Both engines use them, so the engine the
    /// start runs on is no part of it.
    func translatedLibrariesStart() -> TranslatedLibrariesStart {
        TranslatedLibrariesStart(buildCarries: translatedLibrariesAvailable, keptOut: translatedLibrariesKeptOut)
    }
    // JIT (Home's JIT row): the guest runs on the JIT engine when a debugger
    // the person attached (StikDebug) has prepared the executable memory. It
    // turns on by itself: there is no switch, and Home says where it stands.
    // The preparation and the call to StikDebug are GuestHostCore's
    // `JitCoordinator`, which this model hosts (`JitCoordinatorHost`) and
    // forwards to.
    let jitCoordinator = JitCoordinator(
        status: JitStatus(available: false), logPrefix: "Andarium", engineName: "gadget",
        fallbackLine: { $0.fallbackLogWhenNotUsed })
    /// What Home says about the JIT, and what the process has done about it.
    /// `jitStatus` adds the guest as it is now.
    var jit: JitStatus {
        get { jitCoordinator.status }
        set { jitCoordinator.status = newValue }
    }
    /// This build on this device can run the guest on the JIT engine: a build
    /// on an iPhone or an iPad (`JitStatus.available(simulator:host:)`). The
    /// Simulator and the preview offer it only as a mock.
    var jitAvailable: Bool {
        get { jit.available }
        set { jit.available = newValue }
    }
    /// What the launch says about the engine (`JitLaunchPolicy`).
    var jitPolicy: JitLaunchPolicy {
        get { jit.policy }
        set { jit.policy = newValue }
    }
    /// The debugger is preparing the executable memory for a start, which the
    /// boot screen says while it takes the seconds it takes.
    var preparingJit: Bool {
        get { jitCoordinator.preparingJit }
        set { jitCoordinator.preparingJit = newValue }
    }
    /// Where a start's line about the JIT goes (the console); a test records it.
    var jitLog: (String) -> Void {
        get { jitCoordinator.log }
        set { jitCoordinator.log = newValue }
    }
    /// Whether the preview, which has no runtime, plays prepared memory that
    /// holds the guest.
    var previewJitFits: Bool {
        get { jitCoordinator.previewJitFits }
        set { jitCoordinator.previewJitFits = newValue }
    }
    // The call to StikDebug (Home's "Turn on JIT"): the application opens it
    // with the bundle identifier of the application the process is (the host's,
    // where another application hosts it) and the process identifier, and
    // waits a bounded time for a debugger to attach, on Home only. The existing
    // check then prepares the memory as for a debugger the person attached.
    /// How the call reaches StikDebug; nil where nothing can (the preview, the
    /// Simulator, a build without the JIT).
    var stikDebug: StikDebugLink? {
        get { jitCoordinator.stikDebug }
        set { jitCoordinator.stikDebug = newValue }
    }
    /// StikDebug can be opened, as read when the attachment is (`refreshJit`);
    /// the preview plays it.
    var stikDebugOpenable: Bool {
        get { jitCoordinator.stikDebugOpenable }
        set { jitCoordinator.stikDebugOpenable = newValue }
    }
    /// The clock the wait counts its limit by, in seconds, and what it sleeps
    /// with between two reads; a test replaces both.
    var jitWaitClock: @MainActor () -> TimeInterval {
        get { jitCoordinator.waitClock }
        set { jitCoordinator.waitClock = newValue }
    }
    var jitWaitSleep: @MainActor (Duration) async -> Void {
        get { jitCoordinator.waitSleep }
        set { jitCoordinator.waitSleep = newValue }
    }
    /// Home offers "Turn on JIT" (`JitStatus.offersTurnOn`).
    var jitTurnOnOffered: Bool { jitCoordinator.turnOnOffered }
    /// What Home says now: the process's status with the guest as it is and
    /// whether the memory that was prepared holds it.
    var jitStatus: JitStatus { jitCoordinator.currentStatus }
    /// The engine the running guest's start decided on: the one its start
    /// record names and the runtime was told. It is what this run runs on,
    /// kept for the run and cleared when it ends; Home's status (`jitStatus`)
    /// is for the next start and changes while the guest runs, as when a
    /// debugger attaches. Android's own Restart boots in place inside the same
    /// start and keeps it. nil while no run has launched the runtime.
    private(set) var runEngine: StartEngine?
    /// Whether the running guest is on the JIT, for the views that say so
    /// (`JitRunMark`): nil where this build on this host has no JIT
    /// (`jitAvailable`) and while no run has launched, which draws and speaks
    /// nothing. It is kept with the engine, once at the start, and is not
    /// computed from `jitAvailable`: that is read through Home's status, which
    /// is written while the guest runs (a debugger attaching, the app coming
    /// back to the front), and the views that say the engine must not redraw
    /// for it.
    private(set) var runOnJit: Bool?
    /// The start launched the runtime on `engine`, once, as it writes its start
    /// record.
    func runStarted(on engine: StartEngine) {
        runEngine = engine
        runOnJit = jitAvailable ? engine == .jit : nil
    }
    #if !NO_JIT
    /// Whether this process runs in its own installation or inside another
    /// application, and the name that application shows for itself; Home's
    /// status words the steps that send the person to StikDebug by it
    /// (`JitStatus.State.look(hosting:)`). The application reads it once at
    /// launch (`HostedRun`); the preview and a test state it.
    var jitHosting = JitHosting.installed
    /// The row's look for that state, where a runtime that cannot prepare
    /// JIT memory says so (it has nothing to be mended by). A hosted run's
    /// words for the off state start at the button "Turn on JIT", so they are
    /// used only where Home offers it (`jitTurnOnOffered`); where it does not
    /// (a launch that keeps the gadgets, a build that counts no attached
    /// debugger) the state reads as an ordinary install's does, and no
    /// sentence names a button that is not there. The steps of the needs-reopen
    /// and failed states keep their hosted words wherever they are drawn.
    var jitLook: JitStatusLook {
        let state = jitStatus.state
        if state == .failed && jitCoordinator.preparationUnsupported { return .unsupported }
        let hosting = state == .off && !jitTurnOnOffered ? JitHosting.installed : jitHosting
        return state.look(hosting: hosting)
    }
    #endif
    /// Reads whether a debugger that serves the request is attached now. The
    /// preview and a test without a driver play one through `jit` itself.
    func refreshJit() { jitCoordinator.refresh() }
    /// The person taps "Turn on JIT" (`JitCoordinator.turnOn`).
    func turnOnJit() { jitCoordinator.turnOn() }
    #if DEBUG
    /// Waits for the poll of the wait, if still under way; a call that the
    /// system has not answered is not waited for.
    func waitForStikDebugCall() async {
        await jitCoordinator.waitForStikDebugCall()
    }
    #endif
    /// Asks the debugger attached to Andarium for what the JIT needs
    /// (`JitCoordinator.prepareIfAttached`). It is called when Andarium opens,
    /// when it becomes the active application with Home showing, when Home's
    /// row appears, and at a start; never for Home while the guest runs.
    func prepareJitIfAttached(standard: JitShape? = nil, replacingGuest: Bool = false) {
        jitCoordinator.prepareIfAttached(standard: standard, replacingGuest: replacingGuest)
    }
    /// Waits for the request to the debugger, if it is still under way.
    func waitForJit() async {
        await jitCoordinator.waitForJit()
    }
    /// A start's JIT decision for a guest of `shape` (`JitCoordinator.
    /// decideStartAsking`): `.jit`, a start without it that says why and how
    /// the choice was made, or `.stopped`. A person who turned JIT on is
    /// asked before the start goes without it, on the boot screen.
    func decideStartOnJit(
        _ shape: JitShape, isCurrent: @MainActor () -> Bool, present: @MainActor (JitQuestion) -> Void
    ) async -> JitCoordinator.AskingStartResult {
        await jitCoordinator.decideStartAsking(shape, isCurrent: isCurrent, present: present)
    }
    /// How the last run ended, for the screen that says so.
    var runEnd = RunEnd(result: 0)
    var runUptimeSeconds: Int?
    /// Where Resize opens; nil opens at the current capacity.
    var resizePreset: Int?
    /// Holds the boot screen at one stage instead of animating (screenshots).
    var frozenBootStage: Int?
    /// Seconds the boot screen shows when it is held.
    var frozenElapsed = 9

    /// The launch's automation work (create, erase, start) has run; a scene
    /// that connects to this model again does not repeat it.
    var launchApplied = false

    /// The runtime and storage behind the screens; nil plays mock data.
    var driver: (any RuntimeDriver)? {
        didSet { reportNetworkDenial() }
    }
    /// The guest's data snapshots behind the screens: the runtime's, or the
    /// preview's seeded ones (`SnapshotDriver`).
    var snapshotDriver: (any SnapshotDriver)? {
        didSet {
            snapshotDriver?.activityChanged = { [weak self] in self?.snapshotActivity = $0 }
            snapshotActivity = snapshotDriver?.activity ?? SnapshotActivity()
        }
    }
    /// What the snapshot driver is doing, which it sets around each
    /// operation: the controls of a screen follow `snapshotGate`.
    var snapshotActivity = SnapshotActivity() {
        didSet {
            snapshots.activityChanged(from: oldValue, to: snapshotActivity)
            // A request to open an Android app that waited for it goes on.
            if oldValue.holdsGuestFiles, !snapshotActivity.holdsGuestFiles { androidAppsSnapshotOperationEnded() }
        }
    }
    /// What the snapshot screens show and do (`SnapshotsModel`).
    let snapshots = SnapshotsModel()
    /// What the Profiles sheet adds to that (`ProfilesModel`).
    let profiles = ProfilesModel()
    /// Android's apps, the cache of them and the request to open one
    /// (`AppModel+AndroidApps.swift`).
    let androidApps = AndroidAppsState()
    /// Home's notice after a snapshot was restored, until the guest starts or
    /// the person puts it away.
    var restoredSnapshot: RestoredSnapshotNotice? {
        // The data is what the snapshot held: the apps may differ from the cache's list.
        didSet { if restoredSnapshot != nil { androidApps.invalidated() } }
    }
    /// A long task the screens wait for.
    var busy: BusyState? {
        didSet {
            if busy != nil { displayCovered() }
            if busy == nil { busyOverSheet = false }
        }
    }
    /// A sheet that stands over the screens draws the overlay of the task under
    /// way itself, and the screens do not: set for the task a sheet starts,
    /// and cleared with it.
    var busyOverSheet = false
    #if FEEDBACK_MAIL
    /// What Send feedback asks of the system (`SendFeedbackServices`); a test
    /// or the Simulator preview replaces it.
    @ObservationIgnored var feedbackServices = SendFeedbackServices()
    /// The Send feedback sheet is open, over Home or over the session's Settings.
    var feedbackSheetOpen = false {
        didSet { if !oldValue, feedbackSheetOpen, refusesSheets { feedbackSheetOpen = false } }
    }
    /// The Send feedback sheet the boot screen's notice opened is open. The
    /// root presents it, so it stays up, with what the person typed, when the
    /// boot ends or the run does.
    var feedbackFromBoot = false {
        didSet { if !oldValue, feedbackFromBoot, refusesSheets { feedbackFromBoot = false } }
    }
    #endif
    #if FOLLOW_X
    /// The handle Follow developer on X opens, from Info.plist, which only a
    /// build that names one has; a test replaces it.
    @ObservationIgnored var followXHandle: () -> String? = { FollowXProfile.handle }
    #endif
    /// The update's Restore is under way (waiting for a snapshot operation, or running).
    private var restoringUpdate = false
    /// The sender of the last text message, kept until the virtual machine
    /// is erased. Each virtual machine keeps its own.
    @ObservationIgnored var smsSender = GuestSms.SenderMemory()
    /// The virtual machines of this install and the choice for the next start;
    /// nil where there is no switcher (a harness's launch, a preview).
    var machines: VirtualMachineSwitcher?
    /// Says what a text message came to aloud, for VoiceOver, and tells whether
    /// the announcement was spoken to its end; a test collects the words and
    /// reports the end itself.
    @ObservationIgnored var textMessageAnnouncer:
        @MainActor (String, @escaping @MainActor @Sendable (Bool) -> Void) -> Void = {
            VoiceOver.announce($0, finished: $1)
        }
    /// VoiceOver runs. A line counts as told only when VoiceOver has said it.
    @ObservationIgnored var textMessageVoiceOver: @MainActor () -> Bool = { UIAccessibility.isVoiceOverRunning }
    /// The scene is active: a line counts as told only while it is (the bar reports it).
    @ObservationIgnored var textMessageSceneActive = true
    /// The notice of a model with no guest (the preview): it lives in memory.
    @ObservationIgnored let previewTextMessageNotice = TextMessageNotice(
        directory: URL(fileURLWithPath: "/"), files: MemoryNoticeFiles())
    /// Waits for Settings to go before the bar comes up over Android; a test
    /// paces it by hand.
    @ObservationIgnored var textMessageSleep: @MainActor (Duration) async -> Void = { duration in
        try? await Task.sleep(for: duration)
    }
    /// The guest is paused because the device is nearly out of space; the
    /// screen over the session asks what to do.
    var spacePause: SpacePause? {
        // The pause for space that held a request to open an Android app is over.
        didSet {
            if spacePause != nil { displayCovered() }
            if oldValue != nil, spacePause == nil { androidAppsHoldEnded(.space) }
            if oldValue == nil, spacePause != nil { androidAppsSpacePaused() }
        }
    }
    /// The screens' alert; the root offers it until it shows (`RootAlert`).
    /// One set while another is unanswered follows it, the same words only
    /// once; nil drops them all.
    var alert: AppAlert? {
        get { alerts.first }
        set {
            guard let newValue else {
                alerts = []
                return alertsAnswered()
            }
            guard !alerts.contains(where: { $0.title == newValue.title && $0.message == newValue.message }) else {
                return
            }
            alerts.append(newValue)
            displayCovered()
            if alerts.count == 1, !alertWaits { closeSheets() }
        }
    }
    private var alerts: [AppAlert] = []
    /// The answer to `alert`: only the one that was on screen goes.
    func answerAlert(_ id: AppAlert.ID) {
        guard alerts.first?.id == id else { return }
        alerts.removeFirst()
        if alerts.isEmpty { alertsAnswered() }
    }
    /// The root does not offer the alert yet: it waits behind what `alertWaits` names, and behind a sentence of the run
    /// that VoiceOver is still speaking, whose end its own title would cut.
    var alertOfferWaits: Bool { alertWaits || session.reader.runStartAnnouncing }
    /// The alert is not offered yet, and closes nothing: a Send feedback sheet
    /// is open, with a draft and perhaps something of its own over it, or the
    /// share sheet of a bug report, whose closing deletes the report.
    var alertWaits: Bool {
        #if FEEDBACK_MAIL
        if feedbackSheetOpen || feedbackFromBoot { return true }
        #endif
        return shareSheetUp && !shareCameOverAlert
    }
    /// What a Files picker's failure says, over Settings (`documentPickerFailed`).
    var documentPickerProblem: AppAlert?
    /// Settings' Install APK asks whether to install an app Android refused for
    /// the version it was built for; the screens' alert shows it while the
    /// install waits behind the overlay (`LegacyInstallFlow`).
    var legacyInstallQuestion: LegacyInstallQuestion? {
        didSet { if legacyInstallQuestion != nil { closeSheets() } }
    }
    @ObservationIgnored private var legacyInstallAnswer: CheckedContinuation<Bool?, Never>?
    /// Which attempt of an install the overlay listens to: what an attempt that is over reports
    /// late (the guest's last words arrive on the main actor after the attempt has thrown) is
    /// dropped, so it cannot write over the question's or the retry's overlay.
    @ObservationIgnored private var installAttemptTag = 0
    /// How far the current boot has got, from the guest's console.
    var bootTracker = BootTracker()
    /// When the start under way began and whether the boot screen says it is
    /// slow (`SlowStart`).
    var slowStart = SlowStart()
    /// The notice's Stop asked first (`askToStop`): the dialog is up.
    var confirmingStop = false {
        didSet { if confirmingStop { closeSheets() } }
    }
    /// The question the boot screen asks while a start waits at the JIT
    /// decision: the start's own, which the screen answers (`JitQuestion`).
    /// nil when no start asks.
    var jitQuestion: JitQuestion?
    /// What a start changed of the guest's root choices, to give back when
    /// the start ends before the runtime ran (`RunEnd.beforeRuntime`): the
    /// state as the start's own action found it. A root action sets
    /// `rootActionCapture` before it writes, and the start it makes takes it;
    /// a start that does not begin drops it.
    @ObservationIgnored private(set) var rootBeforeStart: RootState?
    /// `rootBeforeStart` as it was when the runtime took the run, kept for a runtime that cannot prepare what the
    /// guest runs from (`runEnded`).
    @ObservationIgnored private var rootBeforeRun: RootState?
    @ObservationIgnored var rootActionCapture: RootState?
    /// While a start waits at the JIT decision (the question can stay up for
    /// as long as the person leaves it), the guest is saved with these root
    /// choices, the ones the start's own action found: a process that ends
    /// there leaves the card that offered the answer, as a Stop at the
    /// question does. nil when the file holds what the start decided.
    @ObservationIgnored private var rootHeldForJitDecision: RootState?
    /// Home brings its JIT row into view and moves VoiceOver's focus to it
    /// once it shows: set when the person stopped a start at the question
    /// (`stopJitQuestion`), cleared when the focus has moved.
    var jitRowFocusPending = false
    #if ANDARIUM_PREVIEW
    /// The preview's stand-in for the runtime's part of a start (no driver):
    /// the boot screen waits for it before its steps play, and plays none when
    /// it says the start ended.
    @ObservationIgnored var previewBootGate: (@MainActor (BootKind) async -> Bool)?
    #endif
    /// How long Recovery reboot or power-off waits for a restart or stop event
    /// once ADB accepts or drops the command.
    @ObservationIgnored var recoveryControlWaitLimit: Duration = .seconds(15)
    @ObservationIgnored var recoveryDropWaitLimit: Duration = .seconds(5)
    /// The preview's frozen boot screen shows the start's own clock, which runs.
    @ObservationIgnored var previewClockRuns = false
    #if ANDARIUM_PREVIEW
    /// The Simulator preview plays Set Up's refusal over files that are
    /// already there (`SetUpRefusal`), as a driver's Create would report it.
    @ObservationIgnored var previewSetUpRefusal: SetUpRefusal?
    #endif
    /// What tells the runtime's session record of the boot under way from any
    /// other (`BootRecordBinding`): made as a start begins, and counted on at
    /// each restart of the guest in place. nil before the first start.
    @ObservationIgnored var bootRecord: BootRecordBinding?
    @ObservationIgnored var startTimeline: StartTimeline?
    /// The time the boot screen counts a start by, in seconds: a monotonic
    /// reading that does not run while the guest is held (a background span, a
    /// pause for space). A runtime supplies its pause-aware clock; a test
    /// replaces it. The default stands still while the device sleeps, as the
    /// system uptime it replaces did (`MonotonicClock`).
    @ObservationIgnored var clock: () -> TimeInterval = { MonotonicClock.suspendingSeconds() }
    /// The guest's disk is being written before the run can begin.
    var preparingDisk = false
    var diskProgress: Double?
    /// The device has haptics (a Taptic Engine) for the guest's vibrator to
    /// play on. The runtime states it; an iPad, a Mac and the Simulator have
    /// none, and Capabilities then has no Haptics row.
    var hapticsAvailable = false
    /// The Android release this copy carries holds root (`RootRelease`): Home
    /// shows the Root section only then, and a start boots Magisk only then.
    /// The device application reads it from the staged release; nothing else
    /// sets it.
    var rootAvailable = false
    /// The alert that asks before root is turned on is up (`Model+Root.swift`).
    var rootWarningShowing = false
    /// Face ID in Android: the switch, a request of Android's sensor on screen
    /// and what a failed scan says (`FaceID.swift`).
    var faceID = FaceIDState() {
        didSet {
            // The request is what the device's keys and buttons, and Android's turn, answer to.
            if faceID.request != oldValue.request { faceIDRequestDidChange?() }
        }
    }
    /// The device application's: a request appeared, changed its stage or went.
    @ObservationIgnored var faceIDRequestDidChange: (@MainActor () -> Void)?
    @ObservationIgnored var faceIDRequestNumber = 0
    /// What the link to Android's sensor did last, for a bug report.
    @ObservationIgnored var faceIDReport = BiometricReport()
    @ObservationIgnored var faceIDFailureExpiry: Task<Void, Never>?
    /// What asks iOS when the person taps; a preview gives its own.
    @ObservationIgnored var faceIDChecker: any FaceIDChecking = SystemFaceIDCheck()
    /// What the device has and whether the switch can be turned on, which only the device
    /// application gives (`refreshFaceIDAvailability`).
    @ObservationIgnored var faceIDAvailabilityReader: (@MainActor () -> (HostBiometry?, FaceIDAvailability))?
    /// The release this copy carries turns the host's safe-mode argument into
    /// Android's safe mode (`ReleaseBootOptions`): Home offers "Start in safe
    /// mode" only then. The device application reads it from the staged
    /// release; nothing else sets it.
    var rootSafeModeAvailable = false
    /// The release this copy carries names the clipboard
    /// (`ReleaseBootOptions.clipboard`): only then has a run the bridge, and
    /// Home a Clipboard row. The device application reads it from the staged
    /// release; a preview screen sets it.
    var clipboardOffered = false
    /// `ClipboardFeature`'s two values, which tests state otherwise.
    var clipboardSyncOffered = ClipboardFeature.automaticSyncOffered
    var clipboardCopiesWithoutSync = ClipboardFeature.androidCopiesWithoutSync
    /// What the last read showed of iOS's setting for reading what other apps copied, whether iOS has ever asked,
    /// whether a Deny turned the switch off, whether the person was guided or told since the switch was turned on,
    /// and the pasteboard's change count after the application last wrote to it (`ClipboardAccessPreference` keeps
    /// all five for the install). While stopped the Clipboard switch shows off, and a run that starts sends and
    /// takes nothing.
    var clipboardAccess = ClipboardAccessPreference.State.unknown
    var clipboardIOSHasAsked = false
    var clipboardStopped = false
    var clipboardGuideOver = false
    var clipboardOwnWrite: Int?
    /// The guided setup of the reads since the switch was turned on (`Model+Clipboard.swift`), for a sheet to show.
    var clipboardSetup = ClipboardSetup()
    /// The device's side of it. The device application has one (`ClipboardTurnOn`); a preview or a test without one
    /// guides nobody.
    @ObservationIgnored var clipboardDevice: (any ClipboardSetupDevice)?
    /// The setup's last step under way, so that a test can wait for it.
    @ObservationIgnored var clipboardSetupTask: Task<Void, Never>?
    /// The address of the setup's Copy page while its sheet is to show it, and the wait for that page's first load.
    var clipboardCopyPageURL: URL?
    @ObservationIgnored var clipboardCopyPageWait: Task<Void, Never>?
    @ObservationIgnored var clipboardCopyPageFailed = false
    @ObservationIgnored var clipboardCopyPageSleep: @MainActor (Duration) async -> Void = { duration in
        try? await Task.sleep(for: duration)
    }
    /// The notice over the session that leads to the Settings for reading copied text (`ClipboardNotice.swift`), or
    /// nil.
    var clipboardSettingsNotice: ClipboardSettingsNotice?
    /// The run's clipboard reads on when the application is next in front: the notice's Open Settings.
    @ObservationIgnored var clipboardResumesReads: (@MainActor () -> Void)?
    /// The run's clipboard, for the Paste control on the offer's card: set while
    /// a run has the capability (a release that offers the clipboard), and nil
    /// otherwise.
    var clipboardPaste: (any ClipboardPasting)?
    /// The alert that asks before a safe start is up (`Model+Root.swift`).
    var rootSafeStartAlertShowing = false
    /// The boot of `bootRun` that the person started in safe mode: Android's
    /// safe mode would not open the Magisk app, so its step waits for the next
    /// boot (`runRootAppStep`). A restart moves `bootRun` and ends it.
    @ObservationIgnored
    var safeBootRun: Int?
    /// This process's last start was a safe one, for the bug report.
    @ObservationIgnored
    var lastStartWasSafe = false
    /// The boot screen's Magisk app step is under way: Android has booted with
    /// root and the app is being put in the guest (`runRootAppStep`). The
    /// screen adds its fifth step only while this is set.
    var rootAppInstalling = false
    /// Counts the starts, restarts and run ends of the guest: a Magisk app
    /// step belongs to the boot it began in and changes nothing of Home or
    /// the boot screen once this number has moved (`runRootAppStep`).
    private(set) var bootRun = 0
    /// Counts the changes of the Root switch and of what pauses it: a result
    /// of a Magisk app step belongs to the period of the switch it began in,
    /// as well as to its boot (`runRootAppStep`).
    @ObservationIgnored
    var rootPeriod = 0
    /// A fallback decided at launch, before a driver could save the guest.
    @ObservationIgnored
    var rootStateUnsaved = false
    /// The previous session's record is left where the runtime wrote it while
    /// a decision made from it (a pause of root) is not saved, so that a
    /// launch that ends first reads it again (`PreviousSession`).
    @ObservationIgnored
    var previousSessionHeld = false
    /// The record of a run that ended is left at its place while the pause
    /// decided from it is not saved, and moved aside once it is
    /// (`keepRunRecordIfDecided`): a launch that comes after "Try with root
    /// again" does not read it again.
    @ObservationIgnored
    var runRecordHeld = false
    /// The ramdisk the last boot before the run under way used, as its record
    /// said: the previous session's, or a run of this process whose record
    /// was moved aside.
    @ObservationIgnored
    var previousBootRamdisk: SessionRecord.BootRamdisk?
    /// Settings' "Use the pointer as touch": the system pointer's clicks are the
    /// guest's touches and the guest has no mouse. Kept for the install
    /// (`PointerPreference`); off, Android sees a mouse with its own cursor.
    var pointerAsTouch = false
    /// The launch decided it (automation): the value belongs to that run and
    /// is not kept.
    var pointerAsTouchDecidedByLaunch = false
    /// What is kept of the setting across launches; nil where the launch
    /// decided it.
    var pointerAsTouchToKeep: Bool? { pointerAsTouchDecidedByLaunch ? nil : pointerAsTouch }
    /// Settings' "Use iOS keyboard" (`IosKeyboardPreference`).
    var iosKeyboard = true
    var iosKeyboardDecidedByLaunch = false
    var iosKeyboardToKeep: Bool? { iosKeyboardDecidedByLaunch ? nil : iosKeyboard }
    /// Settings' "Side keys opacity when idle": the closed keys' opacity once
    /// left alone, from the floor (0.2) to 1. Kept for the install
    /// (`SideKeysPreference`).
    var sideKeysIdleOpacity = SideKeysPreference.defaultIdleOpacity
    /// The launch decided it (automation): the value belongs to that run and
    /// is not kept.
    var sideKeysIdleOpacityDecidedByLaunch = false
    /// What is kept of the setting across launches, within what it allows; nil
    /// where the launch decided it.
    var sideKeysIdleOpacityToKeep: Double? {
        sideKeysIdleOpacityDecidedByLaunch ? nil : SideKeysPreference.clampedIdleOpacity(sideKeysIdleOpacity)
    }
    /// How long the closed keys stay whole once left alone. The preview states
    /// a longer one for its UI tests, whose steps can take seconds on a busy
    /// machine.
    var sideKeysIdleDelay = SideKeysOverlay.idleDelay
    /// Settings is open over the session. A sheet has the keys, so the guest
    /// does not hold the keyboard focus meanwhile.
    var appPickerOpen = false
    var useAppPickerInsteadOfHome = true
    var overlayBlocksGuest: Bool {
        sessionSettingsOpen || appPickerOpen || session.textMessage.isOpen || sheet != nil || alert != nil
            || legacyInstallQuestion != nil || shareSheetUp || askingToTurnOffHeatLimit
    }
    var sessionSettingsOpen = false {
        didSet {
            if !oldValue, sessionSettingsOpen, refusesSheets { sessionSettingsOpen = false }
            if sessionSettingsOpen, !oldValue {
                displayCovered()
            } else if oldValue, !sessionSettingsOpen {
                settingsClosing()
            }
        }
    }
    /// The share sheet of a bug report is up over the session.
    var shareSheetUp = false
    /// An alert was on screen when that share sheet came, and stays under it.
    @ObservationIgnored private var shareCameOverAlert = false
    /// An alert, a question or the bug report's share sheet stands. UIKit
    /// refuses a sheet asked for then and SwiftUI takes it for presented: its
    /// flag stays set and the sheet never opens again in this launch. So a
    /// sheet's flag set now is put back: Settings, Home's sheet, the two Send
    /// feedback sheets and the file browser's picker. Home's own alerts and
    /// the sheets, popovers and dialogs a screen keeps to itself are outside
    /// this rule, except that Home's copy of the dialogs of the Profiles sheet
    /// waits for it (`VirtualMachineAlerts`).
    var refusesSheets: Bool {
        alert != nil || legacyInstallQuestion != nil || askingToTurnOffHeatLimit || confirmingStop || shareSheetUp
    }
    /// An alert or a question takes the place of the sheets, in the same turn:
    /// SwiftUI closes an open sheet for one anyway, and a sheet asked for with
    /// it would be refused.
    private func closeSheets() {
        sheet = nil
        sessionSettingsOpen = false
        fileBrowser?.picking = false
        #if FEEDBACK_MAIL
        feedbackSheetOpen = false
        feedbackFromBoot = false
        #endif
    }
    /// The guest has the hardware keys unless something is over it that needs
    /// them (Settings, the text message bar, a sheet, an alert, the share
    /// sheet, or the native iOS keyboard bridge): the overlay takes the keys,
    /// and the guest takes them back when it goes.
    var guestHasKeys: Bool {
        !overlayBlocksGuest && !session.iosKeyboardActive
    }
    /// Android's picture is what a person sees and can act on: nothing of the application's own is over it. That
    /// is more than the keys: the busy overlay, the low-space screen and the screen reader's card cover the picture
    /// and leave the keys to the guest.
    var guestPictureUncovered: Bool {
        guestHasKeys && busy == nil && spacePause == nil && session.reader.card == nil
    }
    /// A screen, sheet, alert or question of the application's own is over the whole of Android's picture. The text
    /// message bar is over a part of it (`SessionState.openTextBarCovers`).
    var guestPictureUnderModal: Bool {
        #if FEEDBACK_MAIL
        if feedbackSheetOpen || feedbackFromBoot { return true }
        #endif
        return sessionSettingsOpen || sheet != nil || (alert != nil && !alertOfferWaits)
            || legacyInstallQuestion != nil || shareSheetUp || askingToTurnOffHeatLimit || busy != nil
            || spacePause != nil || session.reader.card != nil
    }
    /// What of the window takes its own touches over Android's picture now, for VoiceOver's display to leave to it
    /// (`GuestDisplayView.accessibilityCovers`): everything under a screen, sheet or alert, else the
    /// cards, the keys over the picture and the text message bar with its keyboard. To be asked when it is needed: a
    /// view whose body reads it hears of no card that moves.
    var touchCovers: [CGRect] {
        guard !guestPictureUnderModal else {
            let reach: CGFloat = 100_000
            return [CGRect(x: -reach, y: -reach, width: 2 * reach, height: 2 * reach)]
        }
        return touchCoverViews.places
    }
    /// An Android application captured the pointer and the guest should have
    /// the pointer lock; the scene's root asks iOS for it.
    var pointerLockWanted = false
    /// A UI test's launch: the guest's keyboard and mouse send to a log the
    /// test reads, and Settings carries a text field to take the keys.
    var inputProbe: InputProbe?
    var microphoneState = MicrophoneState.notAsked
    /// How far iOS lets Andarium use the device's cameras, and `unavailable`
    /// for a device that has none.
    var cameraAccess = CameraAccess.unavailable
    /// The person went to Settings to allow the camera: when Andarium is
    /// active again with access, the switch they tapped turns on.
    var cameraAwaitsSettings = false
    /// The Camera switch is on and iOS's question about it is on screen, or
    /// about to be. A switch that is on while iOS has not been asked and no
    /// question is under way is a choice made under access that has ended, and
    /// it goes off.
    private var cameraAsking = false
    /// Asks iOS about the camera. The device application and the Simulator
    /// preview's system mode have one; a preview without it takes the access
    /// as given.
    @ObservationIgnored var camera: CameraController?
    /// Asks the runtime what a live camera session of this host holds out of
    /// the GPU's budget, for every budget the memory policy has
    /// (`MemoryPolicy.withCameraReserve`). The device application has one, and
    /// so do the preview states that show a camera reserve; without one the
    /// model keeps the policy's own figure, the ceiling that bounds the system
    /// cameras.
    @ObservationIgnored var cameraReservePlanner: (@Sendable (MemoryPolicy) -> CameraReservePlan)?
    /// The last question to the runtime for the camera reserve, which a test
    /// waits for.
    @ObservationIgnored private(set) var cameraReserveTask: Task<Void, Never>?
    /// What the host is doing for the guest's cameras, from the runtime, and
    /// whether the person put the notice it raised away.
    private(set) var cameraNotice = CameraNoticeState()
    var cameraCapture: CameraCapture { cameraNotice.capture }
    /// Waits out the time the Camera-is-off notice stays after the guest closed
    /// its camera; a test paces it by hand.
    @ObservationIgnored var cameraNoticeSleep: @MainActor (Duration) async -> Void = { duration in
        try? await Task.sleep(for: duration)
    }
    /// The moment a report is taken at; a test sets its own.
    @ObservationIgnored var cameraNoticeClock: @MainActor () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored private var cameraNoticeExpiry: Task<Void, Never>?
    /// The notice over the session when Android asks for the location while
    /// Location is off, and the run's count of those requests
    /// (`LocationNotice.swift`). The next run begins a new one.
    var locationNotice = LocationNoticeState()
    /// Waits out the time the location notice stays or its confirmation; a
    /// test paces it by hand.
    @ObservationIgnored var locationNoticeSleep: @MainActor (Duration) async -> Void = { duration in
        try? await Task.sleep(for: duration)
    }
    /// The moment the notice judges time by; a test sets its own.
    @ObservationIgnored var locationNoticeClock: @MainActor () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored var locationNoticeWake: Task<Void, Never>?
    /// The notice over the session about a paste (`ClipboardNotice.swift`), or nil.
    var clipboardNotice: ClipboardNotice?
    /// The card over the session that offers a copy made on this device to Android (`ClipboardOffer.swift`), or nil.
    var clipboardOffer: ClipboardOffer?
    @ObservationIgnored var clipboardOfferNumber = 0
    @ObservationIgnored var clipboardOfferExpiry: Task<Void, Never>?
    /// Waits out the time the clipboard notice and the offer stay; a test paces it by hand.
    @ObservationIgnored var clipboardNoticeSleep: @MainActor (Duration) async -> Void = { duration in
        try? await Task.sleep(for: duration)
    }
    @ObservationIgnored var clipboardNoticeExpiry: Task<Void, Never>?
    /// A confirmation that came while Settings was open, which shows when it closes.
    @ObservationIgnored var heldClipboardNotice: ClipboardNotice?
    /// The question about a permission the person is being asked, if any.
    var permissionPrompt: PermissionPrompt?
    /// The person went to Settings to allow the microphone: when Andarium is
    /// active again with access, the switch they tapped turns on.
    var microphoneAwaitsSettings = false
    /// Asks iOS about the microphone and tells the guest. The device
    /// application and the Simulator preview's system mode have one; a preview
    /// without it takes the access as given.
    @ObservationIgnored var microphone: MicrophoneController?
    var locationAuthorization = LocationAuthorization.notDetermined
    /// The person went to Settings to allow the location: when Andarium is
    /// active again with access, the switch they tapped turns on.
    var locationAwaitsSettings = false
    /// The Location switch is on and iOS's question about it is on screen, or
    /// about to be. A switch that is on while iOS has not been asked and no
    /// question is under way is a choice made under access that has ended
    /// (iOS's "Allow Once"), and it goes off.
    private var locationAsking = false
    /// Asks iOS about the location and sets the guest's session to match. The
    /// device application and the Simulator preview's system mode have one; a
    /// preview without it takes the access as given.
    @ObservationIgnored var location: LocationController?
    /// Opens Andarium's page in the system's Settings. A test puts its own here.
    @ObservationIgnored var openSettings: @MainActor () -> Void = {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }
    /// Opens an address in the system's browser. A test puts its own here.
    @ObservationIgnored var openAddress: @MainActor (URL) -> Void = { UIApplication.shared.open($0) }
    private var persistTask: Task<Void, Never>?
    /// The Android operation under way (a bug report, an install), which the
    /// overlay's Cancel stops, and the run it belongs to. A test waits on it.
    private(set) var operation: Task<Void, Never>?
    private var operationEpoch = 0
    private var operationCancelled = false
    /// Looks after ADB over network while it is on.
    private var adbWatcher: Task<Void, Never>?
    /// Turns ADB over network on after a boot, for Start with Android.
    @ObservationIgnored private var adbKeeper: Task<Void, Never>?
    private var readingUsbDebugging = false
    private var readingStorage = false
    /// How often the watcher looks while ADB over network is on: the address
    /// every time, the USB debugging setting every fifth. A test shortens it.
    var adbWatchInterval = Duration.seconds(2)
    /// How long Start with Android waits between readings of USB debugging, and
    /// how many it makes. A test shortens both.
    @ObservationIgnored var adbKeepStep = Duration.seconds(2)
    @ObservationIgnored var adbKeepAttempts = 30
    /// Settings, opened by an alert, scrolls to this section when it appears.
    var settingsScrollRequest: String?
    /// What the runtime was last told of the mix (`updateOutputMix`); nil until
    /// it was told to mix, and it is told nothing before that.
    @ObservationIgnored var toldOutputMix: AudioOutputMix?
    /// Whether VoiceOver is running; a test answers for it.
    @ObservationIgnored var voiceOverRunning: @MainActor () -> Bool = { UIAccessibility.isVoiceOverRunning }
    /// How long the bar's request for VoiceOver's focus on its Settings key may stay open, and what waits it out;
    /// a test makes the time its own.
    @ObservationIgnored var keyBarAskLimit = KeyBarFocusReturn.bound
    @ObservationIgnored var keyBarAskSleep: @MainActor @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    /// VoiceOver's state as the root last read it, which views and the guest's area
    /// observe (`followVoiceOver`); `voiceOverRunning` is not observed.
    var voiceOverIsOn = false
    /// Whether Switch Control is running; a test answers for it.
    @ObservationIgnored var switchControlRunning: @MainActor () -> Bool = { UIAccessibility.isSwitchControlRunning }
    /// What VoiceOver is told of its own accord; a test collects it.
    @ObservationIgnored var announcer: @MainActor (_ text: String, _ queued: Bool, _ highPriority: Bool) -> Void = {
        VoiceOver.announce($0, queued: $1, priority: $2 ? .high : nil)
    }
    /// Says what a run is as it begins, at high priority (VoiceOver's own
    /// speech of the element it lands on after the screen change would cut a
    /// queued or default announcement off), and tells whether the sentence was
    /// spoken to its end; a test collects the words and reports the end itself.
    @ObservationIgnored var runStartAnnouncer:
        @MainActor (String, @escaping @MainActor @Sendable (Bool) -> Void) -> Void = {
            VoiceOver.announce($0, priority: .high, finished: $1)
        }
    /// How long the card and the display wait for that sentence's end before
    /// they go on without it, where VoiceOver never reports one. The sentence
    /// takes about seven seconds at VoiceOver's default rate; the bound leaves
    /// room for slower speech and longer languages.
    @ObservationIgnored var runStartBound: Duration = .seconds(15)
    /// Says at high priority what comes before Android's screen reader is turned on or off, and tells whether it was
    /// spoken to its end; a test collects the words and reports the end itself.
    @ObservationIgnored var handOverAnnouncer:
        @MainActor (String, @escaping @MainActor @Sendable (Bool) -> Void) -> Void = {
            VoiceOver.announce($0, priority: .high, finished: $1)
        }
    /// How long a change waits for the end of those words, all of them together, before it goes on without it: they
    /// take about eight seconds at VoiceOver's default rate.
    @ObservationIgnored var handOverBound: Duration = .seconds(15)
    /// How long the display is the touch area before the reader is turned on, once those words are spoken: iOS'
    /// words for a direct-touch area end a few seconds after VoiceOver lands there, and Android's reader speaks its
    /// first words some four seconds after the change.
    @ObservationIgnored var handOverWait: Duration = .milliseconds(2500)
    /// How long the display says no more than its name to VoiceOver after a reader was turned on, once the way back
    /// has been spoken: Android's reader speaks its first words three to five seconds after the change.
    @ObservationIgnored var handOverQuiet: Duration = .seconds(10)
    /// How long VoiceOver waits, once a reader is off, to say so: the reader's own last words are being spoken.
    @ObservationIgnored var handBackPause: Duration = .seconds(2)
    /// The preview's mock guest screen reader, where no runtime is behind the
    /// screens; nil in the application.
    @ObservationIgnored var screenReaderStandIn: (any ScreenReaderStandIn)?
    /// The preview's mock guest shell, which the key bar's Volume and the gesture navigation
    /// run through where no runtime is behind the screens; nil in the application.
    @ObservationIgnored var guestShellStandIn: (any GuestShell)?
    /// The wait between the tries of the navigation exchange Android did not answer.
    @ObservationIgnored var keyBarNavigationRetry: Duration = .seconds(3)
    /// How often the loop reads while VoiceOver runs; a test shortens it.
    @ObservationIgnored var screenReaderWatchInterval = Duration.seconds(3)
    @ObservationIgnored var voiceOverObserver: NSObjectProtocol?

    // MARK: Statistics state

    /// How many views of each kind show the statistics now. Nothing is read
    /// while there are none. A view that takes another's place (the capsule of
    /// one form of the keys for another's) appears before the one it replaces
    /// goes, so a kind is counted, never merely present.
    private var statisticsViewCounts: [StatisticsViewer: Int] = [:]
    /// The kinds of view that show the statistics.
    var statisticsViewers: Set<StatisticsViewer> { Set(statisticsViewCounts.keys) }
    /// Whether the application is the active one. The readings stop when it
    /// is not, and start again with a new baseline.
    var applicationActive = true {
        didSet {
            if applicationActive != oldValue {
                refreshStatistics()
                refreshGraphicsNotice()
                refreshNetworkWatch()
                // A debugger attached while Andarium was away is served at
                // the return, with Home showing; a guest that runs is left
                // alone.
                if applicationActive, phase == .home { prepareJitIfAttached() } else { refreshJit() }
                // A debugger that attached while the question shows is asked for the
                // start's guest, as Home asks for its own: nothing else would.
                if applicationActive, let question = jitQuestion { jitCoordinator.askDebugger(for: question.shape) }
                jitCoordinator.settleStikDebugWait()
                refreshLocationNotice()
                if applicationActive {
                    reopenAdbListenerIfLost()
                    androidAppsApplicationBecameActive()
                    portForwardingBecameActive()
                    localDiscoveryBecameActive()
                }
            }
        }
    }
    /// The figures behind the screens, from the driver's readings.
    private(set) var statisticsMeter = StatsMeter()
    /// Holds back the readings that draw what the views show already.
    @ObservationIgnored private var statisticsGate = StatsPublishGate<Readout.Drawn>()
    /// A launch for automation prints each reading.
    var printsStatistics = false
    /// Waits between readings; a test paces them by hand.
    @ObservationIgnored var statisticsSleep: @MainActor (Duration) async -> Void = { duration in
        try? await Task.sleep(for: duration)
    }
    @ObservationIgnored private var statisticsTask: Task<Void, Never>?
    /// Tells a loop that ended from the one that replaced it.
    @ObservationIgnored private var statisticsGeneration = 0

    // MARK: Graphics notice state

    /// Whether the session says Android ran out of graphics memory, from the
    /// runtime's count of the refusals the guest was answered with.
    private(set) var graphicsNotice = GraphicsNotice()
    /// Waits between readings of that count; a test paces them by hand.
    @ObservationIgnored var graphicsNoticeSleep: @MainActor (Duration) async -> Void = { duration in
        try? await Task.sleep(for: duration)
    }
    /// The moment a reading is taken at; a test sets its own.
    @ObservationIgnored var graphicsNoticeClock: @MainActor () -> ContinuousClock.Instant = { .now }
    @ObservationIgnored private var graphicsNoticeTask: Task<Void, Never>?
    @ObservationIgnored private var graphicsNoticeGeneration = 0
    /// When to end the cached app that holds the most graphics memory, from
    /// the same readings; nothing of it shows.
    @ObservationIgnored private(set) var graphicsReclaim = GraphicsReclaim()

    // MARK: Thermal notice state

    /// Whether the session says the frame rate is lowered while the device is
    /// hot, once in a run, from the runtime's thermal policy.
    private(set) var thermalNotice = ThermalNotice()
    /// The policy has announced the cap and the session screen is not up yet.
    @ObservationIgnored private var thermalCapWaiting = false
    /// Waits out the notice's time; a test paces it by hand.
    @ObservationIgnored var thermalNoticeSleep: @MainActor (Duration) async -> Void = { duration in
        try? await Task.sleep(for: duration)
    }
    @ObservationIgnored private var thermalNoticeTask: Task<Void, Never>?
    /// Settings' "When hot" under Performance: whether Android is told how hot
    /// the device is, so that it limits the frame rate while the device is
    /// hot. On is the default. Kept for the install (`HeatLimitPreference`).
    var heatLimitOn = true
    /// The launch decided it (automation): the value belongs to that run and
    /// is not kept.
    var heatLimitDecidedByLaunch = false
    /// What is kept of the option across launches; nil where the launch
    /// decided it.
    var heatLimitToKeep: Bool? { heatLimitDecidedByLaunch ? nil : heatLimitOn }
    /// The most frames a second the screen the window is on can show: 60 until
    /// the scene says (`screenDidChange`, on connection and on every move
    /// between screens), and then 120 on a ProMotion iPhone or iPad.
    private(set) var screenMaximumFramesPerSecond = 60
    /// Whether the screen the window is on has a Display P3 gamut: standard
    /// until the scene says (`screenDidChange`, on connection and on every move
    /// between screens).
    private(set) var screenShowsDisplayP3 = false
    /// The host can show the 120 Hz display: an iPhone or an iPad. An iPad app
    /// on a Mac or on a Vision Pro has none that the display link can pace, so
    /// nothing of the setting is offered or asked there (the gate the list of
    /// Android's apps uses).
    var hostOffersHighRefresh: Bool { hostIsPhoneOrPad }
    /// The host is an iPhone or an iPad and not an iPad app on a Mac or a Vision Pro: the question 120 Hz and
    /// wide colour both ask of it.
    private var hostIsPhoneOrPad: Bool {
        host.idiom != .mac && padAppHost.hasHomeScreen
    }
    /// Whether "120 Hz" is on offer: the screen shows at least 100 frames a
    /// second, the host is an iPhone or an iPad, and the display the next start
    /// gives the guest is a size whose 120 Hz mode the EDID can state (a 12.9-
    /// or 13-inch iPad Pro at its native size is not). Home's Display row and
    /// its Change button read it for the size that is saved; the Display sheet
    /// asks for the size its ticked choices give.
    var highRefreshOffered: Bool { highRefreshOffered(displaySize: nextDisplaySize) }
    /// The same for a display of a known size: the size a start boots at.
    func highRefreshOffered(displaySize: (width: Int, height: Int)?) -> Bool {
        HighRefresh.isOffered(
            maximumFramesPerSecond: screenMaximumFramesPerSecond, displaySize: displaySize,
            hostIsMacOrVision: !hostOffersHighRefresh)
    }
    /// The size in pixels of the display the next start lays out, once Home has
    /// read the window.
    private var nextDisplaySize: (width: Int, height: Int)? {
        resolutionLayout.map { ($0.width, $0.height) }
    }
    /// The Display sheet's "120 Hz": whether the next Android start asks
    /// for a 120 Hz display. Off is the default. Kept for the install
    /// (`HighRefreshPreference`).
    var highRefreshOn = false
    /// The launch decided it (automation): the value belongs to that run and
    /// is not kept.
    var highRefreshDecidedByLaunch = false
    /// What is kept of the setting across launches; nil where the launch
    /// decided it.
    var highRefreshToKeep: Bool? { highRefreshDecidedByLaunch ? nil : highRefreshOn }
    /// Whether a start now asks for the 120 Hz display: the setting is on and
    /// the offer holds. The runtime decides at the start (the screen of the
    /// display's own view and the size it boots at) and the run has what it
    /// granted (`runStarted`).
    var asksForHighRefresh: Bool { asksForHighRefresh(displaySize: nextDisplaySize) }
    /// The same for a start whose display size is known: the size it boots at.
    func asksForHighRefresh(displaySize: (width: Int, height: Int)?) -> Bool {
        HighRefresh.asksAtBoot(
            isOn: highRefreshOn, maximumFramesPerSecond: screenMaximumFramesPerSecond,
            displaySize: displaySize, hostIsMacOrVision: !hostOffersHighRefresh)
    }
    /// Whether the run in progress has the 120 Hz display, as the runtime
    /// granted it, which no change of the setting alters until Android next
    /// starts. False until the runtime has said.
    private(set) var runHasHighRefresh = false
    /// The Display sheet's "120 Hz". It applies at the next start (the sheet
    /// opens from Home, which shows only while no guest runs).
    func setHighRefresh(_ on: Bool) {
        guard on != highRefreshOn else { return }
        highRefreshOn = on
    }
    /// What this run's display is: the runtime granted the 120 Hz display, or
    /// did not (it checks the screen, the host and the size once at the start,
    /// whatever the start asked).
    func runStarted(withHighRefresh granted: Bool) {
        runHasHighRefresh = granted
        // The runtime runs the guest now: the root choices the start made stand, unless it cannot prepare the guest.
        rootBeforeRun = rootBeforeStart
        rootBeforeStart = nil
    }

    // MARK: Wide colour

    /// This version of the application offers wide colour. The build says so;
    /// a test or the preview states another version.
    var versionOffersWideColour = WideColour.isOffered
    /// The installed Android release names wide colour
    /// (`ReleaseBootOptions.wideColour`): its composer takes the Display P3
    /// gamut at ten bits. False for a release made before it, and while no
    /// release is installed.
    var releaseOffersWideColour = false
    /// The host is the iOS Simulator, which has no wide colour to offer. The
    /// build says so; a test or the preview states another host.
    var wideColourHostIsSimulator = AppModel.builtForSimulator
    private static var builtForSimulator: Bool {
        #if targetEnvironment(simulator)
        true
        #else
        false
        #endif
    }
    /// Why the Display sheet's "Wide colour" cannot be changed, nil where it
    /// can: this version, the release, the screen the window is on and the host
    /// decide it.
    /// The stored choice is never changed by it.
    var wideColourUnavailable: WideColour.Unavailable? {
        WideColour.unavailable(
            versionOffersIt: versionOffersWideColour, releaseNamesIt: releaseOffersWideColour,
            screenShowsDisplayP3: screenShowsDisplayP3, isSimulator: wideColourHostIsSimulator,
            isMacOrVision: !hostIsPhoneOrPad)
    }
    /// Whether the switch can be changed: Home's Display row opens the sheet
    /// for it, as it does for the 120 Hz switch.
    var wideColourOffered: Bool { wideColourUnavailable == nil }
    /// The Display sheet's "Wide colour": whether the next Android start asks
    /// for the Display P3 gamut at ten bits. On is the default, so a person
    /// who never opens the sheet has it. Kept for the install
    /// (`WideColourPreference`).
    var wideColourOn = true
    /// The launch decided it (automation): the value belongs to that run and
    /// is not kept.
    var wideColourDecidedByLaunch = false
    /// What is kept of the setting across launches; nil where the launch
    /// decided it.
    var wideColourToKeep: Bool? { wideColourDecidedByLaunch ? nil : wideColourOn }
    /// Whether a start asks for wide colour: the setting is on and the offer
    /// holds, in whatever the run starts in; each boot's mark says whether that boot has it, and a
    /// recovery boot never does. The runtime decides at the start against the display's own
    /// view and the run has what it granted, for as long as it runs: a window
    /// that moves to another screen needs nothing of the application.
    func asksForWideColour() -> Bool {
        WideColour.asksAtBoot(
            isOn: wideColourOn, versionOffersIt: versionOffersWideColour, releaseNamesIt: releaseOffersWideColour,
            screenShowsDisplayP3: screenShowsDisplayP3, isSimulator: wideColourHostIsSimulator,
            isMacOrVision: !hostIsPhoneOrPad)
    }
    /// What the installed release names among its boot options is what the Display sheet offers
    /// (`ReleaseBootOptions.wideColour`).
    func adoptReleaseBootOptions(_ options: ReleaseBootOptions?) {
        releaseOffersWideColour = options?.wideColour == true
    }
    /// The Display sheet's "Wide colour". It applies at the next start (the
    /// sheet opens from Home, which shows only while no guest runs).
    func setWideColour(_ on: Bool) {
        guard on != wideColourOn else { return }
        wideColourOn = on
    }

    /// The thermal policy holds the device hot (iOS's critical state, the
    /// policy's hold after it included), whether or not Android is told.
    /// Settings' footnote reads it.
    private(set) var deviceIsHot = false
    /// The alert that asks to turn the limit off is up, over the notice.
    private(set) var askingToTurnOffHeatLimit = false {
        didSet { if askingToTurnOffHeatLimit { closeSheets() } }
    }

    // MARK: Network notice state

    /// Whether iOS denies Andarium the network, from the path watcher. The
    /// words and the Settings button are `NetworkWords`; nothing here is a
    /// request of Andarium's own.
    private(set) var networkNotice = NetworkNotice()
    /// Watches the system's network path while a watch is wanted. The device
    /// application has one over the system's path monitor; a test gives its
    /// own, and the Simulator preview has none.
    @ObservationIgnored var networkWatcher: NetworkAccessWatcher? {
        didSet {
            oldValue?.setWanted(false)
            networkWatcher?.changed = { [weak self] in self?.networkWatcherChanged() }
            networkWatcher?.reported = { [weak self] in self?.portForwardingPathReported() }
            refreshNetworkWatch()
        }
    }
    init(
        guest: Guest?, host: HostDevice, system: SystemInfo, capabilities: Capabilities,
        createRequirementBytes: UInt64
    ) {
        lifecycle = Lifecycle(guest: guest)
        self.host = host
        self.system = system
        #if NO_BACKGROUND_MODES
        mediaPassthroughOffered = false
        #else
        mediaPassthroughOffered = MediaPassthrough.isOffered(system: system)
        #endif
        self.capabilities = capabilities
        self.createRequirementBytes = createRequirementBytes
        faceID.on = guest?.faceID ?? false
        snapshots.app = self
        profiles.app = self
        jitCoordinator.host = self
        // The notes show an entry about a feature only where the feature's own
        // rule offers it on this device. The rules are asked each time the notes
        // are drawn, and what they read here is observed: a rule that waits for
        // the scene's first reading of the screen (`screen`) shows its entry as
        // soon as it comes, and the launch's record does not depend on it.
        whatsNew.showsFeature = { [weak self] feature in
            guard let self else { return true }
            return switch feature {
            case .addToHomeScreen: hostOffersAddToHomeScreen
            case .sendFeedback: offersSendFeedback
            case .screenArea: offersScreenArea
            case .jit: offersJit
            case .updateNotice: offersUpdateNotice
            case .hostSpeech: offersHostSpeech
            case .faceID: offersFaceID
            case .wideColor: wideColourOffered
            case .keyBar: keyBarApplies
            case .clipboard: clipboardRowShown
            }
        }
    }

    /// The Android release offers the speech engine that speaks with this
    /// device's voices, which the notes about it say (`WhatsNewFeature.hostSpeech`).
    var offersHostSpeech: Bool { system.supportsHostSpeech }

    /// The JIT is in this build, which Home's status and the notes about it
    /// say (`WhatsNewFeature.jit`): not the AltStore configuration's (`NO_JIT`).
    var offersJit: Bool {
        #if NO_JIT
        false
        #else
        true
        #endif
    }

    /// The build names an update source, so Home can show the update notice
    /// and the notes about it say so (`WhatsNewFeature.updateNotice`). The
    /// launch states it from the build's Info (`AppEntry`); every entry is
    /// listed until it has.
    var offersUpdateNotice = true

    /// Send feedback is in this build and names a receiver: what an entry of
    /// the notes about it asks (`WhatsNewFeature.sendFeedback`).
    var offersSendFeedback: Bool {
        #if FEEDBACK_MAIL
        feedbackAddress != nil
        #else
        false
        #endif
    }

    /// Opens the Send feedback sheet, in a build that can send it (`offersSendFeedback`).
    func openSendFeedback() {
        #if FEEDBACK_MAIL
        feedbackSheetOpen = true
        #endif
    }

    var guest: Guest? {
        get { lifecycle.guest }
        set {
            lifecycle.guest = newValue
            persistSoon()
        }
    }

    /// The background modes Home offers on this system, and the one in force
    /// for the guest's choice (`BackgroundModeOffer`). Every reader of the
    /// mode in force goes through it (`backgroundModeInForce`, Home's and
    /// Settings' section, the runtime's `effectiveBackgroundMode`): with the
    /// modes off it is Pause alone.
    var backgroundOffer: BackgroundModeOffer {
        #if NO_BACKGROUND_MODES
        BackgroundModeOffer(mediaPassthrough: false, pictureInPicture: false, availability: backgroundModes)
        #else
        BackgroundModeOffer(
            mediaPassthrough: mediaPassthroughOffered, pictureInPicture: host.supportsPictureInPicture,
            availability: backgroundModes)
        #endif
    }

    /// The choice in force for the guest, or nil without one.
    var backgroundModeInForce: BackgroundMode? {
        guest.map { backgroundOffer.effective($0.background) }
    }

    #if !NO_BACKGROUND_MODES
    /// "When you leave", on Home and in the session's Settings: the choice is
    /// the guest's own, one stored value, and the next leave reads it. While
    /// Android runs, the runtime lets go of what stood on the old choice at
    /// once (a window the new choice does not want).
    func setBackgroundMode(_ mode: BackgroundMode) {
        // With the modes off nothing draws the row, and what the guest stored
        // stays as it is.
        guard backgroundModes.isOn, guest != nil, guest?.background != mode else { return }
        let before = backgroundModeInForce
        guest?.background = mode
        persistNow()
        // A choice the image or the device does not offer changes nothing in force.
        guard let before, let after = backgroundModeInForce, before != after else { return }
        driver?.backgroundModeChanged()
    }
    #endif

    var phase: Phase {
        get { lifecycle.phase }
        set { lifecycle.phase = newValue }
    }

    var notice: HomeNotice? {
        get { lifecycle.notice }
        set { lifecycle.notice = newValue }
    }

    /// Where the session records are kept: those of the virtual machine this
    /// process runs, and no other's. A bug report carries them
    /// (`BugReportAttachments`).
    var diagnosticsDirectory: URL?
    /// Where MetricKit's reports are kept, which belong to the install and not
    /// to a virtual machine; nil where they are beside the session records.
    var metricKitDirectory: URL?
    /// The application's container paths, which never leave in a bug report.
    var diagnosticsContainers: [String] = []

    /// At launch: keeps `diagnostics` for bug reports and reads how the
    /// previous session ended (`PreviousSession`), before the next boot writes
    /// its own record. A bad end of a guest that still exists says so on Home.
    func adoptDiagnostics(
        in diagnostics: URL, containers: [String], endedOutOfForeground: Bool, metricKit: URL? = nil
    ) {
        diagnosticsDirectory = diagnostics
        metricKitDirectory = metricKit
        diagnosticsContainers = containers
        // An earlier run a process before left there is not this process's.
        PreviousSession.settleEarlierRun(in: diagnostics)
        guard let previous = PreviousSession.read(in: diagnostics, endedOutOfForeground: endedOutOfForeground)
        else {
            // No session record to hold: the start's own record still goes
            // aside for the bug report.
            PreviousSession.keep(in: diagnostics)
            return
        }
        print("Andarium: \(previous.record.summary)")
        if guest != nil, let notice = previous.notice { self.notice = notice }
        previousBootRamdisk = previous.record.ramdisk
        // A start with root that ended before Android booted is told by the
        // record alone, which names the ramdisk of the boot that ended: a
        // guest kernel's panic ends the process, so no run end is seen
        // (`RootFallbackRule`). The record stays where it is until the pause
        // is saved.
        if guest?.root.on == true, RootFallbackRule.endedBeforeBoot(previous.record) {
            previousSessionHeld = true
            applyRootFallback()
            keepPreviousSessionIfDecided()
        } else {
            PreviousSession.keep(in: diagnostics)
        }
    }

    var canCreate: Bool { existingStorage != nil || host.hasRoom(for: createRequirementBytes) }

    /// Looks at the guest folder for what Set Up would be refused over; a
    /// screen that offers Set Up asks before it shows the space it needs.
    func refreshExistingStorage() {
        existingStorage = driver?.setUpRefusal()
    }
    /// The free space the next start needs, the figure the start verdict asks
    /// for (`StartPlan.startReserveBytes`): Android's first start wants more
    /// than a start of the data it has written. With no guest yet, the one Set
    /// Up makes would start for the first time.
    var nextStartReserveBytes: UInt64 { guest == nil ? Limits.firstStartReserveBytes : plan.startReserveBytes }

    /// Less free space than the next start needs: Home says so before a start
    /// would fail, with the figure the start would ask.
    var lowSpace: Bool { !host.hasRoom(for: nextStartReserveBytes) }

    /// What a start of the guest would be, for the words on Start.
    func bootKind(_ mode: StartMode) -> BootKind {
        guest == nil ? .normal : plan.bootKind(mode)
    }

    /// Reads the plan from the guest's files again: after the guest is made,
    /// erased or has run, which change what a start is.
    func refreshPlan() {
        guard let driver else { return }
        // A record that cannot be read has no plan; the start then fails
        // with the reason.
        plan = driver.startPlan() ?? .normal
        // A run may have taught the store a lens's colour data, which changes
        // the layout the cameras make and so what a session holds.
        refreshCameraReserve()
    }

    /// Reads the memory a live camera session holds from the runtime again, for
    /// the sheet's graphics memory: after the Camera choice or the access to the
    /// cameras changes, after a run, and when the System sheet opens, because
    /// the cameras the host has and the colour data they have learned decide
    /// the layout. It matters only
    /// while the Camera choice is on, so that is when the runtime is asked; the
    /// policy keeps its own figure meanwhile. Questions are answered in order,
    /// and the result is the task that ends with this one.
    @discardableResult
    func refreshCameraReserve() -> Task<Void, Never> {
        let before = cameraReserveTask
        guard let planner = cameraReservePlanner, guest?.camera == true else { return before ?? Task {} }
        let task = Task { [weak self] in
            await before?.value
            guard let self, self.guest?.camera == true else { return }
            let current = self.host.memory
            let plan = await Task.detached(priority: .utility) { planner(current) }.value
            if self.host.memory == current, plan.policy != current { self.host.memory = plan.policy }
        }
        cameraReserveTask = task
        return task
    }

    /// Records the guest's choices a moment after the last change, so a
    /// drag on a ruler writes once.
    private func persistSoon() {
        guard driver != nil else { return }
        persistTask?.cancel()
        persistTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.persistNow()
        }
    }

    /// Writes the guest's choices now; whether they were written. A failure
    /// tells the person, and a caller whose decision must outlast the process
    /// (`applyRootFallback`) does not go on as if it were saved.
    @discardableResult
    func persistNow() -> Bool {
        guard let saved = guest else {
            persistTask?.cancel()
            return false
        }
        return persist(saved)
    }

    /// Writes `candidate` as the guest's choices, which the model holds as they are until it is written: a choice
    /// that must outlast the process is published only once this says it was.
    func persist(_ candidate: Guest) -> Bool {
        persistTask?.cancel()
        guard let driver else { return false }
        var saved = candidate
        if let held = rootHeldForJitDecision { saved.root = held }
        do {
            try driver.save(saved)
            return true
        } catch {
            alert = AppAlert(title: String(localized: "Settings not saved"), message: error.localizedDescription)
            return false
        }
    }

    func create(_ guest: Guest) {
        guard !carriesNoSystem else { return }
        guard let driver else {
            #if ANDARIUM_PREVIEW
            if let refusal = previewSetUpRefusal {
                incompleteStorage = IncompleteStorage(refusal: refusal, guest: guest)
                existingStorage = refusal
                return
            }
            #endif
            lifecycle.create(guest)
            plan = .firstStart
            forgetSnapshots()
            return
        }
        runBusy(
            BusyState(
                title: String(localized: "Creating virtual machine"),
                detail: String(localized: "Setting up Andarium with \(Formats.size(gib: guest.effectiveCapacityGiB))."),
                progress: 0
            ),
            failure: String(localized: "The virtual machine could not be created")
        ) { progress in
            do {
                let made = try await driver.create(guest, progress: progress)
                self.lifecycle.create(made)
                self.forgetSnapshots()
                self.refreshPlan()
            } catch StorageError.setUpRefused(let refusal) {
                // Nothing was changed: the way on is the person's to choose.
                self.incompleteStorage = IncompleteStorage(refusal: refusal, guest: guest)
                self.existingStorage = refusal
            }
        }
    }

    /// Repair: writes the settings of a virtual machine whose data is here,
    /// keeps everything else, and shows the virtual machine as set up.
    func repairIncompleteStorage(_ pending: IncompleteStorage) {
        incompleteStorage = nil
        guard let driver, pending.refusal.offersRepair else { return }
        runBusy(
            BusyState(title: KeyStoreWords.repairingTitle, detail: KeyStoreWords.repairingDetail, progress: 0),
            failure: KeyStoreWords.repairFailure
        ) { _ in
            let repaired = try await driver.repairSettings(pending.guest)
            self.lifecycle.create(repaired)
            self.forgetSnapshots()
            self.refreshPlan()
        }
    }

    /// Try Again: Set Up as it was asked for, now that the folder may read.
    func retrySetUp(_ pending: IncompleteStorage) {
        incompleteStorage = nil
        create(pending.guest)
    }

    /// Erase from the incomplete-storage alert: the existing confirmation. With
    /// no guest Home never listed the snapshots, and Erase deletes them, so the
    /// confirmation's text waits for the listing.
    func eraseIncompleteStorage() {
        incompleteStorage = nil
        Task { @MainActor in
            await snapshots.reload()
            confirmingErase = true
        }
    }

    /// Restore: the data goes back to what the update that did not finish
    /// started from, and the guest does not start. Home then shows the
    /// ordinary pending update. A snapshot operation under way finishes first.
    func restoreUpdate() async {
        guard let driver else {
            if let planAfterRestore { plan = planAfterRestore }
            return
        }
        guard !restoringUpdate else { return }
        restoringUpdate = true
        defer { restoringUpdate = false }
        do {
            try await driver.restoreUpdate()
            // The data is what the update started from: its apps may differ.
            androidApps.invalidated()
        } catch {
            alert = AppAlert(
                title: String(localized: "The virtual machine could not be restored"),
                message: error.localizedDescription)
        }
        refreshPlan()
    }

    /// Erase guest: everything the guest stored is deleted, its choices
    /// included, and Andarium returns to the first-launch screen.
    func erase() {
        // A copy with no usable system cannot delete what the guest stored: it would only forget the guest in
        // memory and show the files again at the next launch.
        guard !carriesNoSystem else { return }
        // A virtual machine whose settings are missing has files and no guest:
        // its erase deletes them like any other.
        guard let driver else {
            lifecycle.erase()
            edgesGuestErased()
            smsSender.forget()
            textMessageNotice.reset()
            plan = .firstStart
            forgetSnapshots()
            androidAppsErased()
            return
        }
        runBusy(
            BusyState(
                title: String(localized: "Erasing virtual machine"),
                detail: String(localized: "Deleting everything the virtual machine stored."), progress: 0),
            failure: String(localized: "The virtual machine could not be erased")
        ) { progress in
            // The answer of a port forwarding request out of the last run is
            // saved before the files go: it would write the guest back over
            // them, and a failed erase keeps the guest with it.
            await self.settlePortForwardingRequest()
            // A choice saved a moment after the last change must not come
            // back after the files are gone.
            self.persistTask?.cancel()
            // The consent goes first, on disk and then in memory, before any data does: an erase that fails
            // after its data went leaves a guest whose switch is Off, which nothing can write back On.
            try await driver.withdrawFaceIDConsent()
            // Not through `guest`, which would schedule a save of it after the files are gone; the lifecycle's
            // observer publishes the switch from the guest's choice.
            self.lifecycle.guest?.faceID = false
            self.eraseUnfinished = true
            try await driver.erase(progress: progress)
            self.eraseUnfinished = false
            self.lifecycle.erase()
            self.edgesGuestErased()
            self.smsSender.forget()
            self.textMessageNotice.reset()
            self.forgetSnapshots()
            self.androidAppsErased()
            self.resizePreset = nil
            self.sheet = nil
            self.refreshPlan()
            self.refreshExistingStorage()
        }
    }

    /// An erase turned the consent off and did not finish: the guest's files are not what the model holds. Nothing
    /// starts from it until the erase is finished or the settings are read back.
    private(set) var eraseUnfinished = false

    /// Whether a start may go on: it does where no erase is unfinished, or where the guest the disk says now is
    /// read back (and the person is told where it cannot be).
    private func settleUnfinishedErase() -> Bool {
        guard eraseUnfinished else { return true }
        guard let driver else {
            eraseUnfinished = false
            return true
        }
        do {
            // The consent alone: a choice made since is saved a moment later and is newer than the file.
            if let onDisk = try driver.readGuestBack() { lifecycle.guest?.faceID = onDisk.faceID }
            eraseUnfinished = false
            return true
        } catch {
            alert = AppAlert(
                title: String(localized: "The virtual machine could not be erased"),
                message: error.localizedDescription)
            return false
        }
    }

    /// Runs `work` behind the busy overlay, with a failure alert if it throws.
    private func runBusy(
        _ state: BusyState, failure: String,
        _ work: @escaping @MainActor (@escaping @Sendable (Double) -> Void) async throws -> Void
    ) {
        guard busy == nil else { return }
        busy = state
        Task { [weak self] in
            guard let self else { return }
            do {
                try await work { fraction in
                    Task { @MainActor in self.busy?.progress = fraction }
                }
            } catch {
                alert = AppAlert(title: failure, message: error.localizedDescription)
            }
            busy = nil
        }
    }

    // MARK: Low space

    /// The device is down to `freeBytes` and the runtime is pausing the guest.
    /// What needs the guest is let go (an operation, ADB over network), the
    /// session closes its Settings, and the screen over it says Android is
    /// being paused, offering nothing until it is.
    func guestPausingForSpace(freeBytes: UInt64) {
        host.freeStorageBytes = freeBytes
        abandonOperation()
        fileBrowser?.reset()
        stopAdbOverNetwork()
        spacePause = SpacePause(freeBytes: freeBytes, stage: .pausing)
    }

    /// The guest holds still: the screen offers Resume and Shut down.
    func guestPausedForSpace() {
        guard var pause = spacePause, pause.stage == .pausing else { return }
        pause.stage = .paused
        pause.freeBytes = host.freeStorageBytes
        spacePause = pause
    }

    /// The guest did not hold still after every attempt and runs on: the
    /// screen says so, and offers Shut down and a new attempt.
    func guestNotPausedForSpace() {
        guard var pause = spacePause, pause.stage == .pausing else { return }
        pause.stage = .notPaused
        pause.freeBytes = host.freeStorageBytes
        spacePause = pause
    }

    /// Check again, over a guest that did not pause: the driver reads the
    /// space and pauses the guest again, or lets the screen go when there is
    /// room for the guest to run on.
    func checkSpaceAfterPauseFailed() {
        guard var pause = spacePause, pause.stage == .notPaused, pause.working == nil else { return }
        guard let driver else {
            spacePause = nil
            return
        }
        pause.stage = .pausing
        spacePause = pause
        Task { [weak self] in
            let enough = await driver.checkSpaceAfterPauseFailed()
            guard let self, self.spacePause?.stage == .pausing, enough else { return }
            self.spacePause = nil
        }
    }

    /// Resume: the driver reads the space again and wakes the guest when
    /// there is enough; otherwise the screen says what is free now.
    func resumeAfterSpacePause() {
        guard var pause = spacePause, pause.stage == .paused, pause.working == nil else { return }
        guard let driver else {
            // The preview plays the pause away.
            spacePause = nil
            return
        }
        pause.working = .resuming
        spacePause = pause
        Task { [weak self] in
            let resumed = await driver.resumeAfterSpacePause()
            // A guest that paused again meanwhile has a screen of its own.
            guard let self, var pause = self.spacePause, pause.working == .resuming else { return }
            if resumed {
                self.spacePause = nil
            } else {
                pause.freeBytes = self.host.freeStorageBytes
                pause.stillShort = true
                pause.working = nil
                self.spacePause = pause
            }
        }
    }

    /// Shut down: Android is woken and asked to power off, which writes what
    /// it has and ends the run. The run ending takes the screen away.
    func shutDownAfterSpacePause() {
        guard var pause = spacePause, pause.stage != .pausing, pause.working == nil else { return }
        guard let driver else {
            powerOff()
            return
        }
        pause.working = .shuttingDown
        spacePause = pause
        Task { [weak self] in
            do {
                try await driver.shutDownAfterSpacePause()
            } catch {
                guard let self, self.spacePause?.working == .shuttingDown else { return }
                // The guest runs on, and its space is watched again: the
                // screen comes back with the new figure if it is still short.
                self.spacePause = nil
                self.alert = AppAlert(
                    title: String(localized: "Android could not be shut down"),
                    message: String(localized: "Try again, or close and reopen Andarium."))
            }
        }
    }

    // MARK: ADB over network

    /// ADB over network may be switched on: in a normal boot the guest's USB
    /// debugging must be on; in Recovery Andarium authenticates incoming peers
    /// with its host key directly.
    var adbOverNetworkAvailable: Bool {
        if case .running(.recovery) = phase { return capabilities.adbOverNetwork }
        return driver == nil ? session.usbDebugging != false : session.usbDebugging == true
    }

    /// The file browser may list and move files: Android has its storage up.
    /// The guest's USB debugging setting does not matter, since the browser
    /// uses the application's own channel. The preview has no guest to ask
    /// and says yes unless a screen says no.
    var filesAvailable: Bool {
        driver == nil ? session.storageReady != false : session.storageReady == true
    }

    /// The toggle in Settings. Turning it on opens the listener on the
    /// device's network addresses (when USB debugging is on in a normal run,
    /// or directly in Recovery using host-key authentication); turning it off,
    /// USB debugging going off in a normal run, or the run ending or restarting
    /// closes it. It lasts for this run only; `keepAdbOverNetwork` turns it on
    /// again at the next boot, and turning it off by hand in a normal run
    /// clears that too.
    func setAdbOverNetwork(_ on: Bool) {
        guard capabilities.adbOverNetwork else { return }
        guard on else {
            // Recovery offers no Start with Android: its switch leaves the choice.
            if phase != .running(.recovery) { guest?.keepAdbOverNetwork = false }
            adbKeeper?.cancel()
            stopAdbOverNetwork()
            return
        }
        let isRecovery: Bool
        switch phase {
        case .running(.normal): isRecovery = false
        case .running(.recovery): isRecovery = true
        default: return
        }
        guard !session.adb, adbOverNetworkAvailable else { return }
        let loopbackOnly = isRecovery && session.recoveryAdbScope == .loopbackOnly
        do {
            try driver?.startAdbOverNetwork(authenticateWithHostKey: isRecovery, loopbackOnly: loopbackOnly)
        } catch {
            session.adbProblem = AdbNetworkMessages.cannotStart(error)
            return
        }
        withAnimation(.snappy) {
            session.adb = true
            session.adbProblem = nil
            session.adbAddress =
                loopbackOnly
                ? nil
                : (driver?.localNetworkAddress() ?? (driver == nil ? SessionState.previewAddress : nil))
        }
        watchAdbOverNetwork()
    }

    /// Switches Recovery's ADB forwarding between loopback-only (`127.0.0.1`)
    /// and local network (`0.0.0.0`), restarting any active listener so the
    /// bind address and existing connections update immediately.
    func setRecoveryAdbScope(_ scope: AdbBindScope) {
        guard session.recoveryAdbScope != scope else { return }
        let wasOn = session.adb
        if wasOn { stopAdbOverNetwork() }
        session.recoveryAdbScope = scope
        if wasOn, case .running(.recovery) = phase {
            setAdbOverNetwork(true)
        }
    }

    /// The listener ended on its own, which iOS can do to a listening socket
    /// while the application is suspended: while the switch is on and the
    /// guest runs, it is opened again once the application is active, with the
    /// connections already made. When that cannot be done the switch goes off
    /// and says why, as a start that failed does. The driver decides whether
    /// the run still lives and its guest is awake, in the one step that opens
    /// the listener: the model's own phase is told of a run's end later than
    /// the runtime's thread publishes it.
    func reopenAdbListenerIfLost() {
        guard session.adb, applicationActive, case .running = phase, let driver, !driver.adbListening
        else { return }
        do {
            _ = try driver.reopenAdbOverNetwork()
        } catch {
            stopAdbOverNetwork()
            session.adbProblem = AdbNetworkMessages.cannotStart(error)
        }
    }

    /// Whether ADB over network turns itself on at every boot of Android.
    var keepsAdbOverNetwork: Bool { guest?.keepAdbOverNetwork ?? false }

    /// Opens Settings at the ADB over network section, over the running
    /// Android that the alert spoke of. Settings can be refused
    /// (`refusesSheets`), and then no scroll is left for one opened later.
    func openAdbSettings() {
        guard case .running(.normal) = phase else { return }
        sessionSettingsOpen = true
        if sessionSettingsOpen { settingsScrollRequest = "developer" }
    }

    /// Start with Android. It takes effect at the next boot: switching it on
    /// opens nothing in this run.
    func setKeepAdbOverNetwork(_ on: Bool) {
        guard capabilities.adbOverNetwork else { return }
        guest?.keepAdbOverNetwork = on
        if !on { adbKeeper?.cancel() }
    }

    /// Android is up. With Start with Android set, asks the guest for its USB
    /// debugging setting until it answers, `adbKeepAttempts` times at most,
    /// and turns ADB over network on when the setting is on. A guest that does
    /// not answer holds each reading to its own limit, so the wait can last
    /// minutes. An answer of off clears the choice (`refreshUsbDebugging`).
    func adbOverNetworkBootFinished() {
        adbKeeper?.cancel()
        guard keepsAdbOverNetwork, driver != nil, capabilities.adbOverNetwork else { return }
        adbKeeper = Task { [weak self] in
            for _ in 0..<(self?.adbKeepAttempts ?? 0) {
                guard let self, !Task.isCancelled else { return }
                if session.adb { return }
                await refreshUsbDebugging()
                // Switched off, or the run ended, while the setting was read.
                guard !Task.isCancelled, keepsAdbOverNetwork, case .running(.normal) = phase, spacePause == nil
                else { return }
                if adbOverNetworkAvailable {
                    setAdbOverNetwork(true)
                    if session.adb {
                        alert = AppAlert(
                            title: AdbStartupWords.title, message: AdbStartupWords.message, opensAdbSettings: true)
                    }
                    return
                }
                try? await Task.sleep(for: adbKeepStep)
            }
        }
    }

    /// Closes the listener and switches the toggle off.
    func stopAdbOverNetwork() {
        adbWatcher?.cancel()
        adbWatcher = nil
        driver?.stopAdbOverNetwork()
        withdrawAdbAlert()
        guard session.adb || session.adbAddress != nil else { return }
        withAnimation(.snappy) {
            session.adb = false
            session.adbAddress = nil
        }
    }

    /// The alert that ADB over network is on, shown or waiting its turn, goes:
    /// it no longer holds, and its button belongs to the run it was said in.
    private func withdrawAdbAlert() {
        guard alerts.contains(where: \.opensAdbSettings) else { return }
        alerts.removeAll(where: \.opensAdbSettings)
        if alerts.isEmpty { alertsAnswered() }
    }

    /// The run is over or starts again: nothing about the guest's settings
    /// holds for the next one.
    private func endAdbOverNetwork() {
        adbKeeper?.cancel()
        stopAdbOverNetwork()
        session.recoveryAdbScope = .loopbackOnly
        session.usbDebugging = nil
        session.storageReady = nil
        session.adbProblem = nil
        session.oldApps.reset()
    }

    /// The address a computer connects to, which changes with the network.
    /// The preview keeps the one it was given.
    func refreshAdbAddress() {
        guard session.adb, let driver else { return }
        if case .running(.recovery) = phase, session.recoveryAdbScope == .loopbackOnly {
            if session.adbAddress != nil { session.adbAddress = nil }
            return
        }
        let address = driver.localNetworkAddress()
        if session.adbAddress != address { session.adbAddress = address }
    }

    /// Reads the guest's USB debugging setting. ADB over network ends when
    /// it is off, and Start with Android is cleared.
    func refreshUsbDebugging() async {
        // A guest paused for space is not asked: a connection waits for it.
        guard capabilities.adbOverNetwork, let driver, case .running(.normal) = phase,
            spacePause == nil, !readingUsbDebugging
        else { return }
        readingUsbDebugging = true
        defer { readingUsbDebugging = false }
        let current = session
        let value = await driver.usbDebugging()
        guard session === current, case .running(.normal) = phase, let value else { return }
        if current.usbDebugging != value { current.usbDebugging = value }
        if !value {
            if keepsAdbOverNetwork { guest?.keepAdbOverNetwork = false }
            if current.adb { stopAdbOverNetwork() }
        }
    }

    /// Reads whether Android has its internal storage up, until it has: once
    /// it is, it stays up for the run.
    func refreshStorage() async {
        guard let driver, case .running(.normal) = phase, spacePause == nil, !readingStorage,
            session.storageReady != true
        else { return }
        readingStorage = true
        defer { readingStorage = false }
        let current = session
        let value = await driver.storageReady()
        guard session === current, case .running(.normal) = phase, let value else { return }
        if current.storageReady != value { current.storageReady = value }
        // The file browser's check is the moment Android is up for the apps too.
        await listOldAppsOnce()
    }

    /// While Settings is open: the address and the settings, read again every
    /// few seconds until the sheet goes and the task is cancelled. The two
    /// readings are independent, so the file browser's storage check never
    /// waits for the USB debugging one.
    func watchSettings() async {
        let reader = settingsOpened()
        defer { settingsClosed(reader) }
        while !Task.isCancelled {
            refreshAdbAddress()
            async let debugging: Void = refreshUsbDebugging()
            async let storage: Void = refreshStorage()
            // A listing that got no answer is asked again while Settings is open.
            async let oldApps: Void = listOldAppsOnce()
            // The screen reader's switch follows a change made in Android meanwhile.
            async let screenReader: Void = refreshScreenReader()
            _ = await (debugging, storage, oldApps, screenReader)
            try? await Task.sleep(for: .seconds(3))
        }
    }

    /// While ADB over network is on and Settings is closed, the address is
    /// read every few seconds and the setting every ten, so that turning
    /// USB debugging off in the guest turns this off too.
    private func watchAdbOverNetwork() {
        adbWatcher?.cancel()
        guard driver != nil else { return }
        adbWatcher = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: self?.adbWatchInterval ?? .seconds(2))
                guard let self, !Task.isCancelled else { return }
                tick += 1
                refreshAdbAddress()
                if tick % 5 == 0 { await refreshUsbDebugging() }
            }
        }
    }

    // MARK: Android operations

    /// Runs one of Android's operations behind the busy overlay: Settings
    /// has dismissed, the overlay covers the screens, and a Cancel button
    /// stops it. `work` reports through the update closure and throws
    /// `CancellationError` when the person cancelled; any other error is an
    /// alert. `finished` runs once the overlay has gone. With `ending`, the
    /// overlay stays up instead and says how the operation ended (its words
    /// on success; `failure` and the error's on failure) until the person
    /// closes it; cancelling takes the overlay away, except that an operation
    /// which returns its outcome after the cancel (an install whose app was in
    /// by then) shows that outcome.
    ///
    /// `failed` says how a failure ends instead of the alert, for a task
    /// started from a sheet, where an alert of the screens could not show.
    /// `finished` does not run for a cancelled operation.
    func runOperation<Output: Sendable>(
        _ state: BusyState, failure: String,
        cancellable: Bool = true,
        ending: ((Output) -> BusyWords)? = nil,
        failed: (@MainActor (String) -> Void)? = nil,
        _ work: @escaping @MainActor (@escaping @Sendable (BusyUpdate) -> Void) async throws -> Output,
        finished: @escaping @MainActor (Output) -> Void = { _ in }
    ) {
        guard busy == nil else { return }
        operationEpoch += 1
        let epoch = operationEpoch
        operationCancelled = false
        var state = state
        if cancellable {
            state.cancel = BusyCancel { [weak self] in self?.cancelOperation() }
        }
        busy = state
        operation = Task { [weak self] in
            guard let self else { return }
            var result: Output?
            var failureWords: String?
            do {
                result = try await work { update in
                    Task { @MainActor in self.apply(update, epoch: epoch) }
                }
            } catch is CancellationError {
            } catch {
                if operationEpoch == epoch {
                    if ending == nil {
                        if let failed {
                            failed(error.localizedDescription)
                        } else {
                            alert = AppAlert(title: failure, message: error.localizedDescription)
                        }
                    } else {
                        failureWords = error.localizedDescription
                    }
                }
            }
            // The run ending, or a restart, took the operation over already.
            guard operationEpoch == epoch else { return }
            operation = nil
            if let ending, let result {
                let words = ending(result)
                busy = ended(title: words.title, detail: words.detail, style: words.style)
            } else if ending != nil, let failureWords {
                busy = ended(title: failure, detail: failureWords, failed: true)
            } else {
                busy = nil
            }
            // A cancelled operation hands nothing on, even when its work
            // finished before it saw the cancel.
            if ending == nil, let result, !operationCancelled { finished(result) }
        }
    }

    /// The overlay of an operation that is over: how it ended, and the button
    /// that closes it.
    private func ended(title: String, detail: String, failed: Bool) -> BusyState {
        ended(title: title, detail: detail, style: failed ? .failure : .success)
    }

    private func ended(title: String, detail: String, style: BusyResult.Style) -> BusyState {
        BusyState(
            title: title, detail: detail,
            result: BusyResult(style: style, dismiss: BusyCancel { [weak self] in self?.busy = nil })
        )
    }

    private func apply(_ update: BusyUpdate, epoch: Int) {
        guard epoch == operationEpoch, !operationCancelled, busy != nil else { return }
        // The new value is worked out before the write: reading `busy` while
        // writing through it is an overlapping access.
        if let progress = update.progress, let current = busy {
            busy?.progress = max(current.progress ?? 0, progress)
        }
        if let detail = update.detail { busy?.detail = detail }
        if update.cancellable == false { busy?.cancel = nil }
        if update.cancellable == true, busy?.cancel == nil, busy?.result == nil {
            busy?.cancel = BusyCancel { [weak self] in self?.cancelOperation() }
        }
    }

    /// The overlay's Cancel: the operation stops and cleans up while the
    /// overlay stays, so the session returns with nothing left behind.
    private func cancelOperation() {
        guard operation != nil, !operationCancelled else { return }
        operationCancelled = true
        busy?.cancel = nil
        busy?.detail = String(localized: "Cancelling\u{2026}")
        operation?.cancel()
    }

    /// The guest ended or restarted under an operation: its stream is gone
    /// with the boot, so the overlay goes and no alert is raised over the
    /// screen that says the guest stopped.
    private func abandonOperation() {
        // The words of a finished operation belong to the run that ended.
        if operation == nil, busy?.result != nil { busy = nil }
        guard operation != nil else { return }
        operationEpoch += 1
        operation?.cancel()
        operation = nil
        finishLegacyInstallQuestion(nil)
        busy = nil
    }

    /// Create bug report: Settings has dismissed. Android collects its report
    /// (minutes, under emulation) and the finished zip goes to the share
    /// sheet, where Save to Files is one of the actions.
    func createBugReport() {
        guard canCreateBugReport else { return }
        runOperation(
            Self.bugReportState, failure: Self.bugReportFailure, bugReportWork(),
            finished: { [weak self] file in self?.share(file) }
        )
    }

    /// The overlay of a bug report under way, the same wherever it is asked for.
    static let bugReportState = BusyState(
        title: String(localized: "Creating bug report"),
        detail: String(localized: "This can take several minutes."), progress: 0
    )
    static let bugReportFailure = String(localized: "Bug report not created")

    /// A normal session of a runtime that can make a bug report, with the
    /// guest's one adb channel free.
    var canCreateBugReport: Bool {
        capabilities.bugReport && fileBrowser?.busy != true
            && {
                if case .running(.normal) = phase { return true }
                return false
            }()
    }

    /// What making a bug report does, whoever asks for it: Android's report,
    /// and the host's records and the guest's counters inside it.
    func bugReportWork() -> @MainActor (@escaping @Sendable (BusyUpdate) -> Void) async throws -> URL {
        let root = rootReportEntry()
        let location = locationReportEntry()
        let entitlements = EntitlementReport.entry(host.memoryEntitlements)
        let faceID = faceIDReport.entry()
        return {
            [driver, diagnosticsDirectory, metricKitDirectory, diagnosticsContainers, plays = playsBugReport] update in
            let file =
                if let driver, !plays {
                    try await driver.createBugReport(update: update)
                } else {
                    try await Self.playBugReport(update)
                }
            // The host's records and the guest's counters travel inside
            // Android's own report.
            if let diagnosticsDirectory {
                let stalls = await driver?.guestStallFiles() ?? []
                let guest = stalls + [root, location, entitlements, faceID].compactMap { $0 }
                let earlierRun = driver?.retiredAnEarlierRun ?? false
                _ = await Task.detached(priority: .userInitiated) {
                    BugReportAttachments.attach(
                        to: file, from: diagnosticsDirectory, containers: diagnosticsContainers, guest: guest,
                        includingEarlierRun: earlierRun, metricKit: metricKitDirectory)
                }.value
            }
            // A cancel that came as the report finished: nobody takes the file.
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: file)
                throw CancellationError()
            }
            return file
        }
    }

    /// Opens the share sheet on a finished report; false when there is no
    /// window to show it. A test puts its own here.
    var presentShare: (URL, @escaping @MainActor () -> Void) -> Bool = { file, finished in
        BugReportSharing.present(file, finished: finished)
    }

    /// The report is deleted on every outcome of the sheet.
    private func share(_ file: URL) {
        // A sheet asked for in this very turn is not up yet, and UIKit would
        // refuse it under the share sheet (`refusesSheets`).
        if !PresentedAlert.sheetOrAlertIsPresented { closeSheets() }
        shareCameOverAlert = PresentedAlert.isUp
        shareSheetUp = true
        let shown = presentShare(file) { [weak self] in
            self?.shareSheetUp = false
            try? FileManager.default.removeItem(at: file)
        }
        if !shown {
            shareSheetUp = false
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// The preview's report: the same steps on the same overlay, ending in
    /// the share sheet with a small file.
    static func playBugReport(_ update: @Sendable (BusyUpdate) -> Void) async throws -> URL {
        for step in 1...36 {
            try await Task.sleep(for: .milliseconds(100))
            update(BusyUpdate(progress: Double(step) / 36 * 0.9))
        }
        update(BusyUpdate(progress: 0.9, detail: String(localized: "Copying the report\u{2026}")))
        for step in 1...8 {
            try await Task.sleep(for: .milliseconds(100))
            update(BusyUpdate(progress: 0.9 + 0.1 * Double(step) / 8))
        }
        try FileManager.default.createDirectory(at: BugReportStaging.directory, withIntermediateDirectories: true)
        let file = BugReportStaging.directory.appendingPathComponent("bugreport-preview.zip")
        #if FEEDBACK_MAIL
        // A small made-up report the Send feedback viewer can read.
        try SendFeedbackSampleReport.write(to: file)
        #else
        // An empty zip: its end-of-central-directory record.
        try Data([0x50, 0x4B, 0x05, 0x06] + [UInt8](repeating: 0, count: 18)).write(to: file)
        #endif
        return file
    }

    /// What the hosted tests put in place of the picked file's access, to see
    /// when it is held.
    @ObservationIgnored
    var accessPickedFileStub: (@MainActor (URL) -> (@MainActor () -> Void))?

    /// Starts the access that a picked file's URL carries and returns what
    /// ends it.
    private func accessPickedFile(_ url: URL) -> @MainActor () -> Void {
        if let accessPickedFileStub { return accessPickedFileStub(url) }
        guard url.startAccessingSecurityScopedResource() else { return {} }
        return { url.stopAccessingSecurityScopedResource() }
    }

    /// Install APK: `url` is what the Files picker returned. Settings has
    /// dismissed and the install runs behind the overlay, which stays up at the
    /// end with how it went until the person closes it. A file that is not an
    /// .apk, .apks, .xapk or .apkm, or is an .apk that Android cannot take by
    /// its size, is refused on the same overlay, at once; an archive of an
    /// app's parts is read, and refused or installed, by the operation. The
    /// file's security scope is held to the end of the install. `staged` is the
    /// folder of ours that holds a copy the picker made: it is removed at each
    /// refusal and when the install is over, across Install anyway too.
    func installPicked(_ url: URL, staged: PickedFolder? = nil) {
        guard busy == nil else { return }
        guard fileBrowser?.busy != true else {
            alert = AppAlert(
                title: Self.installFailure,
                message: String(localized: "Wait for the file transfer to finish, then install the app."))
            return
        }
        let name = url.lastPathComponent
        if let refusal = InstallRefusal(fileName: name) {
            busy = ended(title: Self.installFailure, detail: refusal.message, failed: true)
            return
        }
        let endAccess = accessPickedFile(url)
        // The size here is what the picker can say: an iCloud file that is not
        // down has none yet, and the install reads the real one when it has
        // the file.
        let size = UInt64(max((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0, 0))
        // The size limit is an .apk's: an archive may be larger, and each APK
        // inside it is held to the limit by the operation.
        if InstallRefusal.isPlainApk(fileName: name), let refusal = InstallRefusal(sizeBytes: size) {
            endAccess()
            busy = ended(title: Self.installFailure, detail: refusal.message, failed: true)
            return
        }
        let detail = size > 0 ? MixedDirectionText.line([name, Formats.size(bytes: size)]) : name
        runOperation(
            BusyState(title: String(localized: "Installing app"), detail: detail, progress: 0),
            failure: Self.installFailure,
            ending: { (result: ApkInstallResult) in result.outcome.words(fileName: name, oldAppHint: result.oldAppHint)
            },
            { [driver] update in
                defer {
                    endAccess()
                    staged?.discard()
                }
                let end = try await self.installAskingAboutLegacyApps(detail: detail) { bypass, update in
                    if let driver {
                        return try await driver.installApk(at: url, bypassLowTargetSdkBlock: bypass, update: update)
                    } else {
                        try await self.playInstall(bypassLowTargetSdkBlock: bypass, update)
                        return self.previewInstallOutcome
                    }
                }
                // The app is in. Old app compatibility lists it if it applies; after an
                // Install anyway of an app built for an Android before 4.0 the result
                // says where the switch is, when the listing names the app the install added.
                var hint = false
                if let before = end.oldAppsBefore {
                    hint = await self.installAddedOldApp(listedBefore: before)
                } else {
                    Task { await self.refreshOldApps() }
                }
                // The app is in Android's list now: the apps Andarium offers follow it.
                Task { await self.refreshAndroidApps(afterAChange: true) }
                // 100% for a moment, then the result. Nothing is left to stop, so
                // the Cancel that came back for an app's data goes.
                update(BusyUpdate(progress: 1, cancellable: false))
                try? await Task.sleep(for: .milliseconds(500))
                return ApkInstallResult(outcome: end.outcome, oldAppHint: hint)
            }
        )
    }

    /// The install, as `LegacyInstallFlow` has it: the ordinary attempt first,
    /// which is exactly what Install APK always did. When Android refuses the
    /// app for the version it was built for, and only then, the person is
    /// asked; "Install anyway" sends the same file again with the package
    /// manager's flag, once, and Cancel ends the install as a cancelled one.
    /// The file's security scope is the caller's and spans the question; each
    /// attempt reads the file and checks the room afresh.
    private func installAskingAboutLegacyApps(
        detail: String,
        attempt: (_ bypassLowTargetSdkBlock: Bool, _ update: @escaping @Sendable (BusyUpdate) -> Void) async throws ->
            ApkInstallOutcome
    ) async throws -> LegacyInstallEnd {
        let epoch = operationEpoch
        var flow = LegacyInstallFlow()
        var outcome = ApkInstallOutcome.installed
        var oldAppsBefore: [OldApp]?
        while true {
            switch flow.step {
            case let .attempt(bypass):
                installAttemptTag += 1
                let tag = installAttemptTag
                let update: @Sendable (BusyUpdate) -> Void = { update in
                    Task { @MainActor in
                        guard self.installAttemptTag == tag else { return }
                        self.apply(update, epoch: epoch)
                    }
                }
                do {
                    outcome = try await attempt(bypass, update)
                    flow.attemptEnded(.installed)
                } catch let refused as LegacyApkRefused {
                    flow.attemptEnded(.tooOldTarget(refused.target))
                }
            case let .ask(target):
                // The file is not being sent while the person thinks: the
                // overlay says which file. Its Cancel stays, though the alert
                // covers it: an alert that cannot present (another one, or
                // a popover, is in its way) must not leave the install with
                // no way out. That Cancel closes the question too.
                installAttemptTag += 1
                busy?.cancel = BusyCancel { [weak self] in self?.cancelOperation() }
                busy?.detail = detail
                guard let installAnyway = await askAboutLegacyInstall(target) else {
                    flow.stopped()
                    continue
                }
                flow.answered(installAnyway: installAnyway)
                if installAnyway {
                    // The bar starts over for the second attempt.
                    busy?.progress = 0
                    // An app built for an Android before 4.0 may be one Old app
                    // compatibility lists: the listing as the file goes again is what
                    // the listing after it is compared with.
                    if OldAppInstallHint.isOldTarget(target) { oldAppsBefore = await oldAppsBeforeInstall() }
                }
            case let .finished(ending):
                switch ending {
                case .installed: return LegacyInstallEnd(outcome: outcome, oldAppsBefore: oldAppsBefore)
                case .cancelled: throw CancellationError()
                // Today only a second too-old refusal ends this way, and
                // `ApkInstall` words one of those as an ordinary failure
                // itself, so these are the same words. A later route to
                // `.failed` for another cause needs words of its own: these
                // would name the wrong one.
                case .failed:
                    throw AdbFailure(message: PackageInstallMessages.message(forCode: PackageInstallAnswer.tooOldCode))
                }
            }
        }
    }

    /// Opens the question and waits for the answer: true for Install anyway,
    /// false for Cancel, nil when the install was stopped meanwhile (the guest
    /// ended, or the task was cancelled), which takes the question away.
    private func askAboutLegacyInstall(_ target: LegacyTarget) async -> Bool? {
        guard !Task.isCancelled else { return nil }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool?, Never>) in
                finishLegacyInstallQuestion(nil)
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                legacyInstallAnswer = continuation
                legacyInstallQuestion = LegacyInstallQuestion(target: target)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finishLegacyInstallQuestion(nil) }
        }
    }

    /// The alert's buttons.
    func answerLegacyInstall(installAnyway: Bool) {
        finishLegacyInstallQuestion(installAnyway)
    }

    private func finishLegacyInstallQuestion(_ answer: Bool?) {
        legacyInstallQuestion = nil
        let continuation = legacyInstallAnswer
        legacyInstallAnswer = nil
        continuation?.resume(returning: answer)
    }

    /// The title of an install that did not happen.
    static let installFailure = String(localized: "App not installed")

    /// The Files picker of Install APK or of the file browser's Import failed:
    /// the person is told, where nothing would otherwise happen. Settings,
    /// which both pickers are in, shows it over itself (`SessionSettingsSheet`):
    /// an alert of the screens beneath it would close the sheet to be shown.
    func documentPickerFailed(_ error: Error, title: String) {
        documentPickerProblem = AppAlert(title: title, message: error.localizedDescription)
    }

    /// What one attempt of the preview's install does instead of
    /// `playInstall`, for a preview that plays how the install can end.
    @ObservationIgnored
    var previewInstallAttempt:
        (@Sendable (_ bypassLowTargetSdkBlock: Bool, _ update: @Sendable (BusyUpdate) -> Void) async throws -> Void)?
    /// How the preview's install ends; an install ends as installed by default.
    @ObservationIgnored
    var previewInstallOutcome = ApkInstallOutcome.installed
    /// The list of old apps the preview and a UI test's probe session play,
    /// in place of the runtime's (`ScriptedOldApps`).
    @ObservationIgnored
    var scriptedOldApps: (any OldAppsSource)?
    /// Android's apps and the way to open one that a preview or a UI test's
    /// probe session plays in place of the runtime's (`ScriptedAndroidApps`).
    @ObservationIgnored
    var scriptedAndroidApps: (any AndroidAppsSource)?
    #if DEBUG || ANDARIUM_PREVIEW
    /// The port forwarding a preview or a UI test's probe session plays in
    /// place of the runtime's (`ScriptedPortForwarding`); not in a Release app.
    @ObservationIgnored
    var scriptedPortForwarding: ScriptedPortForwarding?
    /// The device search a preview or a test plays in place of the runtime's.
    @ObservationIgnored
    var scriptedLocalDiscovery: ScriptedLocalDiscovery?
    #endif
    /// The device search's row shows, so its permission is watched.
    @ObservationIgnored
    var localDiscoveryRowShown = false
    /// Andarium is in the background, where nothing is watched.
    @ObservationIgnored
    var localDiscoveryInBackground = false
    /// The runtime's check at the latest return to the front, which a test waits for.
    @ObservationIgnored
    var portForwardingCheck: Task<Void, Never>?
    /// Checks sent to the runtime that have not come back: a list or a page
    /// that appears while one is out does not send another.
    @ObservationIgnored
    var portForwardingChecksOut = 0
    /// A change was sent to the runtime and its answer has not been saved. It
    /// lasts across the session that sent it: Android's restart and a power off
    /// replace the session, not the runtime's request.
    @ObservationIgnored
    var portForwardingRequestOut = false
    /// What an erase or a snapshot restore awaits: the answer of the request
    /// that is out, saved (`settlePortForwardingRequest`).
    @ObservationIgnored
    var portForwardingSettleWaiters: [CheckedContinuation<Void, Never>] = []
    /// A run started while a request was out: the forwards are handed over once
    /// that request's answer is saved, so the runtime holds the saved list.
    @ObservationIgnored
    var portForwardingHandOverWaits = false
    /// The iPad-app host a test plays in place of this process's
    /// (`padAppHost`).
    @ObservationIgnored
    var playedPadAppHost: IPadAppHost?
    /// A UI test's probe session makes the preview's bug report (`playBugReport`) though a runtime is
    /// there: its guest is none.
    @ObservationIgnored
    var playsBugReport = false

    private func playInstall(bypassLowTargetSdkBlock: Bool, _ update: @Sendable (BusyUpdate) -> Void) async throws {
        if let previewInstallAttempt {
            try await previewInstallAttempt(bypassLowTargetSdkBlock, update)
            return
        }
        try await Self.playInstall(update)
    }

    /// The preview's install: the file goes over, the guest takes its time.
    private static func playInstall(_ update: @Sendable (BusyUpdate) -> Void) async throws {
        for step in 1...20 {
            try await Task.sleep(for: .milliseconds(100))
            update(BusyUpdate(progress: Double(step) / 20 * 0.8))
        }
        update(
            BusyUpdate(
                detail: String(localized: "The virtual machine is installing the app\u{2026}"), cancellable: false))
        try await Task.sleep(for: .milliseconds(1200))
    }

    // MARK: Recovery operations

    static let recoveryActionFailure = String(localized: "Recovery command failed")
    static let recoveryLogFailure = String(localized: "Recovery log not saved")

    /// Reboots Recovery to Android or back into Recovery.
    func rebootRecovery(to target: RecoveryRebootTarget) {
        guard busy == nil, case .running(.recovery) = phase,
            capabilities.offersRecoveryActions(in: .recovery)
        else { return }
        guard let driver else {
            restart()
            if target == .recovery { bootTracker.noteRecovery() }
            return
        }
        let controlWait = recoveryControlWaitLimit
        let dropWait = recoveryDropWaitLimit
        let title =
            target == .system
            ? String(localized: "Rebooting to Android")
            : String(localized: "Rebooting to Recovery")
        // No Cancel: Recovery carries the request out from the moment it is written, and closing the
        // stream cannot recall it. The exchange is bounded (`GuestAdb`), and so is the wait after it.
        runOperation(
            BusyState(title: title, detail: String(localized: "Waiting for Recovery\u{2026}"), progress: nil),
            failure: Self.recoveryActionFailure,
            cancellable: false,
            ending: { (outcome: RecoveryControlOutcome) in
                let detail =
                    outcome == .connectionDropped
                    ? String(localized: "The connection closed before Recovery replied. Check the Recovery screen.")
                    : String(localized: "Recovery didn\u{2019}t restart in time. Check the Recovery screen.")
                return BusyWords(title: String(localized: "Result unknown"), detail: detail, style: .warning)
            },
            { _ in
                let outcome = try await driver.rebootFromRecovery(to: target)
                try await Task.sleep(for: outcome == .connectionDropped ? dropWait : controlWait)
                return outcome
            }
        )
    }

    /// Powers off the Recovery session via ADB.
    func powerOffRecovery() {
        guard busy == nil, case .running(.recovery) = phase,
            capabilities.offersRecoveryActions(in: .recovery)
        else { return }
        guard let driver else {
            powerOff()
            return
        }
        let controlWait = recoveryControlWaitLimit
        let dropWait = recoveryDropWaitLimit
        // No Cancel, as for a reboot.
        runOperation(
            BusyState(
                title: String(localized: "Powering off Recovery"),
                detail: String(localized: "Waiting for Recovery\u{2026}"),
                progress: nil),
            failure: Self.recoveryActionFailure,
            cancellable: false,
            ending: { (outcome: RecoveryControlOutcome) in
                let detail =
                    outcome == .connectionDropped
                    ? String(localized: "The connection closed before Recovery replied. Check the Recovery screen.")
                    : String(localized: "Recovery didn\u{2019}t power off in time. Check the Recovery screen.")
                return BusyWords(title: String(localized: "Result unknown"), detail: detail, style: .warning)
            },
            { _ in
                let outcome = try await driver.powerOffFromRecovery()
                try await Task.sleep(for: outcome == .connectionDropped ? dropWait : controlWait)
                return outcome
            }
        )
    }

    /// Force-stops a hung Recovery session immediately.
    func forceStopRecovery() {
        guard busy == nil, case .running(.recovery) = phase,
            capabilities.offersRecoveryActions(in: .recovery)
        else { return }
        sessionSettingsOpen = false
        guard let driver else {
            runEnded(RunEnd(result: -5, stoppedByUser: true), uptimeSeconds: nil)
            return
        }
        let wait = recoveryControlWaitLimit
        runOperation(
            BusyState(
                title: String(localized: "Stopping Recovery"),
                detail: String(localized: "Stopping the virtual machine\u{2026}"),
                progress: nil),
            failure: Self.recoveryActionFailure,
            cancellable: false,
            ending: { (_: Void) in
                BusyWords(
                    title: String(localized: "Result unknown"),
                    detail: String(
                        localized:
                            "Recovery didn\u{2019}t stop in time. Close Andarium in the App Switcher, then open it again."
                    ),
                    style: .warning)
            },
            { _ in
                // A restart or the run's end may have taken the operation over before it began.
                try Task.checkCancellation()
                driver.stopGuest()
                try await Task.sleep(for: wait)
            }
        )
    }

    /// Makes the file of a Recovery log from what was read for it; a test puts its own here.
    @ObservationIgnored var stageRecoveryLog: @Sendable (RecoveryLogInputs) throws -> URL = {
        try RecoveryLogStaging.stage($0)
    }

    /// Collects masked host and Recovery logs into a text file and shares it. The main actor
    /// reads the values once, as the person asks; masking and writing run on a worker, and not
    /// at all for a collection that a restart or the run's end took over.
    func saveRecoveryLog() {
        guard busy == nil, case .running(.recovery) = phase,
            capabilities.offersRecoveryLog(in: .recovery)
        else { return }
        let identifiers = driver?.guestIdentifiers() ?? .none
        let inputs = RecoveryLogInputs(
            appVersion: system.appVersion, system: system, hostRecord: currentRecoverySessionRecord(),
            guestLogs: RecoveryGuestLogs(), containers: diagnosticsContainers, identifiers: identifiers,
            folder: BugReportStaging.directory)
        let stage = stageRecoveryLog
        runOperation(
            BusyState(
                title: String(localized: "Saving recovery log"),
                detail: String(localized: "Collecting logs from Recovery\u{2026}"),
                progress: nil),
            failure: Self.recoveryLogFailure,
            { [driver, inputs] _ in
                var inputs = inputs
                inputs.guestLogs =
                    if let driver {
                        await driver.recoveryGuestLogs()
                    } else {
                        RecoveryGuestLogs(
                            commandLine: "console=ttyAMA0 kernarium.recovery=1",
                            lastInstall: "/cache/recovery/last_install",
                            recoveryLog: "Starting recovery...\nReady.")
                    }
                // A restart or the run's end that came during the collection took the operation
                // over: nothing is masked or written for it.
                try Task.checkCancellation()
                let file = try await Task.detached(priority: .userInitiated) { [inputs] in
                    try stage(inputs)
                }.value
                if Task.isCancelled {
                    try? FileManager.default.removeItem(at: file)
                    throw CancellationError()
                }
                return file
            },
            finished: { [weak self] file in self?.share(file) }
        )
    }

    /// The record of the boot under way as the Recovery log gives it: one reading of it, bound to
    /// this boot by `BootRecordBinding`, from the file and else from the runtime's own record, and
    /// only while it says the guest is running.
    private func currentRecoverySessionRecord() -> SessionRecord? {
        guard let bootRecord else { return nil }
        var record = diagnosticsDirectory.flatMap {
            bootRecord.read(at: $0.appendingPathComponent(BugReportAttachments.sessionRecord)).record
        }
        if record?.running != true {
            record = driver?.currentSessionRecord().flatMap { bootRecord.current(.present($0)).record }
        }
        guard let record, record.running else { return nil }
        return record
    }

    /// Starts the guest in `mode`. Start on an update that did not finish
    /// tries the update again. The start carries any storage growth the
    /// person chose: the lifecycle applies it as the start begins, and the
    /// guest is saved with the new capacity before the runtime, which grows
    /// the data disk in every kind of start, is handed it. A snapshot
    /// operation under way is not a reason to say anything: the start is
    /// ignored, as the screens offer none while one runs (`snapshotGate`); a
    /// rename is not one, and the start waits for it.
    func start(_ mode: StartMode, withoutRoot: Bool = false, safeMode: Bool = false) {
        // What a root action captured belongs to this start, or to none.
        let rootCaptured = rootActionCapture
        rootActionCapture = nil
        // Home's call to StikDebug is waiting for a debugger: no start goes
        // while it does, and nothing is written for one (`startWaitsForStikDebug`).
        guard !jitCoordinator.startWaitsForStikDebug else { return }
        guard !carriesNoSystem else { return }
        guard !snapshotActivity.holdsGuestFiles else { return }
        guard settleUnfinishedErase() else { return }
        // A pause of root decided from the previous session's record and not
        // saved yet is settled first: the run's own record replaces that one.
        // Without it saved, no run begins (the alert says why).
        saveRootStateIfPending()
        guard !rootStateUnsaved else { return }
        switch lifecycle.start(mode, host: host, plan: plan) {
        case let .allowed(kind):
            // A start that ends before the runtime ran gives the root choices
            // back as they were (`runEnded`).
            rootBeforeStart = rootCaptured ?? guest?.root
            // A request to open an Android app that waited for this answer starts with it.
            androidAppsPersonStarted()
            restoredSnapshot = nil
            snapshots.cancelReads()
            frozenBootStage = nil
            bootTracker = BootTracker()
            bootStartedUnfinished = driver?.firstBootPending() ?? false
            beginLocationRun()
            // Whether this start asks for the Magisk ramdisk. Nothing of it is
            // saved: which ramdisk a boot used is the runtime's record of that
            // boot (`SessionRecord.ramdisk`).
            let rooted =
                guest?.bootsRooted(
                    mode: mode, releaseCarriesRoot: rootAvailable, withoutRootOnce: withoutRoot) ?? false
            let reading = clock()
            slowStart.begin(at: reading, kind: kind, firstBootPending: bootStartedUnfinished, rooted: rooted)
            startTimeline = StartTimeline(at: reading)
            // The record the file holds now is not the run's: the runtime rewrites it for the run, after this.
            bootRecord = BootRecordBinding(
                processID: Int(ProcessInfo.processInfo.processIdentifier),
                recordAtStart: diagnosticsDirectory.flatMap {
                    SessionRecord.read(at: $0.appendingPathComponent(BugReportAttachments.sessionRecord))
                })
            preparingDisk = false
            diskProgress = nil
            preparingJit = false
            if case let .update(from, _) = plan { bootFrom = from } else { bootFrom = nil }
            rootAppInstalling = false
            bootRun &+= 1
            // A safe start is a start with Magisk's ramdisk, with its modules off.
            let safe = rooted && safeMode
            safeBootRun = safe ? bootRun : nil
            lastStartWasSafe = safe
            if let current = guest {
                guest?.root.startRooted = rooted
                guest?.root.startSafe = safe
                // "Start without root" is the person's answer to a stopped start.
                if withoutRoot, current.root.attention == .stoppedStart { guest?.root.attention = nil }
            }
            // The runtime holds the stored forwards from the start, so they are
            // installed with the network (`PortForwardingSource`).
            handPortForwardsToRuntime()
            handLocalDiscoveryToRuntime()
            if let driver, var begun = guest {
                // The choices are written before the runtime is handed the
                // start. A start with root whose write failed begins without
                // root (the alert says the settings were not saved). While the
                // runtime's JIT decision is out the write leaves the root
                // choices as they were: the hold is taken first, in the turn
                // of the main actor that the root action's own write is in.
                if driver.releasesRootChoicesAtJitDecision { holdRootChoicesForJitDecision() }
                if !persistNow(), begun.root.startRooted {
                    begun.root.startRooted = false
                    begun.root.startSafe = false
                    guest?.root.startRooted = false
                    guest?.root.startSafe = false
                    safeBootRun = nil
                    lastStartWasSafe = false
                }
                // The debugger attached now is asked for the JIT as the start is
                // accepted: the layout and the disk work that come before the
                // runtime's own check can outlast a debugger that the system
                // ends after about a minute. The start joins this request
                // (`decideStartOnJit`).
                jitCoordinator.askDebugger(for: JitShape(memoryMiB: begun.memoryMiB, processorCount: begun.cores))
                if case .preparing = jit.region { preparingJit = true }
                // What Android is told of the screen's shape at this boot is decided here, before the
                // guest's view lays out: the guest then takes the area the shape gives it from its first
                // frame, and the launch makes the kernel argument from it (`edgesBootTelling`).
                let told = edgesToldAtBoot(for: mode)
                edgesBootToldAtStart = told != nil
                edgesRunBegan(told: told)
                driver.begin(guest: begun, mode: mode, kind: kind)
            }
        case let .lowSpace(neededBytes, _):
            startBlockedNeededBytes = neededBytes
            startBlocked = true
        // The screens offer no start the plan refuses (`StartPlan.allowsStart`),
        // so one that arrives anyway, from a keyboard or a launch, is ignored
        // without a message: Home already says what the guest waits for.
        case .unfinishedUpdate, .blocked: break
        case .needsNewerChip:
            alert = AppAlert(
                title: DeviceRequirement.title, message: DeviceRequirement.explanation(deviceName: host.name))
        case .noGuest: break
        case .relaunchRequired: break
        }
    }

    func finishBoot(_ started: BootKind) {
        // A guest that booted its recovery image on its own (a reboot into
        // recovery from the shell, Android's rescue after a loop of failed
        // boots) is the session the launch's recovery mode makes; its way
        // back, the recovery's reboot, is a restart into a normal session.
        let kind = bootTracker.recovery ? BootKind.recovery : started
        let firstStart = plan == .firstStart
        lifecycle.finishBoot(kind)
        rootBootFinished(kind)
        // The display lets touches through to Android's screen reader only
        // while it is on, so a run under VoiceOver reads it as soon as Android
        // is up and goes on reading; without VoiceOver Settings reads it when
        // it opens. Whether to turn it on is the person's to say, on the card.
        if kind != .recovery { screenReaderBootFinished() }
        if driver != nil {
            persistNow()
            // Android is up: the old apps are listed once, with Settings closed.
            listOldAppsAtStart()
        } else if kind != .recovery {
            // The preview plays the instance too: the first start sets
            // Android up, and an update or a retry ends.
            plan = .normal
            if firstStart {
                sessionPreset.guestScreen = .setup
                guest?.usedBytes = UInt64(2.1 * Double(Limits.bytesPerGiB))
            }
        }
        // A request to open an Android app that started this boot opens now,
        // and the app list is brought up to date once the guest has settled.
        androidAppsBootFinished(recovery: kind == .recovery)
        // The forwards bound with the network: what each does is read now.
        portForwardingBootFinished()
        if kind != .recovery { adbOverNetworkBootFinished() }
    }

    func powerOff() {
        runEnded(RunEnd(result: 0), uptimeSeconds: nil)
    }

    func fail(_ end: RunEnd = RunEnd(result: -11), uptimeSeconds: Int? = 2530) {
        runEnd = end
        runUptimeSeconds = uptimeSeconds
        lifecycle.fail()
    }

    /// The runtime's run returned: the guest powered off, or stopped for a
    /// reason the failure screen reports.
    func runEnded(_ end: RunEnd, uptimeSeconds: Int?) {
        runEngine = nil
        runOnJit = nil
        androidAppsRunEnded()
        abandonOperation()
        // Settings goes with the run's screen and SwiftUI writes nothing back to its flag, which would keep it shut in
        // the next run. No key bar is left to take VoiceOver's focus back.
        sessionSettingsOpen = false
        displayCovered()
        fileBrowser?.reset()
        endAdbOverNetwork()
        endTextMessageSession()
        spacePause = nil
        graphicsNotice = GraphicsNotice()
        graphicsReclaim.reset()
        thermalCapWaiting = false
        dismissThermalNotice()
        deviceIsHot = false
        cameraNoticeExpiry?.cancel()
        cameraNoticeExpiry = nil
        cameraNotice.runEnded()
        endLocationRun()
        endClipboardNotice()
        // Whether the runtime could not prepare what the guest runs from, at the first boot of this run: the guest
        // never ran. A restart in place that cannot be prepared follows a boot that did.
        let firstBoot = (bootRecord?.restarts ?? 0) == 0
        let cannotPrepare =
            switch end.cause {
            case .noSpace?, .unpreparedFiles?, .cameraMemory?, .damagedApp?: firstBoot
            case .rootImage?, .outOfMemory?, .setupFailed?, .unsupportedSetup?, .screenNotReady?, .unexplained?, nil:
                false
            }
        // A root image that cannot be used stops the first boot before the guest runs too. What the run decides
        // about root for it stands (`rootRunEnded`), so it is not among the causes above.
        let guestNeverRan = cannotPrepare || (firstBoot && end.cause == .rootImage)
        // The boot that was told Android's shape is over: nothing it told stands. It counts as not completed for the
        // next start (`edgesBootMarker`), unless the guest never ran it: the host would not give its memory, or the
        // start could not be prepared. A start that failed before the runtime armed nothing, and leaves what an
        // earlier boot owes alone.
        if edgesBootToldAtStart {
            edgesBootToldAtStart = false
            edgesLink = EdgesLink()
            if end.memoryRefusedMiB != nil || guestNeverRan { edgesBootMarker?.disarm() }
        }
        runEnd = end
        runUptimeSeconds = uptimeSeconds
        rootAppInstalling = false
        bootRun &+= 1
        // A start whose guest never ran (it ended before the runtime, or could
        // not be prepared) leaves the root choices as its own action found
        // them: the card that offered the answer stands again. A run that
        // began keeps what it decided.
        if cannotPrepare, let captured = rootBeforeRun { guest?.root = captured }
        if end.beforeRuntime || cannotPrepare, let captured = rootBeforeStart { guest?.root = captured }
        rootBeforeStart = nil
        rootBeforeRun = nil
        rootHeldForJitDecision = nil
        if end.poweredOff {
            sheet = nil
            sessionPreset = SessionPreset()
            keyBarRunEnded()
            let showStats = session.showStats
            session = SessionState()
            session.showStats = showStats
            session.portForwarding.busy = portForwardingRequestOut
        }
        lifecycle.phase = end.phase
        lifecycle.grewFromGiB = nil
        // The run changed the data disk: what Home states of the storage is
        // what the disk holds now, not what it held when the guest loaded.
        if let driver { lifecycle.guest?.usedBytes = driver.measuredUsedBytes() }
        // The failure screen says of a failed start with root that it paused Root.
        let rootWasPaused = guest?.root.paused == true
        rootRunEnded(end)
        runEnd.rootPaused = !rootWasPaused && guest?.root.paused == true
        persistNow()
        refreshPlan()
    }

    /// The runtime began to boot the guest again in place for the `count`th time
    /// in this run: the session record of the boot that follows says that
    /// number, and the record of the boot before is not this boot's.
    func guestRestartsCounted(_ count: Int) {
        bootRecord?.restarts = count
    }

    /// Android's own Restart boots the guest again in place. ADB and the
    /// install list belong to the run that ended.
    func restart() {
        androidAppsRunEnded()
        abandonOperation()
        // As at the end of a run: Settings goes with the screen, and its flag with it.
        sessionSettingsOpen = false
        fileBrowser?.reset()
        endAdbOverNetwork()
        endTextMessageSession()
        spacePause = nil
        graphicsNotice = GraphicsNotice()
        graphicsReclaim.reset()
        // The notice was for the screen that restarts, and it was announced
        // for the run, which goes on.
        dismissThermalNotice()
        // Android boots again: a run of its own, with its own location notice.
        beginLocationRun()
        frozenBootStage = nil
        sessionPreset = SessionPreset()
        // The restart is inside the run: the room the key bar took stays, so that Android
        // boots at the size it had, and is asked about its navigation again once it is up. The
        // old shell's tasks and the Volume channel go with the guest that ended.
        var keyBar = session.keyBarRun
        keyBar.guestRestarted()
        keyBarRunEnded()
        let showStats = session.showStats
        session = SessionState()
        session.showStats = showStats
        session.keyBarRun = keyBar
        session.portForwarding.busy = portForwardingRequestOut
        syncKeyBarShowing()
        statisticsMeter = StatsMeter()
        bootTracker = BootTracker()
        rootAppInstalling = false
        bootRun &+= 1
        // A restart before the start finished is the same start; a running
        // session's restart begins a boot of its own.
        var unfinished = false
        if case .booting = phase { unfinished = true }
        lifecycle.restart()
        let reading = clock()
        slowStart.guestRestarted(at: reading, startUnfinished: unfinished)
        startTimeline?.restart(at: reading, startUnfinished: unfinished)
    }

    // MARK: Slow start

    /// The boot screen looked at the clock: puts the notice up once a start
    /// has run for `SlowStart.threshold`. Returns whether it just appeared.
    @discardableResult
    func updateSlowStart() -> Bool {
        guard case .booting = phase else { return false }
        return slowStart.update(at: clock())
    }

    /// The seconds the start under way has run, as the status line and the
    /// notice both show them.
    func bootElapsedSeconds() -> Int {
        slowStart.elapsedSeconds(at: clock())
    }

    /// The notice's Stop button: asks first, because a stop ends the virtual
    /// machine for this launch of the app (`stopStart` does it on the answer).
    func askToStop() {
        guard case .booting = phase, slowStart.began != nil, !slowStart.stopping else { return }
        confirmingStop = true
    }

    /// Ends the start under way: the answer to the dialog. The guest is asked
    /// to write back first and the runtime then ends the run, and `runEnded`
    /// follows; the notice says Stopping the whole time. The
    /// preview, with no runtime, ends it at once as a host stop does.
    func stopStart() {
        confirmingStop = false
        guard case .booting = phase, slowStart.requestStop() else { return }
        if let driver {
            driver.stopGuest()
        } else {
            runEnded(RunEnd(result: -5, stoppedByUser: true), uptimeSeconds: bootElapsedSeconds())
        }
    }

    // MARK: The JIT question

    /// The start is accepted, before it writes its own choices: until the
    /// runtime's JIT decision lets the start go on, the file keeps the root
    /// choices as the start's action found them (`rootHeldForJitDecision`), so
    /// that a process that ends before it leaves them as a Stop does. A start
    /// that changed none of what is saved holds nothing. The caller writes.
    private func holdRootChoicesForJitDecision() {
        func saved(_ root: RootState) -> RootState {
            var root = root
            root.startRooted = false
            root.startSafe = false
            return root
        }
        guard let before = rootBeforeStart, let now = guest?.root, saved(before) != saved(now) else { return }
        rootHeldForJitDecision = before
    }

    /// The decision lets the start go on: the file holds what the start decided.
    func releaseRootChoicesAfterJitDecision() {
        guard rootHeldForJitDecision != nil else { return }
        rootHeldForJitDecision = nil
        persistNow()
    }

    /// The boot screen's buttons: "Start without JIT" and the question's own
    /// answer; the first answer settles the start (`JitQuestion`).
    func answerJitQuestion(_ answer: JitQuestion.Answer) {
        guard let question = jitQuestion else { return }
        question.answer(answer)
        #if ANDARIUM_PREVIEW
        // The preview has no runtime that takes the answer: the question is gone.
        if driver == nil { jitQuestion = nil }
        #endif
    }

    /// The question's Stop: the start ends here, with no end screen, and Home
    /// shows its JIT row to the person. Unlike the slow notice's Stop it asks
    /// nothing first: nothing has run, and the app need not be reopened.
    func stopJitQuestion() {
        guard let question = jitQuestion else { return }
        if let driver {
            driver.stopGuest()
        } else {
            question.answer(.stop)
            jitQuestion = nil
            runEnded(RunEnd(result: 0, stoppedByUser: true, beforeRuntime: true), uptimeSeconds: nil)
        }
        jitRowFocusPending = true
        #if !NO_JIT
        announce(jitLook.spoken)
        #endif
    }

    func factoryReset() {
        lifecycle.factoryReset()
        androidApps.invalidated()
        // Only the preview knows the data is empty; on a device the data
        // disk stays and Android sets itself up again by itself.
        if driver == nil { plan = .firstStart }
        persistNow()
    }

    /// Settings' "Use the pointer as touch".
    func setPointerAsTouch(_ on: Bool) {
        pointerAsTouch = on
        driver?.setPointerAsTouch(on)
    }

    /// Settings' "Use iOS keyboard".
    func setIosKeyboard(_ on: Bool) {
        iosKeyboard = on
        driver?.setIosKeyboard(on)
    }

    /// The Haptics switch as the screens show it: the guest's choice, which
    /// is on until the person turns it off.
    var hapticsOn: Bool { guest?.haptics ?? true }

    /// The launch plays none of the guest's haptics on the device, whatever
    /// the switch says (`HapticsLaunch`): the switch and the stored choice stay
    /// the person's, and the guest keeps its vibrator.
    var hapticsSilencedByLaunch = false

    /// Whether the device plays what the guest's vibrator asks for: the
    /// switch, unless the launch silences it.
    var hapticsPlays: Bool {
        if hapticsSilencedByLaunch { return false }
        return hapticsOn
    }

    /// Whether the application's own touch feedback (the side keys' click, the
    /// rulers' tick) plays. The Haptics switch does not govern it; only a
    /// launch that silences haptics does.
    var interfaceFeedbackPlays: Bool {
        if hapticsSilencedByLaunch { return false }
        return true
    }

    /// The Haptics switch. It asks for nothing and applies at once, in a run
    /// too: the guest keeps its vibrator either way.
    func setHaptics(_ on: Bool) {
        guard guest != nil else { return }
        guest?.haptics = on
        persistNow()
        driver?.setHaptics(on)
    }

    /// The Microphone switch as the screens show it: the guest's choice is on
    /// and iOS lets Andarium record. Access that was refused or taken away
    /// shows it off, and the guest hears nothing then.
    var microphoneShownOn: Bool { guest?.microphone == true && microphoneState != .denied }

    /// The Microphone switch. Turning it on asks iOS for access at once, the
    /// first time. After a refusal there is nothing to ask: the person is told
    /// and offered Andarium's page in Settings.
    func setMicrophone(_ on: Bool) {
        guard guest != nil else { return }
        guard on else {
            microphoneAwaitsSettings = false
            guest?.microphone = false
            persistNow()
            microphone?.setOn(false)
            return
        }
        switch microphoneState {
        case .denied:
            permissionPrompt = .microphone
        case .notAsked:
            guest?.microphone = true
            persistNow()
            // The controller asks iOS and reports the answer to
            // `microphoneAccessChanged`. A preview without one has no system
            // prompt to show and takes it as given.
            if let microphone { microphone.setOn(true) } else { microphoneAccessChanged(.granted) }
        case .granted:
            guest?.microphone = true
            persistNow()
            microphone?.setOn(true)
        }
    }

    /// iOS answered the microphone question, or the person changed Andarium's
    /// access in Settings. A refusal takes the choice back with it; access the
    /// person went to Settings to give turns the switch they tapped on.
    func microphoneAccessChanged(_ state: MicrophoneState) {
        microphoneState = state
        switch state {
        case .denied:
            if guest?.microphone == true {
                guest?.microphone = false
                persistNow()
            }
        case .granted:
            if microphoneAwaitsSettings, guest != nil, guest?.microphone != true {
                guest?.microphone = true
                persistNow()
            }
        case .notAsked:
            break
        }
        if state != .notAsked { microphoneAwaitsSettings = false }
    }

    /// The alert's Open Settings.
    func openMicrophoneSettings() {
        microphoneAwaitsSettings = true
        openSettings()
    }

    /// The Location switch as the screens show it: the guest's choice is on
    /// and iOS lets Andarium read the location, or has not been asked yet and
    /// the question is under way. Access that was refused or taken away, or
    /// Location Services off, shows it off, and the guest gets no position.
    var locationShownOn: Bool {
        guard guest?.location == true else { return false }
        return locationAuthorization.allowsLocating || locationAuthorization == .notDetermined
    }

    /// The Location switch. Turning it on asks iOS for access at once, the
    /// first time. Where there is nothing to ask (refused, restricted, Location
    /// Services off) the person is told why and, where Settings has the way
    /// out, offered Andarium's page there. It applies at once, in a run too.
    func setLocation(_ on: Bool) {
        guard guest != nil else { return }
        defer { refreshLocationNotice() }
        guard on else {
            locationAwaitsSettings = false
            locationAsking = false
            guest?.location = false
            persistNow()
            location?.setOn(false)
            return
        }
        switch locationAuthorization {
        case .servicesOff, .restricted, .denied:
            permissionPrompt = .location
        case .notDetermined:
            guest?.location = true
            locationAsking = true
            persistNow()
            // The controller asks iOS and reports the answer to
            // `locationAccessChanged`. A preview without one has no system
            // prompt to show and takes it as given.
            if let location { location.setOn(true) } else { locationAccessChanged(.precise) }
        case .precise, .approximate:
            guest?.location = true
            persistNow()
            location?.setOn(true)
        }
    }

    /// iOS answered the location question, or the person changed Andarium's
    /// access, Location Services or Precise Location. A refusal takes the
    /// choice back with it; access the person went to Settings to give turns
    /// on the switch they tapped.
    func locationAccessChanged(_ state: LocationAuthorization) {
        locationAuthorization = state
        switch state {
        case .servicesOff, .restricted, .denied:
            if guest?.location == true {
                guest?.location = false
                persistNow()
            }
        case .precise, .approximate:
            if locationAwaitsSettings, guest != nil, guest?.location != true {
                guest?.location = true
                persistNow()
            }
        case .notDetermined:
            if !locationAsking, guest?.location == true {
                guest?.location = false
                persistNow()
            }
        }
        if state != .notDetermined {
            locationAwaitsSettings = false
            locationAsking = false
            locationNoticeAccessAnswered(allows: state.allowsLocating)
        }
        refreshLocationNotice()
    }

    /// The alert's Open Settings: for a refusal, the switch the person tapped
    /// turns on when Andarium is active again with access.
    func openLocationSettings() {
        locationAwaitsSettings = locationAuthorization.refuses
        openSettings()
    }

    // MARK: Camera

    /// The Camera switch as the screens show it: the guest's choice is on and
    /// iOS lets Andarium capture, or has not been asked yet and the question is
    /// under way. Access that was refused or taken away, or a device without
    /// cameras, shows it off.
    var cameraShownOn: Bool {
        guard guest?.camera == true else { return false }
        return cameraAccess == .authorized || cameraAccess == .notDetermined
    }

    /// What the cameras do in the run that starts now: live only while the
    /// switch is on and iOS lets Andarium capture. The runtime reads it at the
    /// start and nothing changes it until the guest powers off.
    var cameraMode: CameraMode {
        CameraSession.mode(choice: guest?.camera == true, access: cameraAccess)
    }

    /// The Camera switch. It exists on Home, so it can only change between
    /// runs. Turning it on asks iOS for access at once, the first time. After a
    /// refusal there is nothing to ask: the person is told why and, where
    /// Settings has the way out, offered Andarium's page there.
    func setCamera(_ on: Bool) {
        guard guest != nil else { return }
        guard on else {
            cameraAwaitsSettings = false
            cameraAsking = false
            guest?.camera = false
            persistNow()
            return
        }
        switch cameraAccess {
        case .unavailable:
            return
        case .restricted, .denied:
            permissionPrompt = .camera
        case .notDetermined:
            guest?.camera = true
            cameraAsking = true
            persistNow()
            refreshCameraReserve()
            // The controller asks iOS and reports the answer to
            // `cameraAccessChanged`. A preview without one has no system
            // prompt to show and takes it as given.
            if let camera { camera.setOn(true) } else { cameraAccessChanged(.authorized) }
        case .authorized:
            guest?.camera = true
            persistNow()
            refreshCameraReserve()
        }
    }

    /// iOS answered the camera question, or the person changed Andarium's
    /// access in Settings. A refusal takes the choice back with it, and a
    /// device without a camera keeps it; access the person went to Settings to
    /// give turns the switch they tapped on.
    func cameraAccessChanged(_ access: CameraAccess) {
        cameraAccess = access
        switch access {
        case .unavailable:
            // No camera to share is not a choice taken back: a Continuity
            // camera that is away, or a device the guest moves to, leaves the
            // person's switch as it was. The row shows it off and disabled,
            // and the session is blocked (`cameraShownOn`, `cameraMode`).
            break
        case .restricted, .denied:
            if guest?.camera == true {
                guest?.camera = false
                persistNow()
            }
        case .authorized:
            if cameraAwaitsSettings, guest != nil, guest?.camera != true {
                guest?.camera = true
                persistNow()
            }
        case .notDetermined:
            if !cameraAsking, guest?.camera == true {
                guest?.camera = false
                persistNow()
            }
        }
        if access != .notDetermined {
            cameraAwaitsSettings = false
            cameraAsking = false
        }
        // The cameras a host has can change with the access to them (a
        // Continuity camera that comes or goes).
        refreshCameraReserve()
    }

    /// The alert's Open Settings: for a refusal, the switch the person tapped
    /// turns on when Andarium is active again with access.
    func openCameraSettings() {
        cameraAwaitsSettings = cameraAccess.refuses
        openSettings()
    }

    /// The runtime reports what the host is doing for the guest's cameras.
    func cameraCaptureChanged(_ capture: CameraCapture) {
        var next = cameraNotice
        next.captureChanged(capture, at: cameraNoticeClock())
        guard next != cameraNotice else { return }
        cameraNotice = next
        cameraNoticeExpiry?.cancel()
        cameraNoticeExpiry = nil
        guard next.lingers else { return }
        cameraNoticeExpiry = Task { [weak self] in
            await self?.cameraNoticeSleep(CameraNoticeState.lingerFor)
            guard !Task.isCancelled else { return }
            self?.expireCameraNotice()
        }
    }

    /// The guest closed its camera `lingerFor` ago and has not opened one
    /// since: the notice goes.
    private func expireCameraNotice() {
        cameraNoticeExpiry = nil
        var next = cameraNotice
        next.expire(at: cameraNoticeClock())
        if next != cameraNotice { cameraNotice = next }
    }

    /// The notice the session shows about the camera: that it is paused
    /// because other apps share the screen, or that a guest app opened a
    /// camera while Camera is off. The paused notice goes when the
    /// interruption ends; Camera off goes a moment after the guest closes its
    /// camera and returns at a later open. A dismissed Camera-is-off notice
    /// stays away for the rest of the run. Camera off is said only where the
    /// row can be turned on: not on a device with no camera to share, and not
    /// when the switch is on.
    var cameraNoticeKind: CameraNotice? {
        cameraNotice.showing(canTurnOn: cameraAccess.offered && !cameraShownOn)
    }

    var cameraNoticeShowing: Bool { cameraNoticeKind != nil }

    func dismissCameraNotice() {
        cameraNotice.dismiss()
    }

    /// The Simulator preview plays a camera notice: it has no runtime to
    /// interrupt, and its guest has no camera to open.
    func previewCameraNotice(_ capture: CameraCapture = .interruptedByMultitasking) {
        cameraCaptureChanged(capture)
    }

    // MARK: Statistics

    /// A view that shows the statistics appears or goes. The readings run
    /// while some view shows them and everything else allows
    /// (`StatsSampling.isWanted`), and one loop serves every view.
    func statistics(_ viewer: StatisticsViewer, visible: Bool) {
        if visible {
            statisticsViewCounts[viewer, default: 0] += 1
        } else if let count = statisticsViewCounts[viewer] {
            statisticsViewCounts[viewer] = count > 1 ? count - 1 : nil
        }
        refreshStatistics()
    }

    private var statisticsWanted: Bool {
        var running = false
        if case .running = phase { running = true }
        return StatsSampling.isWanted(
            viewers: statisticsViewCounts.count, applicationActive: applicationActive,
            capable: capabilities.statistics, hasDriver: driver != nil, running: running
        )
    }

    /// Starts the loop when the readings are wanted and none runs, and stops
    /// it when they are not.
    func refreshStatistics() {
        if statisticsWanted {
            guard statisticsTask == nil else { return }
            statisticsGeneration += 1
            let generation = statisticsGeneration
            statisticsTask = Task { [weak self] in
                await self?.runStatisticsLoop()
                if let self, self.statisticsGeneration == generation { self.statisticsTask = nil }
            }
        } else if let task = statisticsTask {
            task.cancel()
            statisticsTask = nil
            statisticsGeneration += 1
        }
    }

    /// Two readings a moment apart, so figures show within about a third of
    /// a second, and the guest's memory after the second. Then a reading
    /// every second and the memory with every other one. A result that
    /// arrives after the loop was stopped is dropped.
    private func runStatisticsLoop() async {
        guard let driver else { return }
        statisticsMeter.pause()
        var readings = 0
        while !Task.isCancelled, statisticsWanted {
            if let sample = await driver.readStatistics(), !Task.isCancelled {
                statisticsMeter.record(sample)
                readings += 1
                if readings.isMultiple(of: StatsSampling.memoryEvery) {
                    if let memory = await driver.readGuestMemory(), !Task.isCancelled {
                        statisticsMeter.record(memory: memory)
                    }
                }
                publishStatistics()
            }
            guard !Task.isCancelled else { return }
            await statisticsSleep(readings == 1 ? StatsSampling.firstGap : StatsSampling.interval)
        }
    }

    /// Hands the reading to the views when it draws something other than they
    /// show. A published readout redraws the capsule and Settings' rows and has
    /// iOS composite a frame, so a steady guest, whose figures and bars stay
    /// where they are, costs none of that each second. The reading itself
    /// stays as it is: the loop samples at the same rate and the console
    /// report below prints every reading.
    private func publishStatistics() {
        let readout = Readout(statisticsMeter)
        // The size the views draw the shares against.
        let memoryMiB = guest?.memoryMiB ?? Limits.defaultMemoryRangeMiB.lowerBound
        if statisticsGate.admits(readout.drawn(memoryMiB: memoryMiB)) {
            session.readout = readout
        }
        if printsStatistics {
            print(ConsoleReport.statistics(statisticsMeter, guestMemoryMiB: guest?.memoryMiB ?? 0))
        }
    }

    // MARK: Graphics notice

    /// The count is read while a normal session runs in the foreground, with
    /// or without a view of the statistics: the notice is for a person who
    /// is using the guest. Recovery runs no app that could lose its
    /// graphics.
    private var graphicsNoticeWanted: Bool {
        guard case .running(.normal) = phase else { return false }
        return applicationActive && capabilities.statistics && driver != nil
    }

    /// Starts reading the refusal count when it is wanted and stops when it
    /// is not. The count is the runtime's for the whole launch, so a reading
    /// after a pause finds what was refused meanwhile.
    func refreshGraphicsNotice() {
        if graphicsNoticeWanted {
            guard graphicsNoticeTask == nil else { return }
            graphicsNoticeGeneration += 1
            let generation = graphicsNoticeGeneration
            graphicsNoticeTask = Task { [weak self] in
                await self?.runGraphicsNoticeLoop()
                if let self, self.graphicsNoticeGeneration == generation { self.graphicsNoticeTask = nil }
            }
        } else if let task = graphicsNoticeTask {
            task.cancel()
            graphicsNoticeTask = nil
            graphicsNoticeGeneration += 1
        }
    }

    private func runGraphicsNoticeLoop() async {
        #if !ANDARIUM_PREVIEW
        guard let driver else { return }
        await GuestReadings.pollGraphicsRefusals(
            wanted: { self.graphicsNoticeWanted },
            read: { await driver.readGraphicsRefusals() },
            receive: { refusals in
                // An in-place mutation notifies the views even when it changes nothing.
                var next = self.graphicsNotice
                next.record(refusals: refusals, at: self.graphicsNoticeClock())
                if next != self.graphicsNotice { self.graphicsNotice = next }
            },
            afterReading: { await self.reclaimGraphicsMemory(with: driver) },
            sleep: { await self.graphicsNoticeSleep($0) }
        )
        #endif
    }

    /// One look at the graphics memory budget: when it stays nearly full or
    /// the guest was refused, ends the cached app that holds the most of it.
    /// Silent, and nothing at all while the kernel names no process.
    private func reclaimGraphicsMemory(with driver: RuntimeDriver) async {
        guard
            let reading = await driver.readGraphicsMemory(
                minimumIdle: GraphicsReclaim.minimumIdle, minimumBytes: GraphicsReclaim.minimumHolderBytes),
            !Task.isCancelled
        else { return }
        guard graphicsReclaim.observe(reading, at: graphicsNoticeClock()) else { return }
        let result = await driver.reclaimGraphicsMemory(reading, using: graphicsReclaim)
        graphicsReclaim.record(result, at: graphicsNoticeClock())
    }

    /// The person dismisses the notice.
    func dismissGraphicsNotice() {
        graphicsNotice.dismiss()
    }

    /// The Simulator preview plays a refusal: it has no runtime to count one.
    func previewGraphicsNotice() {
        let now = graphicsNoticeClock()
        graphicsNotice.record(refusals: 0, at: now)
        graphicsNotice.record(refusals: 1, at: now)
    }

    // MARK: Thermal notice

    /// The runtime's policy says Android starts to lower the frame rate. The
    /// notice shows once the session screen is up, and the policy says this
    /// once in a run, so nothing here counts.
    func thermalCapStarted() {
        // No notice while the limit is off, at any heat state: a cap announced
        // just before the person turned the limit off is not shown.
        guard heatLimitOn else { return }
        thermalCapWaiting = true
        showThermalNoticeIfWaiting()
    }

    fileprivate func showThermalNoticeIfWaiting() {
        guard thermalCapWaiting, heatLimitOn, case .running(.normal) = phase else { return }
        thermalCapWaiting = false
        thermalNotice.show()
        waitOutThermalNotice()
    }

    private func waitOutThermalNotice() {
        thermalNoticeTask?.cancel()
        thermalNoticeTask = Task { [weak self] in
            await self?.thermalNoticeSleep(ThermalNotice.visibleFor)
            guard !Task.isCancelled else { return }
            self?.thermalNotice.dismiss()
        }
    }

    /// The person dismisses the notice, or it has run its time. It changes
    /// nothing else, and ends a question about the limit that was open.
    func dismissThermalNotice() {
        thermalNoticeTask?.cancel()
        thermalNoticeTask = nil
        thermalNotice.dismiss()
        askingToTurnOffHeatLimit = false
    }

    // MARK: Heat limit

    /// The thermal policy says the device is hot now, or no longer.
    func deviceHeatChanged(hot: Bool) {
        deviceIsHot = hot
    }

    /// Settings' "When hot", and the alert's Turn Off. Off, the notice goes at
    /// once and none comes, and the runtime tells Android nothing hot; on, the
    /// runtime tells it the policy's severity at once.
    func setHeatLimit(_ on: Bool) {
        guard on != heatLimitOn else { return }
        heatLimitOn = on
        if !on {
            thermalCapWaiting = false
            dismissThermalNotice()
        }
        driver?.setHeatLimit(on)
    }

    /// The person taps the notice's words: the alert asks before the limit
    /// goes. The notice waits meanwhile.
    func askToTurnOffHeatLimit() {
        guard thermalNotice.isShowing, heatLimitOn else { return }
        thermalNoticeTask?.cancel()
        thermalNoticeTask = nil
        askingToTurnOffHeatLimit = true
    }

    /// The alert's Cancel, or an alert that could not be shown: the notice is
    /// as it was.
    func cancelTurnOffHeatLimit() {
        guard askingToTurnOffHeatLimit else { return }
        askingToTurnOffHeatLimit = false
        if thermalNotice.isShowing { waitOutThermalNotice() }
    }

    /// The alert's Turn Off: the one tap.
    func confirmTurnOffHeatLimit() {
        askingToTurnOffHeatLimit = false
        setHeatLimit(false)
    }

    /// The Simulator preview plays the notice: it has no runtime to start a cap.
    func previewThermalNotice() {
        thermalNotice.show()
    }

    // MARK: App update notice

    /// Whether the update notice may read its file now: Home is showing, the
    /// application is the active one and no start is pending (an app that
    /// Shortcuts or an icon asked to open waits for one).
    var appUpdateReadAllowed: Bool {
        phase == .home && applicationActive && androidApps.open.pending == nil
    }

    /// Home's task: reads the version file when one is due, a few seconds
    /// after Home shows. A start that begins meanwhile cancels the task, and
    /// nothing of it ever stands before Start.
    func readAppUpdateWhenHomeShows() async {
        guard let appUpdate else { return }
        await appUpdate.readWhenHomeShows(moment: { self.appUpdateReadAllowed })
    }

    // MARK: Network notice

    /// The path is watched while Andarium is the active application and has a
    /// guest, on Home or in a session: only then does the notice matter, and
    /// the system's monitor calls back for a change of the path alone.
    private var networkWatchWanted: Bool {
        applicationActive && lifecycle.guest != nil
    }

    /// Starts the watch when it is wanted and stops it when it is not.
    func refreshNetworkWatch() {
        networkWatcher?.setWanted(networkWatchWanted)
    }

    private func networkWatcherChanged() {
        guard let watcher = networkWatcher else { return }
        networkNotice = watcher.notice
        reportNetworkDenial()
    }

    /// The notice for a capability this installation was signed without, which
    /// Home and Welcome show; nil when nothing is missing or the installation
    /// cannot be judged. A session shows none, and Start stays possible.
    var entitlementNoticeShowing: EntitlementNotice? {
        EntitlementNotice.showing(host.memoryEntitlements)
    }

    /// The notice's How to fix: the project's notes on sideloading.
    func openSideloadingGuide() {
        openAddress(EntitlementNotice.guideURL(in: InfoSheet.projectURL))
    }

    /// The denial the notice is up for now, which Home and a session show;
    /// nil when there is none, the person has dismissed it, or there is no
    /// guest to be denied a network.
    var networkDenialShowing: NetworkDenial? {
        lifecycle.guest == nil ? nil : networkNotice.showing
    }

    /// Tells the runtime which denial is in force, dismissed or not, for the
    /// session record: a bug report then says whether the person was told.
    /// The runtime keeps it for the next session too, but exists only once a
    /// run has loaded it, so the run says it again then.
    func reportNetworkDenial() {
        driver?.setNetworkNotice(networkNotice.denial)
    }

    /// The person dismisses the notice: on Home or in the session, for the
    /// same cause, until the network has been allowed again.
    func dismissNetworkNotice() {
        networkWatcher?.dismiss()
    }

    /// The Simulator cannot be denied the network, so the preview plays a
    /// denial.
    func previewNetworkNotice(_ denial: NetworkDenial) {
        networkNotice.apply(.denied(denial))
    }

    /// The debugger is preparing the JIT, which keeps the boot at its first step.
    private var preparingJitNow: Bool {
        preparingJit
    }

    /// The step of the boot under way, from the runtime's milestones.
    func liveBootStage() -> Int {
        BootSteps.current(preparingDisk: preparingDisk || preparingJitNow, milestone: bootTracker.milestone)
    }

    /// The failure screen's copyable report.
    var runReport: String {
        runEnd.report(
            appVersion: system.appVersion, system: system, guest: guest, uptimeSeconds: runUptimeSeconds,
            entitlements: host.memoryEntitlements
        )
    }
}

/// The JIT coordinator reads the model live, so that what it decides follows
/// the screen, the guest and the runtime as they are.
extension AppModel: JitCoordinatorHost {
    var jitDriver: (any JitDriver)? { driver }
    var jitGuestShape: JitShape? {
        guest.map { JitShape(memoryMiB: $0.memoryMiB, processorCount: $0.cores) }
    }
    var jitHomeShowing: Bool { phase == .home }
    var jitHomeShowingWithGuest: Bool { phase == .home && guest != nil }
    var jitApplicationActive: Bool { applicationActive }
    func jitAnnounceTimeout() {
        #if !NO_JIT
        announce(JitStatusLook.timedOut.spoken)
        #endif
        androidAppsStikDebugWaitEnded()
    }
    /// The wait ended because a debugger attached and a preparation began (or
    /// it was prepared already): Start is back, and the row says where JIT is.
    func jitAnnounceWaitEnded() {
        #if !NO_JIT
        announce(jitLook.spoken)
        #endif
        androidAppsStikDebugWaitEnded()
    }
    /// The wait ended with nothing to say (the JIT stopped being offered, the
    /// launch keeps the engine, Home was left): a request held for it is
    /// settled as at the timeout.
    func jitWaitEndedQuietly() {
        androidAppsStikDebugWaitEnded()
    }
}
