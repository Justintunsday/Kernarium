// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import GuestHostCore
import SwiftUI
import UIKit

@main
final class AndariumApp: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        // First of all, before anything writes: output that nobody reads must
        // not block the launch.
        Self.discardPipedOutputAtLaunch()
        // Metal reads its shader cache's whole index into memory as the first
        // pipeline in the process compiles, and the guest's display compiles
        // its own as the screen is made. A cache that conformance runs left
        // large is removed here, before anything can open it.
        MetalShaderCache.removeIfBloatedBeforeFirstUse()
        // Mesa reads its disk cache's location and limit from the process
        // environment when the runtime thread creates the guest's screen.
        // Set them here, before any scene or runtime exists.
        MesaShaderCache.configureBeforeFirstUse()
        #if !ANDARIUM_PREVIEW
        // Android's graphics programs are prepared in the background from
        // here on, into the caches set up above.
        GraphicsPrograms.prepareAtLaunch()
        #endif
        return true
    }

    /// Points standard output and error at `/dev/null` for the rest of the
    /// process, each only when it is a pipe, so that a `print` cannot block the
    /// main thread once the debugger stops reading: everything written to them
    /// from here on, by Swift, C or C++, is discarded. A launch whose output is
    /// read keeps it (`StandardStreams.discardsPipedOutput`), and so do the
    /// preview and AltStore builds, which no debugger launches for JIT.
    private static func discardPipedOutputAtLaunch() {
        #if !ANDARIUM_PREVIEW && !NO_JIT
        #if DEBUG || targetEnvironment(simulator)
        let isDeveloperBuild = true
        #else
        let isDeveloperBuild = false
        #endif
        StandardStreams.discardPipedOutput(
            environment: ProcessInfo.processInfo.environment, isHosted: HostedRun.current,
            isiOSAppOnMac: ProcessInfo.processInfo.isiOSAppOnMac, isDeveloperBuild: isDeveloperBuild)
        #endif
    }

    func application(
        _ application: UIApplication, configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Andarium", sessionRole: session.role)
        configuration.delegateClass = AndariumSceneDelegate.self
        return configuration
    }
}

/// The entry, model and runtime of the process. A scene shows them and owns
/// only its window: UIKit disconnects a scene it releases and connects one
/// again, and the runtime holds a guest that a new scene cannot be handed.
@MainActor
final class AndariumProcess {
    static let shared = AndariumProcess()

    let entry: AppEntry
    let model: AppModel

    /// What a process that ended left in the temporary directory is of no use: a
    /// report staged for sharing, a file staged for an export, the copies of a
    /// pick, and what a feedback draft staged. A test gives a root of its own.
    static func sweepLeftovers(in temporary: URL = FileManager.default.temporaryDirectory) {
        BugReportStaging.sweep(in: temporary)
        GuestFileStaging.sweep(in: temporary)
        PickedFolder.sweep(in: PickedFolder.directory(in: temporary))
        LegacyFeedbackFolder.sweep(in: temporary)
    }

    private init() {
        entry = AppEntry.fromArguments()
        entry.configureTips()
        // This is the process's launch: a test that builds a model does not
        // sweep the folders a running test stages its files in.
        Self.sweepLeftovers()
        model = entry.makeModel()
        // An App Intent that runs in this process hands its request to this model.
        AndroidAppsHub.shared.attach(model)
        // The tiles under Andarium in Shortcuts come from the cache, which
        // answers while Android is off: each launch tells the system to ask for
        // them again, and finishes a write to Spotlight that an earlier run did
        // not (the switch's last word, a withdrawal that failed), through the
        // one ordered path to the index.
        // A hosted test owns the hub (it replaces the index and the switch), and the
        // launch's own write would land on what the test put there.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            Task { await AndroidAppsHub.shared.writer.reconcile() }
        }
    }
}

