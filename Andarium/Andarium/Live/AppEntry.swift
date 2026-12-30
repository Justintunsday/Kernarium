// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import GuestHostCore
import os
import TipKit
import UIKit

/// The device application's entry: the guest on disk, this device and the
/// system Andarium carries, and what a harness launch asks for in the
/// environment (`Andarium/README.md#automation`).
struct AppEntry {
    var overrides: LaunchOverrides
    #if !NO_JIT
    private let jitDisplayFrame = JitDisplayFrame()
    #endif

    @MainActor func attachJitDisplay(to window: UIWindow) {
        #if !NO_JIT
        jitDisplayFrame.window = window
        #endif
    }
    /// Whether this launch is the person's own, the only kind that announces
    /// the release notes with the ribbon and keeps their record. A launch
    /// that builds an entry without `fromArguments`, as a test does, is not.
    var announcesWhatsNew = false
    /// The virtual machine this launch runs: the ordinary one, which is
    /// `Library/Guest/`, one the person made (`VirtualMachineStore`), or a
    /// harness's isolated instance. Fixed when the process starts.
    var target = VirtualMachineTarget.ordinary
    /// The folder of the person's virtual machines, for a launch that offers
    /// the switcher: the person's own, with no instance. A harness, a test and
    /// a probe launch has none, and runs the ordinary virtual machine.
    var machineStore: VirtualMachineStore?
    /// The build this launch runs (`CFBundleVersion`); nil when the bundle
    /// states none as a number.
    var build = AppEntry.bundleBuild()
    /// Where the release notes' record is kept.
    var defaults = UserDefaults.standard

    /// The live application opens no screen directly.
    var hints: ScreenHints { ScreenHints() }

    /// What the arguments, the environment and the choice for the next start
    /// say this launch is.
    struct Resolution: @unchecked Sendable {
        var overrides: LaunchOverrides
        var isPersonsLaunch: Bool
        var target: VirtualMachineTarget
        var machineStore: VirtualMachineStore?
    }

    /// Reads the launch once. Only a person's own launch without an instance
    /// reads the choice for the next start and offers the switcher; a harness
    /// launch, with or without an instance, never reads or changes it, and an
    /// erase it asks for is of the ordinary virtual machine.
    static func resolve(
        environment: [String: String], defaults: UserDefaults, store: VirtualMachineStore?,
        processorCount: Int
    ) -> Resolution {
        var overrides = LaunchOverrides(environment: environment, processorCount: processorCount)
        // The Screen area this run starts with, as the preview's `-screenArea` states it; the stored choice stays.
        if overrides.screenArea == nil {
            overrides.screenArea = defaults.string(forKey: "screenArea").flatMap { ScreenArea(rawValue: $0) }
        }
        let persons = isPersonsLaunch(overrides: overrides, environment: environment)
        // The one predicate for a launch that reads the choice and offers the switcher.
        let reads = readsSavedChoice(overrides: overrides, environment: environment)
        let target = VirtualMachineTarget.resolve(
            instance: overrides.instance, isPersonsLaunch: reads, store: store,
            choice: VirtualMachineChoice(defaults: defaults))
        return Resolution(
            overrides: overrides, isPersonsLaunch: persons, target: target,
            machineStore: reads && overrides.instance == nil ? store : nil)
    }

    /// This process's launch, read once and for all: the entry, the cache the
    /// Shortcuts queries read (`hubLocation`) and the model agree on the
    /// virtual machine, though the system may ask the queries first. Read on
    /// the main actor, where the launch's rules live.
    private static var resolvedForProcess: Resolution?

    private static func processResolution() -> Resolution {
        if let resolved = resolvedForProcess { return resolved }
        let info = ProcessInfo.processInfo
        let resolved = resolve(
            environment: info.environment, defaults: .standard, store: VirtualMachineStore.standard(),
            processorCount: GuestProcessorLimit.vCPUs(physicalProcessorCount: info.activeProcessorCount))
        resolvedForProcess = resolved
        return resolved
    }

    static func fromArguments() -> AppEntry {
        entry(for: processResolution())
    }

    /// The entry of a launch with these inputs, for a test that runs the real
    /// resolution on a folder and a defaults database of its own.
    static func fromArguments(
        environment: [String: String], defaults: UserDefaults, store: VirtualMachineStore?
    ) -> AppEntry {
        var entry = entry(
            for: resolve(
                environment: environment, defaults: defaults, store: store,
                processorCount: GuestProcessorLimit.vCPUs(
                    physicalProcessorCount: ProcessInfo.processInfo.activeProcessorCount)))
        entry.defaults = defaults
        return entry
    }

    private static func entry(for resolution: Resolution) -> AppEntry {
        AppEntry(
            overrides: resolution.overrides, announcesWhatsNew: resolution.isPersonsLaunch,
            target: resolution.target, machineStore: resolution.machineStore)
    }

    /// Where the cache of Android's apps is and which virtual machine it
    /// belongs to, for the hub's first use: a Shortcuts query can reach it
    /// before any model exists.
    nonisolated static func hubLocation() -> AndroidAppsHub.Location {
        // A query the system runs reaches here on any thread; the launch is read once, on the main thread.
        let target =
            Thread.isMainThread
            ? MainActor.assumeIsolated { processResolution().target }
            : DispatchQueue.main.sync { MainActor.assumeIsolated { processResolution().target } }
        return hubLocation(for: target)
    }