final class AndariumSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    /// The process's model, which this scene shows.
    private(set) var model: AppModel?

    func windowScene(_ windowScene: UIWindowScene, didUpdateEffectiveGeometry previousGeometry: UIWindowScene.Geometry) {
        // Called whenever a scene moves between screens: what the new screen
        // shows is what the Display sheet's "120 Hz" is offered by, and what
        // holds the guest of a run on the 120 Hz display.
        model?.screenDidChange(
            nativeScale: Double(windowScene.screen.nativeScale),
            maximumFramesPerSecond: windowScene.screen.maximumFramesPerSecond,
            displayGamutIsP3: WindowReading.showsDisplayP3(windowScene.screen.traitCollection.displayGamut))
        (window?.rootViewController as? SceneGeometryObserver)?.sceneGeometryDidChange()
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        connect(scene)
        handleOpenURLContexts(options.urlContexts)
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        handleOpenURLContexts(URLContexts)
    }

    /// Handles `andarium://open?component=<pkg>/<activity>` (and optional
    /// `label=...`) or `andarium://open?pkg=<pkg>` from iOS Shortcuts / Home
    /// Screen icons on iOS 26+.
    private func handleOpenURLContexts(_ contexts: Set<UIOpenURLContext>) {
        guard let model, let url = contexts.first?.url else { return }
        guard url.scheme?.lowercased() == "andarium",
              url.host?.lowercased() == "open",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return }
        let items = components.queryItems ?? []
        let label = items.first(where: { $0.name == "label" })?.value
        if let id = items.first(where: { $0.name == "component" })?.value,
           model.requestAndroidApp(identifier: id, label: label) {
            return
        }
        if let pkg = items.first(where: { $0.name == "pkg" })?.value, !pkg.isEmpty {
            if let app = model.androidApps.store.catalog()?.apps.first(where: { $0.component.packageName == pkg }) {
                model.requestAndroidApp(app.component, label: label ?? app.label)
                return
            }
            Task { @MainActor in
                _ = await model.refreshAndroidApps(forAnOpen: true)
                if let app = model.androidApps.store.catalog()?.apps.first(where: { $0.component.packageName == pkg }) {
                    model.requestAndroidApp(app.component, label: label ?? app.label)
                }
            }
        }
    }

    func connect(_ scene: UIWindowScene) {
        guard window == nil else { return }
        let process = AndariumProcess.shared
        let entry = process.entry
        let model = process.model
        self.model = model
        model.screenDidChange(
            nativeScale: Double(scene.screen.nativeScale),
            maximumFramesPerSecond: scene.screen.maximumFramesPerSecond,
            displayGamutIsP3: WindowReading.showsDisplayP3(scene.screen.traitCollection.displayGamut))
        let window = UIWindow(windowScene: scene)
        entry.attachJitDisplay(to: window)
        window.rootViewController = AndariumHostingController(
            rootView: RootView(entry: entry).environment(model), model: model)
        self.window = window
        window.makeKeyAndVisible()
    }
}

/// Clean power-off returns to Home; a failed run waits for a fresh process.
struct RootView: View {
    @Environment(AppModel.self) private var model
    let entry: AppEntry

    /// What VoiceOver is told as a run begins (`AppModel.announceRunStart`);
    /// other screens speak for themselves from their first element.
    /// `keyBar`: the run has the key bar in place of the side keys (`AppModel.keyBarApplies`).
    static func spoken(_ phase: Phase, keyBar: Bool = false) -> String? {
        switch phase {
        case .running(.normal):
            if keyBar {
                String(localized: "Android is running. The keys at the bottom of the screen are Back, Home, Overview, Volume, Settings, and Power.")
            } else {
                String(localized: "Android is running. The side keys on the screen edge have Back, Home and Settings.")
            }
        case .running(.recovery):
            if keyBar {
                String(localized: "Recovery is running. The keys at the bottom of the screen are Up and Down to move, Power to choose, and Settings.")
            } else {
                String(localized: "Recovery is running. The side keys have Up and Down to move, Power to choose, and Settings.")
            }
        case .home, .booting, .failed:
            nil
        }
    }

    var body: some View {
        @Bindable var model = model
        ZStack {
            // The guest's display lives under the screens of the boot and the
            // run, so it is one view from the first frame to the last.
            GuestLayer()
                // The keyboard of the text message bar goes over Android; it
                // does not move it.
                .ignoresSafeArea(.keyboard)
            Group {
                switch model.phase {
                case .home:
                    HomeView(hints: entry.hints)
                case .booting(let kind):
                    BootView(kind: kind)
                        .id(kind)
                case .running(let mode):
                    SessionView(mode: mode)
                case .failed:
                    EndView()
                }
            }
            .transition(.opacity)
            if let busy = model.busy, !model.busyOverSheet {
                BusyOverlay(state: busy)
            }
            // While VoiceOver runs and Android's screen reader is off, the
            // card that asks about it; the model puts it away as it ends.
            if let card = model.session.reader.card, case .running = model.phase {
                ScreenReaderCard(card: card)
            }
            // Over everything the session shows, a Settings sheet aside: the
            // model closes it when the guest pauses.
            if let pause = model.spacePause {
                LowSpaceOverlay(
                    pause: pause, resume: { model.resumeAfterSpacePause() },
                    shutDown: { model.shutDownAfterSpacePause() },
                    checkAgain: { model.checkSpaceAfterPauseFailed() })
            }
        }
        // Toggles take the jade accent too, not the system green.
        .tint(Color.accentColor)
        // The views over Android's picture turn with it (`TurnedLayer`).
        .environment(\.androidTurn, model.androidTurn)
        .animation(.easeInOut(duration: 0.4), value: model.phase)
        // The key bar follows VoiceOver and the run (`AppModel+KeyBar.swift`).
        .task { model.followVoiceOver() }
        .onReceive(NotificationCenter.default.publisher(for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
            model.followVoiceOver()
        }
        .onChange(of: model.phase) { model.followRunForKeyBar() }
        .onChange(of: model.keyBarShown) { model.syncKeyBarShowing() }
        // A new screen replaces the old one under VoiceOver's cursor: it
        // starts again at the top, and hears what the run now is.
        .onChange(of: model.phase) { _, phase in
            model.announceRunStart(phase)
        }
        .animation(.easeInOut(duration: 0.2), value: model.busy != nil)
        .animation(.easeInOut(duration: 0.2), value: model.spacePause != nil)
        .animation(.easeInOut(duration: 0.2), value: model.session.reader.card)
        .rootAlert()
        .legacyInstallAlert()
        #if FEEDBACK_MAIL
        // The sheet the boot screen's notice opens: over every phase, so a
        // draft survives the boot that ends.
        .sendFeedbackFromBootSheet(model)
        #endif
        .task {
            await model.jitCoordinator.firstScreenAppeared()
            // The launch's automation work happens once per model: a scene
            // that connects again must not create, erase or start the guest
            // a second time.
            guard !Task.isCancelled, !model.launchApplied else { return }
            model.launchApplied = true
            await entry.applyDeferred(to: model)
        }
    }
}

/// The screens' alert (`AppModel.alert`). UIKit refuses it while a sheet is
/// coming or going or another alert or a share sheet is up, and SwiftUI does
/// not ask again: it is offered until it shows, and only its button puts it
/// away, or the model taking it back. It waits while
/// `AppModel.alertOfferWaits`.
private struct RootAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    /// The alert is taken away for a moment so that it is presented again.
    @State private var withdrawn = false
    /// The title of the alert the model held last.
    @State private var heldTitle: String?

    func body(content: Content) -> some View {
        content
            .alert(
                model.alert?.title ?? "",
                isPresented: Binding(get: { model.alert != nil && !model.alertOfferWaits && !withdrawn }, set: { _ in }),
                presenting: model.alert
            ) { shown in
                if shown.opensAdbSettings {
                    Button(AdbStartupWords.openSettings) {
                        model.answerAlert(shown.id)
                        model.openAdbSettings()
                    }
                }
                Button("OK", role: .cancel) { model.answerAlert(shown.id) }
            } message: { alert in
                Text(alert.message.keepingTogether)
            }
            .taskFollowingActive(id: model.alertOfferWaits ? nil : model.alert?.id) { active in
                if let title = model.alert?.title { heldTitle = title }
                if active {
                    await PresentedAlert.offer(
                        $withdrawn, while: { model.alert != nil && !model.alertOfferWaits },
                        unless: { PresentedAlert.holdsTheScreen })
                }
                guard !Task.isCancelled, model.alert == nil, let title = heldTitle else { return }
                await PresentedAlert.takeDown(titled: title, while: { model.alert == nil })
                if !Task.isCancelled { heldTitle = nil }
            }
    }
}

/// Settings' Install APK, when Android refused an app for the version it was
/// built for: the question over the install's overlay. The buttons answer;
/// nothing else closes it. It sits on a view of its own, since a view that
/// carries two alerts presents only one of them reliably.
private struct LegacyInstallAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    /// The alert is taken away for a moment so that it is presented again.
    @State private var withdrawn = false

    func body(content: Content) -> some View {
        content.background {
            Color.clear
                .accessibilityHidden(true)
                .taskFollowingActive(id: model.legacyInstallQuestion?.id) { await presentUntilShown(active: $0) }
                .alert(
                    LegacyInstallWords.title,
                    isPresented: Binding(get: { model.legacyInstallQuestion != nil && !withdrawn }, set: { _ in }),
                    presenting: model.legacyInstallQuestion
                ) { _ in
                    // Cancel is the alert's default: the bold button, and what Return does.
                    Button("Cancel", role: .cancel) { model.answerLegacyInstall(installAnyway: false) }
                        .keyboardShortcut(.defaultAction)
                    Button(LegacyInstallWords.install) { model.answerLegacyInstall(installAnyway: true) }
                } message: { _ in
                    Text(LegacyInstallWords.message.keepingTogether)
                }
        }
    }
}