    /// The cache and owner of the apps of the virtual machine `target` runs.
    nonisolated static func hubLocation(for target: VirtualMachineTarget) -> AndroidAppsHub.Location {
        switch target {
        case let .named(machine):
            AndroidAppsHub.Location(directory: appsDirectory(in: machine.directory), owner: machine.id)
        case let .isolated(instance):
            AndroidAppsHub.Location(
                directory: appsDirectory(in: guestDirectory(instance: instance)), owner: nil, isolated: true)
        case .ordinary:
            AndroidAppsHub.Location(directory: AndroidAppsHub.defaultDirectory(), owner: nil)
        }
    }

    /// The list of Android's apps a virtual machine keeps beside its disks.
    nonisolated static func appsDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent("AndroidApps", isDirectory: true)
    }

    /// The adb key of the guest this launch runs: each virtual machine
    /// authorizes with its own, and an isolated instance has one of its own.
    var adbKeyStore: AdbKeyStore {
        if let id = target.machineID { return Self.machineKeyStore(id) }
        return AdbKeyStore(instance: overrides.instance)
    }

    /// A virtual machine's own adb key. The ordinary one keeps the key main has.
    static func machineKeyStore(_ id: VirtualMachineID) -> AdbKeyStore {
        AdbKeyStore(tag: "\(AdbKeyStore.defaultTag).machine.\(id.rawValue)")
    }

    /// What a deleted virtual machine leaves outside its folder: its adb key
    /// and its remembered text-message sender. False where the key could not be
    /// removed, which the next start tries again.
    static func forgetMachine(
        _ id: VirtualMachineID, defaults: UserDefaults = .standard,
        generations: () -> PairingGenerations? = { PairingGenerations.standard() }
    ) -> Bool {
        GuestSms.SenderMemory(defaults: defaults, owner: id).forget()
        GamepadGuideButtonNotice.forget(scope: id.rawValue, defaults: defaults)
        // No tag the machine made is made again, whoever restores its files.
        // A store that cannot be opened retires nothing: the delete stays pending and is tried again.
        let generation = generations()?.retire(PairingMachine.key(id)) ?? false
        return machineKeyStore(id).delete() && generation
    }

    /// The folder of the guest this launch runs.
    var guestFolder: URL {
        if case let .named(machine) = target { return machine.directory }
        return Self.guestDirectory(instance: overrides.instance)
    }

    /// The switcher Home shows, for a launch that offers it. A start removes the
    /// empty folder a kill left between making a virtual machine's folder and
    /// its record, and finishes, off the main actor, the deletes an earlier
    /// process left half done (`VirtualMachineSwitcher.finishPendingDeletes`);
    /// a step that still fails is tried again at the next start.
    @MainActor
    func makeSwitcher(
        for model: AppModel, freeSpace: @escaping @Sendable () -> UInt64 = { AppEntry.freeStorageBytes() }
    ) -> VirtualMachineSwitcher? {
        guard let store = machineStore else { return nil }
        let defaults = defaults
        let forget: @Sendable (VirtualMachineID) -> Bool = { Self.forgetMachine($0, defaults: defaults) }
        // Nothing is in such a folder, so this is quick; it runs before anything can make a folder.
        store.removeEmptyUnclaimedFolders()
        let named: VirtualMachine? = if case let .named(machine) = target { machine } else { nil }
        let switcher = VirtualMachineSwitcher(
            store: store, choice: VirtualMachineChoice(defaults: defaults), inUse: named, forget: forget)
        switcher.storageChanged = { [weak model] in model?.host.freeStorageBytes = freeSpace() }
        model.profiles.source = FolderProfileSnapshots { machine in
            machine.map { store.directory(of: $0) } ?? Self.guestDirectory()
        }
        switcher.finishPendingDeletes()
        return switcher
    }

    func configureTips() {
        // The input probe's UI tests tap the side keys and Settings; a tip's
        // popover over them is no part of what they check, but for the one
        // that checks the first tap on the keys with the tip up.
        let environment = ProcessInfo.processInfo.environment
        if InputProbeLaunch.showsTip(in: environment) {
            try? Tips.resetDatastore()
            Tips.showTipsForTesting([SideKeysTip.self])
        } else if InputProbeLaunch.requested(in: environment) {
            Tips.hideAllTipsForTesting()
        }
        try? Tips.configure([.displayFrequency(.immediate)])
    }

    /// The model for this launch. A copy of Andarium without its system, or
    /// with one it cannot read, still opens, and says so.
    @MainActor
    /// `freeSpace` is the space a run watches: the application's own reading
    /// (`freeStorageBytes`) unless a test supplies another.
    /// `environment` is the launch's unless a test supplies another.
    /// `packagedKernel` is the release of the kernel the application carries
    /// unless a test states another.
    /// `systemFolder` is the system the application carries (its bundle's) unless a test states another.
    func makeModel(
        freeSpace: @escaping @Sendable () -> UInt64 = { AppEntry.freeStorageBytes() },
        environment: [String: String] = ProcessInfo.processInfo.environment,
        packagedKernel: String? = AppEntry.packagedKernel,
        systemFolder: URL? = Bundle.main.resourceURL?.appendingPathComponent(SystemFolder.name)
    ) -> AppModel {
        let launch = overrides
        let bundle = Bundle.main
        let version = Self.appVersion(bundle)
        let host = Self.hostDevice()
        // A UI test of the hardware keyboard and mouse opens the session with
        // no guest behind it.
        if InputProbeLaunch.requested(in: environment) {
            return Self.makeInputProbeModel(
                host: host, version: version, environment: environment, screenArea: launch.screenArea)
        }

        var problem: String?
        var system = SystemInfo(
            version: "", release: "unknown", securityPatch: nil,
            kernel: "", architecture: "", appVersion: version
        )
        var carried: SystemFolder.Release?
        if let systemFolder {
            do {
                let manifest = try Data(contentsOf: systemFolder.appendingPathComponent(SystemFolder.manifest))
                system = try SystemInfo(manifest: manifest, appVersion: version, packagedKernel: packagedKernel)
                carried = try SystemFolder.release(in: systemFolder)
            } catch {
                print("Andarium: this copy carries no usable system: \(error.localizedDescription)")
                problem = Self.missingFilesText
            }
        } else {
            problem = Self.missingFilesText
        }

        let locations = GuestLocations(directory: guestFolder)
        // An isolated test guest, and a virtual machine of the person's, keep
        // their own list of Android's apps beside their disks.
        if launch.instance != nil || target.machineID != nil {
            AndroidAppsHub.shared.configure(
                directory: Self.appsDirectory(in: locations.directory), owner: target.machineID,
                isolated: launch.instance != nil)
        }
        let storage = TwoDiskStorage(
            locations: locations,
            release: carried?.identity
                ?? ReleaseIdentity(
                    releaseID: "unavailable", buildFingerprint: "unavailable", buildNumber: BuildNumber.oldest,
                    securityPatch: "",
                    systemDiskSHA256: String(repeating: "0", count: 64), dataLayout: 1, minimumGiB: 4, defaultGiB: 8,
                    maximumGiB: 64
                ),
            releaseDirectory: systemFolder ?? locations.directory
        )
        // What the last process left half done in the snapshots (a restore, a
        // create, a delete) is completed before the guest is read.
        var snapshotRecoveryFailure: (any Error)?
        do {
            try storage.recoverSnapshots()
        } catch {
            snapshotRecoveryFailure = error
            print("Andarium: the snapshots could not be recovered: \(error.localizedDescription)")
        }
        var guest: Guest?
        var settingsUnreadable = false
        do {
            guest = try storage.load()
        } catch {
            print("Andarium: the virtual machine's settings could not be read: \(error.localizedDescription)")
            settingsUnreadable = true
        }
        // A stored memory size above the bound of its vCPU count comes down to
        // it; a size the launch states stays as stated.
        guest = guest.map {
            launch.applied(to: $0, on: host, capacityMaximumGiB: storage.release.maximumGiB)
        }

        let model = AppModel(
            guest: guest, host: host, system: system, capabilities: Capabilities.device,
            createRequirementBytes: storage.createRequirementBytes
        )
        if let id = target.machineID { model.smsSender = GuestSms.SenderMemory(defaults: defaults, owner: id) }
        model.machines = makeSwitcher(for: model)
        // Without a usable system there is no runtime to make below, and no start to offer.
        model.carriesNoSystem = carried == nil
        // An iPhone's guest follows the device's orientation; a harness launch
        // may state it for another device.
        model.followsDeviceOrientation =
            launch.followsDeviceOrientation
            ?? (UIDevice.current.userInterfaceIdiom == .phone)
        #if !targetEnvironment(simulator) && !NO_JIT
        // A build on an iPhone or an iPad, Debug or Release, can run the guest
        // on the JIT engine when a debugger prepares its memory; the iPad app
        // on a Mac or a Vision Pro cannot, the Simulator is not here, and a
        // build without the JIT (`NO_JIT`) has no debugger to call.
        model.jitAvailable = JitStatus.available(simulator: false, host: model.padAppHost)
        // A build whose gate counts no attached debugger as serving (Debug
        // without `ANDARIUM_JIT_DEBUGGER=1`) is offered no call to make.
        if model.jitAvailable { model.stikDebug = JitDebugger().offering(.live) }
        #endif
        #if !NO_JIT
        // A process that another application hosts words Home's steps for it.
        model.jitHosting = .of(executablePath: ProcessExecutable.path(), mainBundlePath: Bundle.main.bundlePath)
        #endif
        // The rulers offer no size the carried system's data disk would refuse.
        model.releaseMaximumGiB = storage.release.maximumGiB
        // The resolution is the person's choice where they made one (a Retina
        // mode an earlier version stored is none), else the choice nearest 1.5
        // where the system holds this application to 4 GiB or less and the one
        // nearest 2.0 where it does not. A value a launch states is that run's,
        // and what the person chose stays stored.
        model.chosenScale = DisplayOptionsStore.load().chosenScale
        model.launchScale = launch.displayScale
        model.memoryLimitBytes = MemoryLimit.bytes()
        // The statistics show from the start where the person left them,
        // unless the launch is a harness's, which decides for its run alone
        // (`StatsPreference.launch`).
        let stats = StatsPreference().launch(for: launch)
        // How much of the screen the guest takes is the person's last choice
        // (and carries over what the earlier switch stored), unless the launch
        // is a harness's and decides for its run alone
        // (`ScreenAreaPreference.launch`).
        let area = ScreenAreaPreference().launch(
            automated: !Self.isPersonsLaunch(overrides: launch, environment: environment))
        model.screenArea = launch.screenArea ?? area.area
        model.screenAreaDecidedByLaunch = !area.keepsChanges
        model.session.showStats = stats.showOnScreen
        model.statsDecidedByLaunch = !stats.keepsChanges
        // "Use the pointer as touch" is the person's last choice, unless the
        // launch is a harness's and decides for its run alone.
        let pointer = PointerPreference().launch(automated: !launch.isEmpty)
        model.pointerAsTouch = pointer.isOn
        model.pointerAsTouchDecidedByLaunch = !pointer.keepsChanges
        let iosKeyboard = IosKeyboardPreference().launch(automated: !launch.isEmpty)
        model.iosKeyboard = iosKeyboard.isOn
        model.iosKeyboardDecidedByLaunch = !iosKeyboard.keepsChanges
        // How far the closed side keys fade is the person's last choice, unless
        // the launch is a harness's: its keys stay opaque and keep nothing.
        let keys = Self.sideKeysLaunch(overrides: launch, environment: environment)
        model.sideKeysIdleOpacity = keys.idleOpacity
        model.sideKeysIdleOpacityDecidedByLaunch = !keys.keepsChanges
        // Settings' "When hot" is the person's last choice, unless the launch
        // is a harness's and decides for its run alone (`HeatLimitPreference`).
        let heat = HeatLimitPreference().launch(
            automated: !launch.isEmpty || ThermalOverride.stated(in: environment) != nil,
            stated: HeatLimitLaunch.stated(in: environment))
        model.heatLimitOn = heat.isOn
        model.heatLimitDecidedByLaunch = !heat.keepsChanges
        // The Display sheet's "120 Hz" is the person's last choice, off at
        // first, unless the launch is a harness's and decides for its run
        // alone (`HighRefreshPreference`).
        let refresh = HighRefreshPreference().launch(
            automated: !launch.isEmpty || ThermalOverride.stated(in: environment) != nil,
            stated: HighRefreshLaunch.stated(in: environment))
        model.highRefreshOn = refresh.isOn
        model.highRefreshDecidedByLaunch = !refresh.keepsChanges
        // What is kept about reading this device's pasteboard, and the device's side of the Clipboard switch's
        // guided setup (`ClipboardTurnOn`).
        let clipboard = ClipboardAccessPreference()
        model.clipboardAccess = clipboard.state
        model.clipboardIOSHasAsked = clipboard.iOSHasAsked
        model.clipboardStopped = clipboard.stopped
        model.clipboardGuideOver = clipboard.guideOver
        model.clipboardOwnWrite = clipboard.ownWrite
        model.clipboardDevice = ClipboardTurnOn()
        ClipboardTurnOn.follow(model)
        // The Display sheet's "Wide colour" is the person's last choice, on at first, unless the launch
        // is a harness's and decides for its run alone (`WideColourPreference`).
        let wideColour = WideColourPreference().launch(
            automated: !Self.isPersonsLaunch(overrides: launch, environment: environment),
            stated: WideColourLaunch.stated(in: environment))
        model.wideColourOn = wideColour.isOn
        model.wideColourDecidedByLaunch = !wideColour.keepsChanges
        // The translated libraries run wherever the build carries the
        // translated-code framework (what Acknowledgements reads); only a
        // harness launch keeps them out of its run (`ANDARIUM_AOT=0`).
        model.translatedLibrariesAvailable = Acknowledgements.carries(Acknowledgements.aotFramework)
        model.translatedLibrariesKeptOut = TranslatedLibrariesLaunch.keptOut(in: environment)
        model.printsStatistics = launch.statistics == true
        // The JIT turns on by itself when a debugger the person attached
        // prepares it; a harness launch states its engine
        // (`JitLaunchPolicy`). The switch earlier versions kept means nothing
        // now: a person's launch removes what it stored.
        model.jitPolicy = JitLaunchPolicy.launch(in: environment)
        if Self.removesRetiredJitSwitch(overrides: launch, environment: environment) { RetiredJitSwitch().remove() }
        // A harness launch can keep the device's haptics silent for its run
        // (`HapticsLaunch`); the person's switch stays as stored.
        model.hapticsSilencedByLaunch = HapticsLaunch.silences(in: environment)
        #if !NO_BACKGROUND_MODES
        model.backgroundModes = BackgroundModesLaunch.availability(in: environment)
        #endif

        // What a run leaves for the next launch to read (the pause and edges
        // markers, the session and start records and their copies) belongs to
        // the virtual machine that ran: another's launch never ends, reports
        // or repairs a run it did not make. MetricKit's reports and the
        // camera's colour data are the install's, whichever virtual machine runs.
        let recordsDirectory = Self.recordsDirectory(
            instance: launch.instance, machine: target.machineID, guestFolder: locations.directory)
        let installDirectory = launch.instance == nil ? Self.supportDirectory() : locations.directory
        let marker = PauseMarker(url: recordsDirectory.appendingPathComponent("pause.json"))
        let closedInBackground = marker.consume()
        if closedInBackground, guest != nil {
            model.notice = .closedInBackground
            print("Andarium: the previous process ended out of the foreground; the guest starts again from boot")
        }
        let sessionRecord = recordsDirectory.appendingPathComponent(BugReportAttachments.sessionRecord)
        model.adoptDiagnostics(
            in: recordsDirectory, containers: Self.containerPaths(), endedOutOfForeground: closedInBackground,
            metricKit: installDirectory)
        ExitReports.shared.start(keepingIn: installDirectory)
        #if MAIN_THREAD_WATCH
        MainThreadWatchLaunch.start(in: recordsDirectory)
        #endif
        if carried != nil {
            // A harness launch of an isolated instance may state the free space.
            let watched =
                launch.instance == nil
                ? freeSpace : Self.harnessFreeSpace(in: locations.directory, fallback: freeSpace)
            if launch.instance != nil {
                Self.answerSpaceScreenFromHarness(model: model, directory: locations.directory)
            }
            // The colour data's folder: the boot reads it and the planner asks the runtime
            // about it, and the planner's figure is the boot's only while they are one value.
            let calibration = installDirectory.appendingPathComponent("Camera", isDirectory: true)
            let runtime = LiveRuntime(
                model: model, storage: storage, marker: marker, keyStore: adbKeyStore,
                sessionRecord: sessionRecord,
                cameraDirectory: calibration,
                freeSpace: watched, environment: environment)
            // Root is offered only by a release that holds it; with none the
            // row is not shown and a start boots the release's own ramdisk.
            runtime.rootRelease = carried?.root
            model.rootAvailable = carried?.root != nil
            // "Start in safe mode" is offered only where the image turns the argument on.
            model.rootSafeModeAvailable = carried?.root != nil && carried?.bootOptions.safeMode == true
            // A release that names `edges` takes the screen's shape at boot: the start tells it (`AppModel.edgesToldAtBoot`).
            model.releaseTakesEdgesAtBoot = carried?.bootOptions.edges == true
            // Only a release that names wide colour among its boot options offers it (`AppModel.wideColourUnavailable`).
            model.adoptReleaseBootOptions(carried?.bootOptions)
            // The boot that told it and did not reach Android's completion is remembered across a relaunch.
            model.edgesBootMarker =
                model.releaseTakesEdgesAtBoot
                ? PauseMarker(url: recordsDirectory.appendingPathComponent("edges-boot.json")) : nil
            // Only a release that names the clipboard gives a run its bridge (`AppModel.clipboardOffered`).
            runtime.clipboardOffered = carried?.bootOptions.clipboard == true
            runtime.speechOffered = system.supportsHostSpeech
            if Self.isPersonsLaunch(overrides: launch, environment: environment)
                || SpeechCheckLaunch.requested(in: environment)
            {
                runtime.observeSpeechCheck(appVersion: version)
            }
            model.clipboardOffered = runtime.clipboardOffered
            // Only a release that names the sensor offers Face ID, and only then is the device asked what it has.
            runtime.faceIDOffered = carried?.bootOptions.biometric == true
            runtime.faceIDMachine = PairingMachine.key(target.machineID, instance: launch.instance)
            model.faceID.offered = runtime.faceIDOffered
            model.faceIDAvailabilityReader = { FaceIDInstall.reading() }
            model.refreshFaceIDAvailability()
            model.driver = runtime
            // A start with root that the last session's record shows ended
            // before Android booted was found before there was a driver.
            model.saveRootStateIfPending()
            model.snapshotDriver = runtime
            model.cameraReservePlanner = { policy in
                LiveRuntime.cameraReservePlan(for: policy, calibration: calibration)
            }
            // The listing says why a restore that began last time is still not finished.
            if let snapshotRecoveryFailure { runtime.snapshotRecoveryFailed(snapshotRecoveryFailure) }
            model.fileBrowser = FileBrowserModel(backend: runtime.makeGuestFiles(hostFree: watched))
            model.refreshPlan()
            // Access the person took away while Andarium was closed takes the
            // Microphone choice with it.
            model.microphone?.refresh()
            model.location?.refresh()
            model.camera?.refresh()
            #if !NO_JIT
            // A guest the launch is about to make is the one the debugger
            // prepares for once the first screen has rendered.
            let offered = Self.launchGuest(launch, on: model)
            let shape = JitShape(memoryMiB: offered.memoryMiB, processorCount: offered.cores)
            model.jitCoordinator.deferLaunchPreparation(
                standard: shape, waitForFrame: jitDisplayFrame.wait
            ) { [weak model] in
                guard let model, model.phase == .home else { return }
                model.prepareJitIfAttached(replacingGuest: launch.erase)
            }
            #endif
        }
        stateUpdateSource(on: model)
        announceWhatsNew(
            on: model, hasGuest: guest != nil, vCPUs: guest?.cores ?? host.processorCount)
        model.appUpdate = makeAppUpdate(on: model)
        if let problem {
            model.alert = AppAlert(title: String(localized: "Andarium is incomplete"), message: problem)
        } else if settingsUnreadable {
            // Repair needs the system this copy carries; without it the alert above says what to do.
            model.incompleteStorage = IncompleteStorage(refusal: .unreadableSettings, guest: Guest.fresh(on: host))
        }
        return model
    }

    /// The text of the alert at launch for a copy with no system it can use.
    private static var missingFilesText: String {
        String(
            localized:
                "This copy of Andarium is missing files it needs to start. Install Andarium again to fix it. Your virtual machine is erased if you delete Andarium first."
        )
    }

    /// The model of a UI test's launch of the hardware keyboard and mouse
    /// (`InputProbeLaunch`): a guest that exists only in memory and a session
    /// that is open as if its run had booted, so the display takes the keys
    /// and the pointer. The guest's keyboard and mouse send to the probe's log
    /// instead of the runtime, and nothing is read from or written to the
    /// application's own guest or settings.
    @MainActor
    private static func makeInputProbeModel(
        host: HostDevice, version: String, environment: [String: String], screenArea: ScreenArea?
    ) -> AppModel {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("InputProbe", isDirectory: true)
        let locations = GuestLocations(directory: directory)
        let storage = TwoDiskStorage(
            locations: locations,
            release: ReleaseIdentity(
                releaseID: "probe", buildFingerprint: "probe", buildNumber: BuildNumber.oldest, securityPatch: "",
                systemDiskSHA256: String(repeating: "0", count: 64), dataLayout: 1, minimumGiB: 4, defaultGiB: 8,
                maximumGiB: 64
            ),
            releaseDirectory: directory
        )
        let system = SystemInfo(
            version: "", release: "probe", securityPatch: nil, kernel: "", architecture: "", appVersion: version)
        let model = AppModel(
            guest: Guest.fresh(on: host), host: host, system: system, capabilities: Capabilities.device,
            createRequirementBytes: 0
        )
        // The launch decides the setting for its own run.
        let area = ScreenAreaPreference().launch(automated: true)
        model.screenArea = screenArea ?? area.area
        model.screenAreaDecidedByLaunch = !area.keepsChanges
        model.pointerAsTouch = PointerPreference().launch(automated: true).isOn
        model.pointerAsTouchDecidedByLaunch = true
        model.iosKeyboard = IosKeyboardPreference().launch(automated: true).isOn
        model.iosKeyboardDecidedByLaunch = true
        let heat = HeatLimitPreference().launch(automated: true, stated: HeatLimitLaunch.stated(in: environment))
        model.heatLimitOn = heat.isOn
        model.heatLimitDecidedByLaunch = true
        model.highRefreshOn =
            HighRefreshPreference().launch(
                automated: true, stated: HighRefreshLaunch.stated(in: environment)
            ).isOn
        model.highRefreshDecidedByLaunch = true
        model.wideColourOn =
            WideColourPreference().launch(
                automated: true, stated: WideColourLaunch.stated(in: environment)
            ).isOn
        model.wideColourDecidedByLaunch = true
        model.sideKeysIdleOpacity = SideKeysPreference().launch(automated: true).idleOpacity
        model.sideKeysIdleOpacityDecidedByLaunch = true
        // The side keys play their feedback here too: a launch that keeps the
        // phone silent does so on this path as on the ordinary one.
        model.hapticsSilencedByLaunch = HapticsLaunch.silences(in: environment)
        #if !NO_BACKGROUND_MODES
        model.backgroundModes = BackgroundModesLaunch.availability(in: environment)
        #endif
        let probe = InputProbe()
        model.inputProbe = probe
        // A probe that states iOS's thermal state runs the thermal session
        // against a stand-in for the guest's HAL, which says what Android
        // would be told in the probe's log.
        let thermalStated = ThermalOverride.stated(in: environment) != nil
        let hal =
            thermalStated
            ? ThermalProbeHal { [weak probe] severity in
                DispatchQueue.main.async { MainActor.assumeIsolated { probe?.record("heat told \(severity)") } }
            } : nil
        let runtime = LiveRuntime(
            model: model, storage: storage, marker: PauseMarker(url: directory.appendingPathComponent("pause.json")),
            keyboardMouse: KeyboardMouse.probe(
                probe, supportsMouse: host.supportsPointer,
                guestRegisters: InputProbeLaunch.guestRegisters(in: environment)
            ) { [weak model] wanted in model?.pointerLockWanted = wanted },
            thermalOpener: hal)
        model.driver = runtime
        model.phase = .running(.normal)
        runtime.beginInputProbe()
        if thermalStated { runtime.beginThermalProbe() }
        #if FEEDBACK_MAIL
        if FeedbackProbe.requested(in: environment) { FeedbackProbe.install(on: model) }
        #endif
        if let script = OldAppsProbeLaunch.script(in: environment) {
            let scripted = ScriptedOldApps(open: ["com.example.rally"])
            switch script {
            case .apps: break
            case .refuse: scripted.writeAnswer = .failed
            case .none: scripted.listingAnswer = .unavailable
            }
            model.scriptedOldApps = scripted
            // What the first listing of a run does once Android's storage is up.
            Task { await model.refreshOldApps() }
        }
        if AndroidAppsProbeLaunch.requested(in: environment) {
            model.scriptedAndroidApps = ScriptedAndroidApps()
            // What the first listing of a run does once Android's storage is up.
            Task { await model.refreshAndroidApps() }
        }
        return model
    }

    /// An automation launch creates the guest if there is none, erases it
    /// when asked, and starts it; a normal launch stops at Home.
    @MainActor
    func applyDeferred(to model: AppModel) async {
        let launch = overrides
        guard launch.start != nil || launch.erase else { return }
        if model.guest == nil {
            model.create(Self.launchGuest(launch, on: model))
            guard await Self.idle(model) else { return }
        }
        if launch.erase {
            model.erase()
            guard await Self.idle(model) else { return }
            // Erasing leaves no guest; a launch that starts one sets up a new
            // guest first.
            if launch.start != nil, model.guest == nil {
                model.create(Self.launchGuest(launch, on: model))
                guard await Self.idle(model) else { return }
            }
        }
        if let mode = launch.start, model.alert == nil {
            // Before the scene's first layout nothing says what shape Android is told at its boot.
            await model.startAfterSceneReading(mode)
        }
    }

    /// A new guest as the launch asks for it, within the carried system's data
    /// disk.
    @MainActor
    private static func launchGuest(_ launch: LaunchOverrides, on model: AppModel) -> Guest {
        launch.applied(
            to: Guest.fresh(on: model.host), on: model.host, capacityMaximumGiB: model.releaseMaximumGiB
        )
    }

    /// Waits for the busy overlay to go, within a bound; false if it did not.
    @MainActor
    private static func idle(_ model: AppModel) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(900)
        while model.busy != nil {
            if ContinuousClock.now > deadline { return false }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return model.alert == nil
    }

    // MARK: Device

    /// The build number, which orders the releases whose notes the ribbon
    /// announces.
    static func bundleBuild(_ bundle: Bundle = .main) -> Int? {
        (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap { Int($0) }
    }

    /// The release of the kernel inside the runtime framework this build
    /// embeds, read once: nil where it cannot be read.
    nonisolated static let packagedKernel = PackagedKernel.release(inFrameworks: Bundle.main.privateFrameworksURL)

    private static func appVersion(_ bundle: Bundle) -> String {
        let short = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(short) (\(build))"
    }

    /// `Library/Guest/`. The disk's path goes to Linux in a kernel argument
    /// that cannot carry a space, so the guest does not live in `Application
    /// Support`; the library directory's name is safe on a device and on a Mac.
    /// A harness launch's isolated `instance` lives beside it.
    nonisolated static func guestDirectory(instance: String? = nil) -> URL {
        let library =
            (try? FileManager.default.url(
                for: .libraryDirectory, in: .userDomainMask, appropriateFor: nil, create: true
            )) ?? FileManager.default.temporaryDirectory
        if let instance {
            return library.appendingPathComponent("TestGuests", isDirectory: true)
                .appendingPathComponent(instance, isDirectory: true)
        }
        return library.appendingPathComponent("Guest", isDirectory: true)
    }

    /// `Library/Application Support/`, for the application's own small files.
    /// The paths that name this install of Andarium, which leave the device
    /// in no bug report.
    static func containerPaths() -> [String] {
        [
            NSHomeDirectory(),
            Bundle.main.bundleURL.deletingLastPathComponent().path,
            FileManager.default.temporaryDirectory.path,
        ]
    }

    /// Where the records of one virtual machine's runs are kept: `Application
    /// Support/` for the ordinary one, as earlier versions kept them (so a
    /// record from before there were several is its own), the folder of a
    /// named one or of an isolated instance otherwise.
    static func recordsDirectory(instance: String?, machine: VirtualMachineID?, guestFolder: URL) -> URL {
        instance == nil && machine == nil ? supportDirectory() : guestFolder
    }

    static func supportDirectory() -> URL {
        (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )) ?? FileManager.default.temporaryDirectory
    }

    /// Whether iOS shows a Picture in Picture window for Android. A build
    /// without background modes (`NO_BACKGROUND_MODES`) carries no window.
    @MainActor
    private static var systemSupportsPictureInPicture: Bool {
        #if NO_BACKGROUND_MODES
        false
        #else
        GuestPictureInPicture.isSupported
        #endif
    }

    @MainActor
    static func hostDevice(camera: CameraPlatform? = nil) -> HostDevice {
        let info = ProcessInfo.processInfo
        let name: String
        let idiom: HostDevice.Idiom
        if info.isiOSAppOnMac {
            name = "Mac"
            idiom = .mac
        } else if UIDevice.current.userInterfaceIdiom == .pad {
            name = "iPad"
            idiom = .pad
        } else {
            name = "iPhone"
            idiom = .phone
        }
        // A guest has every processor, at most the count the memory budget is
        // measured for; the memory policy has a row for each of those counts.
        let limit = GuestProcessorLimit.vCPUs(physicalProcessorCount: info.activeProcessorCount)
        // What this installation was signed with is read once, here at launch,
        // before any run has reserved address space of its own.
        let entitlements = memoryEntitlements()
        return HostDevice(
            name: name, processorCount: limit,
            memory: memoryPolicy(processorCount: limit),
            freeStorageBytes: freeStorageBytes(),
            runsGuestGraphics: drawsGuestGraphics(),
            supportsPointer: UIDevice.current.userInterfaceIdiom != .phone,
            idiom: idiom, hasHaptics: DeviceHaptics.isAvailable,
            hasCompass: MotionSensors().compassAvailable, hasCamera: (camera ?? .system).hasCamera,
            memoryEntitlements: entitlements, installation: installation(hosted: HostedRun.current),
            supportsPictureInPicture: systemSupportsPictureInPicture,
            // The iPad app on a Vision Pro has the iPad's idiom and no Pencil.
            isiOSAppOnVision: IPadAppHost.system.isiOSAppOnVision
        )
    }

    /// How this installation came to the device, which the notes of a missing capability depend on; `hosted` is
    /// whether another application runs it.
    static func installation(hosted: Bool) -> Installation {
        #if ALTSTORE
        .altStorePAL
        #else
        hosted ? .hosted : .standalone
        #endif
    }

    static func memoryEntitlements() -> MemoryEntitlements { GuestHostDeviceProbe.memoryEntitlements() }

    static func drawsGuestGraphics() -> Bool { GuestHostDeviceProbe.graphicsRequirement() == nil }

    /// The most guest RAM at each vCPU count, the default a new guest gets, the
    /// size above which iOS is likely to end the application and the host
    /// GPU's budget a guest would launch with: the runtime's own budget
    /// formula, answered by the loader as it is for Kernarium, against the
    /// memory limit the system sets this process (none on a Mac). The maximum
    /// counts none of the launch allowances; the others count the conservative
    /// launch set the host GPU's budget uses too.
    static func memoryPolicy(processorCount: Int) -> MemoryPolicy {
        let maximumSet = kernarium_runtime_loader_maximum_memory_set()
        let launchSet = kernarium_runtime_loader_launch_memory_set()
        return MemoryPolicy(
            processorCount: processorCount,
            bound: { count in
                Int(kernarium_runtime_loader_maximum_guest_memory_mib(UInt32(count), maximumSet))
            },
            defaultMemory: { count in
                Int(kernarium_runtime_loader_default_guest_memory_mib(UInt32(count), launchSet))
            },
            safeMemory: { count in
                Int(kernarium_runtime_loader_conservative_guest_memory_mib(UInt32(count), launchSet))
            },
            defaultHoldsGraphics: { count in
                kernarium_runtime_loader_default_guest_memory_holds_gpu_budget(UInt32(count), launchSet) != 0
            },
            graphicsMemory: { memoryMiB, count in
                Int(kernarium_runtime_loader_gpu_budget_mib(UInt32(memoryMiB), UInt32(count), launchSet))
            },
            cameraReserve: { budgetMiB in
                Int(kernarium_runtime_loader_camera_reserve_mib(UInt32(clamping: budgetMiB)))
            }
        )
    }

    /// The space a write can use on the device, the one figure the run's
    /// watch, the start checks and every screen use. It touches no state of
    /// the entry, so a `@Sendable` source can hold it.
    nonisolated static func freeStorageBytes() -> UInt64 {
        HostStorage.freeBytes()
    }
}

/// What the system holds this application's memory to: the footprint plus what
/// the system lets it grow by, which is the limit iOS enforces (jetsam) and
/// 2,867 MiB on an iPad mini 6. Zero where the system sets none (a Mac, or an
/// iOS application on one). The same figure as `uml::platform::
/// os_memory_limit_bytes` (`darwin/platform/apple/os_memory_limit.hpp`), which
/// the runtime holds the guest's memory to; this application does not link
/// that header.
enum MemoryLimit {
    static func bytes() -> UInt64 {
        var info = task_vm_info_data_t()
        let words = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(words)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: words) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, Int(count) >= words, info.limit_bytes_remaining != 0 else { return 0 }
        return info.phys_footprint + info.limit_bytes_remaining
    }
}

/// The display option, kept across launches.
enum DisplayOptionsStore {
    private static let key = DisplayOptions.storageKey

    static func load(from defaults: UserDefaults = .standard) -> DisplayOptions {
        guard let data = defaults.data(forKey: key),
            let options = try? JSONDecoder().decode(DisplayOptions.self, from: data)
        else { return DisplayOptions() }
        return options
    }

    static func save(_ options: DisplayOptions, to defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(options), forKey: key)
    }
}

/// The release Andarium carries: the staged directory `andarium-system` in
/// the application bundle (`Andarium/scripts/stage-system-image.py`), laid out
/// as an installed Android release: `release-manifest.json`,
/// `boot/kernel-command-line.txt`, `guest/system.img` (the read-only system
/// disk) and `guest/partition-layout.json`. The runtime reads the directory
/// itself; the application reads the release's identity.
enum SystemFolder {
    static let name = "andarium-system"
    static let manifest = "release-manifest.json"
    static let commandLine = "boot/kernel-command-line.txt"
    static let layout = "guest/partition-layout.json"
    static let systemDisk = "guest/system.img"