extension LegacyInstallAlert {
    /// UIKit refuses an alert while a popover (the side keys' tip) or a sheet is
    /// coming or going, and SwiftUI does not ask again: the alert is offered
    /// while the question stands. An alert that is up, whoever's it is, is left
    /// alone: UIKit shows ours after it.
    fileprivate func presentUntilShown(active: Bool) async {
        // The question's own life bounds the offer: its id is the task's, so an
        // answer, the overlay's Cancel or the guest ending cancels the task.
        if active {
            await PresentedAlert.offer(
                $withdrawn, while: { model.legacyInstallQuestion != nil }, unless: { PresentedAlert.isUp })
        }
        guard !Task.isCancelled, model.legacyInstallQuestion == nil else { return }
        await PresentedAlert.takeDown(titled: LegacyInstallWords.title, while: { model.legacyInstallQuestion == nil })
    }
}

/// A task that starts again when `id` changes and when the application
/// becomes or stops being active, and is told which: an alert is offered again
/// only while it is. The application's own state is read, never SwiftUI's
/// scenePhase (`TextMessageBarOverlay`).
private struct TaskFollowingActive: ViewModifier {
    let id: AnyHashable?
    let action: @MainActor (Bool) async -> Void
    @State private var active = false

    func body(content: Content) -> some View {
        content
            .onAppear { active = UIApplication.shared.applicationState == .active }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                active = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                active = false
            }
            .task(id: [id, AnyHashable(active)]) { await action(active) }
    }
}

extension View {
    func taskFollowingActive(id: AnyHashable?, _ action: @escaping @MainActor (Bool) async -> Void) -> some View {
        modifier(TaskFollowingActive(id: id, action: action))
    }
}

/// What UIKit presents now, for the alerts and questions that must not stand
/// without being on screen.
enum PresentedAlert {
    /// What each window presents now, from its root up.
    private static var chains: [[UIViewController]] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .compactMap(\.rootViewController)
            .map { Array(sequence(first: $0, next: \.presentedViewController).dropFirst()) }
    }

    /// The UIKit alert that is the topmost presentation of a window now, if one is.
    static var top: UIAlertController? { chains.lazy.compactMap { $0.last as? UIAlertController }.first }

    /// Whether a UIKit alert is the topmost presentation of any window now.
    static var isUp: Bool { top != nil }

    /// Whether a window presents something the screens' alert waits for: an
    /// alert, or a share sheet the person is using.
    static var holdsTheScreen: Bool {
        chains.joined().contains { $0 is UIAlertController || $0 is UIActivityViewController }
    }

    /// Whether any window presents anything now but a popover, such as the side
    /// keys' tip.
    static var sheetOrAlertIsPresented: Bool { chains.joined().contains { $0.modalPresentationStyle != .popover } }

    /// Whether something is on its way on or off screen: SwiftUI may still bring
    /// the alert after it, and one withdrawn then would show and go.
    private static var isMoving: Bool { chains.joined().contains { $0.isBeingPresented || $0.isBeingDismissed } }

    /// Takes down the alert titled `title` that has nothing to stand for, as long
    /// as that is so (`gone`). SwiftUI takes an alert down when its binding turns
    /// false, but one that was offered again (`offer`) can stay up with nothing
    /// to answer, over the screens. After a moment, in which SwiftUI's own
    /// take-down ends, the one still up is taken down here.
    static func takeDown(titled title: String, while gone: () -> Bool) async {
        do { try await Task.sleep(for: .seconds(1)) } catch { return }
        for _ in 0..<50 {
            let alerts = chains.joined().compactMap { $0 as? UIAlertController }
            guard gone(), let alert = alerts.last(where: { $0.title == title }) else { return }
            if !alert.isBeingDismissed { alert.dismiss(animated: true) }
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
    }

    /// Takes an alert away and offers it again, every half second while it
    /// `stands`, unless something it waits for is `held` on screen.
    static func offer(_ withdrawn: Binding<Bool>, while stands: () -> Bool, unless held: () -> Bool) async {
        defer { withdrawn.wrappedValue = false }
        while stands() {
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            guard stands() else { return }
            guard !held(), !isMoving else { continue }
            withdrawn.wrappedValue = true
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            withdrawn.wrappedValue = false
        }
    }
}

extension View {
    fileprivate func rootAlert() -> some View { modifier(RootAlert()) }
    fileprivate func legacyInstallAlert() -> some View { modifier(LegacyInstallAlert()) }
}