    enum Problem: LocalizedError, Equatable {
        case missing(String)
        case sizeDiffers(declared: UInt64, actual: UInt64)

        var errorDescription: String? {
            switch self {
            case .missing(let file): "\(file) is missing"
            case .sizeDiffers(let declared, let actual):
                "the system disk is \(actual) bytes, not the \(declared) its layout declares"
            }
        }
    }

    struct Release {
        var identity: ReleaseIdentity
        /// What the release holds for root (`RootRelease`), nil for none: the
        /// manifest's `root` object with both files in `root/`.
        var root: RootRelease?
        /// What the manifest says a start can take beyond the ordinary one.
        var bootOptions = ReleaseBootOptions()
    }

    static func release(in folder: URL) throws -> Release {
        let manager = FileManager.default
        for file in [manifest, commandLine, layout, systemDisk]
        where !manager.fileExists(atPath: folder.appendingPathComponent(file).path) {
            throw Problem.missing(file)
        }
        let layoutData = try Data(contentsOf: folder.appendingPathComponent(layout))
        let identity = try ReleaseIdentity(
            manifest: Data(contentsOf: folder.appendingPathComponent(manifest)), layout: layoutData
        )
        guard let object = try JSONSerialization.jsonObject(with: layoutData) as? [String: Any],
            let system = object["system_disk"] as? [String: Any],
            let declared = (system["size_bytes"] as? NSNumber)?.uint64Value, declared > 0
        else { throw Problem.missing("the system disk's size in \(layout)") }
        let actual = UInt64(
            (try? folder.appendingPathComponent(systemDisk).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard actual == declared else { throw Problem.sizeDiffers(declared: declared, actual: actual) }
        let manifestData = try Data(contentsOf: folder.appendingPathComponent(manifest))
        return Release(
            identity: identity, root: RootRelease.carried(in: folder, manifest: manifestData),
            bootOptions: ReleaseBootOptions(manifest: manifestData))
    }
}
