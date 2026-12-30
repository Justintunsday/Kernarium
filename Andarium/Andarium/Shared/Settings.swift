// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Settings while the guest runs, opened from the side keys. It slides up over
/// the guest, which keeps running behind it: install an app from Files and
/// browse the guest's files (the first sections, where the side keys' tip
/// points), watch the stats, set how far the closed side keys fade when left
/// alone, connect a computer with adb, make a bug report,
/// turn Android's screen reader on and off and, last, choose what
/// Android does when they leave (its own Background section). In Recovery it
/// offers its own controls and log, the stats and adb. An operation on
/// the guest dismisses Settings and shows the full-screen progress, and then how
/// it ended. It opens at half height, or at the full height. While VoiceOver
/// runs it has the full height alone, and the screen reader's switch follows
/// the first sections.
struct SessionSettingsSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    /// The command whose copy button was pressed last, until its feedback ends.
    @State private var copied: CopiedCommand?
    @State private var copyReset: Task<Void, Never>?
    private enum RecoveryAction: String, Equatable {
        case rebootSystem = "reboot"
        case rebootRecovery = "reboot-recovery"
        case powerOff = "power-off"
        case forceStop = "force-stop"

        var dialogTitle: String {
            switch self {
            case .rebootSystem: String(localized: "Reboot to Android?")
            case .rebootRecovery: String(localized: "Reboot to Recovery?")
            case .powerOff: String(localized: "Power off Recovery?")
            case .forceStop: String(localized: "Force stop Recovery?")
            }
        }

        var buttonTitle: String {
            switch self {
            case .rebootSystem: String(localized: "Reboot to Android")
            case .rebootRecovery: String(localized: "Reboot to Recovery")
            case .powerOff: String(localized: "Power off")
            case .forceStop: String(localized: "Force stop")
            }
        }

        var role: ButtonRole? {
            self == .forceStop ? .destructive : nil
        }

        var message: String {
            switch self {
            case .rebootSystem, .rebootRecovery, .powerOff:
                String(localized: "An update in progress will be interrupted.")
            case .forceStop:
                String(localized: "An update in progress will be interrupted. To start the virtual machine again, close Andarium in the App Switcher and open it again.")
            }
        }
    }

    @State private var confirmingStop = false
    @State private var confirmingRecoveryAction: RecoveryAction?
    @State private var filesBarInset: CGFloat = 0
    @State private var filesBarHeight: CGFloat = 0
    @State private var detent: PresentationDetent
    /// VoiceOver runs: the full height alone, and nothing behind the sheet
    /// takes a touch.
    private let voiceOver: Bool
    /// The Old app compatibility page is pushed.
    @State private var oldAppsOpen = false
    /// The Add to Home Screen page is pushed.
    @State private var addToHomeOpen = false
    /// The Port forwarding page is pushed.
    @State private var portForwardingOpen = false
    /// VoiceOver's focus on the ADB over network switch, taken there when the alert's button asked for it.
    @AccessibilityFocusState private var adbSwitchFocused: Bool

    init(large: Bool, voiceOver: Bool = false) {
        self.voiceOver = voiceOver
        _detent = State(initialValue: large || voiceOver ? .large : .medium)
    }

    var body: some View {
        let session = model.session
        NavigationStack(path: fileRoute) {
            ScrollViewReader { proxy in
                List {
                    if offersInstall { apps }
                    if offersRecoveryActions { recoveryControls }
                    if normalSession, model.capabilities.guestFiles, model.fileBrowser != nil { files }
                    // While VoiceOver runs, the screen reader's switch is a few flicks into Settings.
                    if voiceOver { screenReader(session) }
                    if model.capabilities.statistics { stats(session) }
                    sideKeys
                    // The thermal session runs in a normal run; Recovery has no HAL.
                    if normalSession { PerformanceSection() }
                    if normalSession { iosKeyboardSection(session) }
                    if model.host.supportsPointer { pointer }
                    if let probe = model.inputProbe { inputProbe(probe) }
                    if normalSession,
                        model.capabilities.adbOverNetwork || model.capabilities.textMessages
                            || model.offersPortForwarding
                    {
                        developer(session)
                    } else if recoverySession, model.capabilities.adbOverNetwork {
                        adbOverNetwork(session)
                    }
                    if normalSession, model.capabilities.bugReport { diagnostics }
                    if offersRecoveryLog { recoveryDiagnostics }
                    if !voiceOver { screenReader(session) }
                    #if !NO_BACKGROUND_MODES
                    background
                    #endif
                }
                .task {
                    let asked = model.settingsScrollRequest
                    guard let target = asked ?? model.sessionPreset.settingsScroll else { return }
                    model.settingsScrollRequest = nil
                    try? await Task.sleep(for: .milliseconds(500))
                    proxy.scrollTo(target, anchor: .top)
                    // The ADB over network alert's button brought the person here: VoiceOver goes to the switch.
                    guard asked == "developer" else { return }
                    // The focus can move only to a row VoiceOver has been told of.
                    try? await Task.sleep(for: .milliseconds(300))
                    adbSwitchFocused = true
                }
                .task {
                    // A launch argument of the preview opens the page directly.
                    guard model.sessionPreset.oldAppsPage else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    oldAppsOpen = true
                }
                .task {
                    guard model.sessionPreset.portForwardPage, model.offersPortForwarding else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    portForwardingOpen = true
                }
                .task {
                    // The preview shows a Recovery control's confirmation as a tap would.
                    guard let action = model.sessionPreset.recoveryConfirm.flatMap(RecoveryAction.init(rawValue:))
                    else { return }
                    try? await Task.sleep(for: .milliseconds(700))
                    confirmingRecoveryAction = action
                }
                .task {
                    guard model.sessionPreset.addToHomePage, model.hostOffersAddToHomeScreen else { return }
                    try? await Task.sleep(for: .milliseconds(400))
                    addToHomeOpen = true
                }
            }
            .listSectionSpacing(.compact)
            .endingAboveFilesBar(filesBarHeight)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done", systemImage: "checkmark", action: close)
                }
            }
            .navigationDestination(for: FolderRoute.self) { route in
                if let browser = model.fileBrowser {
                    FolderPage(browser: browser, route: route, close: close)
                }
            }
            .navigationDestination(isPresented: $oldAppsOpen) { OldAppsPage() }
            .navigationDestination(isPresented: $portForwardingOpen) { PortForwardingPage() }
            .navigationDestination(isPresented: $addToHomeOpen) {
                AddToHomeScreenPage(query: model.sessionPreset.addToHomeQuery ?? "")
            }
        }
        #if FEEDBACK_MAIL
        .sendFeedbackSheet(model)
        #endif
        // A picker that failed (Install APK and the file browser's Import are
        // here): the alert is the sheet's own, which keeps the sheet open.
        .background {
            Color.clear
                .accessibilityHidden(true)
                .alert(
                    model.documentPickerProblem?.title ?? "",
                    isPresented: Binding(
                        get: { model.documentPickerProblem != nil },
                        set: { if !$0 { model.documentPickerProblem = nil } }),
                    presenting: model.documentPickerProblem
                ) { _ in
                    Button("OK", role: .cancel) {}
                } message: { problem in
                    Text(problem.message.keepingTogether)
                }
        }
        .environment(\.filesBarHeight, filesBarHeight)
        // The bar is outside the pages, so folders slide under it.
        .safeAreaBar(edge: .bottom) {
            if let browser = model.fileBrowser,
               (model.filesAvailable && browser.browsing) || browser.transfer != nil || browser.conflict != nil {
                FilesBar(browser: browser, usable: model.filesAvailable, bottomInset: filesBarInset)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .readFilesBarHeight(into: $filesBarHeight)
        .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.bottom } action: { filesBarInset = $0 }
        .animation(.snappy, value: model.fileBrowser?.browsing)
        // A running transfer would end with the sheet, and so would a forward's
        // draft that is not applied.
        .interactiveDismissDisabled(model.fileBrowser?.running == true || model.session.portForwarding.draftPending)
        .confirmationDialog("Stop the transfer?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop and Close", role: .destructive) {
                model.fileBrowser?.closeTransfer()
                dismiss()
            }
            Button("Keep Going", role: .cancel) {}
        }
        // An alert, as the one that stops the virtual machine (`BootView`): on iPhone and iPad a
        // confirmation dialog is a popover that shows no Cancel.
        .alert(
            confirmingRecoveryAction?.dialogTitle ?? "",
            isPresented: Binding(
                get: { confirmingRecoveryAction != nil },
                set: { if !$0 { confirmingRecoveryAction = nil } }),
            presenting: confirmingRecoveryAction
        ) { action in
            Button(action.buttonTitle, role: action.role) {
                dismiss()
                switch action {
                case .rebootSystem: model.rebootRecovery(to: .system)
                case .rebootRecovery: model.rebootRecovery(to: .recovery)
                case .powerOff: model.powerOffRecovery()
                case .forceStop: model.forceStopRecovery()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(action.message)
        }
        // A browser wants the room.
        .onChange(of: model.fileBrowser?.browsing) { _, browsing in
            if browsing == true { detent = .large }
        }
        .task { await model.watchSettings() }
        .onDisappear {
            model.fileBrowser?.sheetClosed()
            model.documentPickerProblem = nil
        }
        .presentationDetents(voiceOver ? [.large] : [.medium, .large], selection: $detent)
        .presentationSizing(SettingsSizing(page: voiceOver))
        .presentationBackground(Color(.systemGroupedBackground))
        .presentationBackgroundInteraction(voiceOver ? .disabled : .enabled(upThrough: .medium))
        // VoiceOver turned on with the sheet up. It stays at the full height
        // when VoiceOver turns off again, until it is dragged down.
        .onChange(of: voiceOver) { _, on in
            if on { detent = .large }
        }
        // The picker takes a copy of the file (`CopyDocumentPicker`).
        .documentCopyPicker(isPresented: $importing, types: InstallRefusal.pickerTypes) { result in
            switch result {
            case .success(let picked):
                guard let url = picked.urls.first else { return }
                model.installPicked(url, staged: picked.folder)
                dismiss()
            case .failure(let error):
                model.documentPickerFailed(error, title: AppModel.installFailure)
            }
        }
    }

    private var fileRoute: Binding<[FolderRoute]> {
        Binding(get: { model.fileBrowser?.route ?? [] }, set: { model.fileBrowser?.route = $0 })
    }

    /// Done, here or on a folder. A running transfer would end with the
    /// sheet, so that is asked first.
    private func close() {
        if model.fileBrowser?.running == true {
            confirmingStop = true
        } else {
            dismiss()
        }
    }

    private var normalSession: Bool {
        if case .running(.normal) = model.phase { return true }
        return false
    }

    private var recoverySession: Bool {
        if case .running(.recovery) = model.phase { return true }
        return false
    }

    /// Whether this session has Install APK: the rule the side keys' tip
    /// reads to point here, one function for both.
    private var offersInstall: Bool {
        guard case .running(let mode) = model.phase else { return false }
        return model.capabilities.offersApkInstall(in: mode)
    }

    private var offersRecoveryActions: Bool {
        guard case .running(let mode) = model.phase else { return false }
        return model.capabilities.offersRecoveryActions(in: mode)
    }

    private var offersRecoveryLog: Bool {
        guard case .running(let mode) = model.phase else { return false }
        return model.capabilities.offersRecoveryLog(in: mode)
    }

    #if !NO_BACKGROUND_MODES
    // MARK: Background

    /// Home's "When you leave", the same row with the same choices and notes,
    /// so the choice can change while Android runs: the leave after reads it
    /// (`AppModel.setBackgroundMode`). A section of its own, under the title
    /// Home's has, below the others, drawn where Home's is (there is a choice).
    @ViewBuilder
    private var background: some View {
        if normalSession, let guest = model.guest, model.backgroundOffer.isChoice {
            let inForce = model.backgroundOffer.effective(guest.background)
            Section {
                BackgroundModeRow(inForce: inForce, padded: false, identifier: "settings-background-menu")
            } header: {
                BackgroundWords.sectionTitle
            } footer: {
                Text(BackgroundWords.note(inForce))
            }
            .id("background")
        }
    }
    #endif

    // MARK: Accessibility

    @ViewBuilder
    private func screenReader(_ session: SessionState) -> some View {
        if normalSession, model.capabilities.screenReader { accessibility(session) }
    }

    /// Android's screen reader, TalkBack or another, and Android's own
    /// Accessibility page. The switch follows what Android reports, read while
    /// Settings is open (`AppModel.watchSettings`), and the line under it says
    /// every state the switch cannot: not read yet, no answer, no screen reader
    /// in the image, one that only Android's page can turn off, a change under
    /// way or failed, a transfer that holds the channel.
    private func accessibility(_ session: SessionState) -> some View {
        let reader = session.reader
        let row = model.screenReaderRow
        let unavailable = row == .unavailable
        return Section {
            Toggle(isOn: Binding(get: { reader.isOn }, set: { model.setScreenReader($0) })) {
                HStack(spacing: 12) {
                    IconTile(symbol: "accessibility", color: unavailable ? .gray : .accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ScreenReaderWords.title)
                        if let line = row.line {
                            Text(line)
                                .font(.footnote)
                                .foregroundStyle(row.isFailure ? Color.red : Color.secondary)
                        }
                        if case .failed(_, let reason) = row {
                            Text(reason.keepingTogether)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .disabled(!model.screenReaderCanChange)
            .accessibilityIdentifier("settings-talkback")
            if row.offersTryAgain {
                Button(ScreenReaderWords.tryAgain) {
                    switch row {
                    case .failed(let on, _): model.setScreenReader(on)
                    default: Task { await model.refreshScreenReader() }
                    }
                }
                .accessibilityIdentifier("settings-talkback-try-again")
            }
            Button {
                // Android's page opens on the virtual machine's screen, behind the sheet.
                dismiss()
                model.openAccessibilitySettings()
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "slider.horizontal.3", color: reader.isOn ? .accentColor : .gray)
                    Text(ScreenReaderWords.androidSettings)
                        .foregroundStyle(reader.isOn ? Color.accentColor : Color.secondary)
                    Spacer()
                }
            }
            // VoiceOver can read Android's page only while the screen reader is on.
            .disabled(!reader.isOn)
            .accessibilityIdentifier("settings-accessibility-settings")
        } header: {
            Text(ScreenReaderWords.section)
        } footer: {
            Text(unavailable ? ScreenReaderWords.footerUnavailable : ScreenReaderWords.footer)
        }
        .id("accessibility")
    }

    // MARK: File browser

    private var files: some View {
        Section("File browser") {
            NavigationLink(value: FolderRoute(path: GuestPath.root)) {
                HStack(spacing: 12) {
                    IconTile(symbol: "folder.fill")
                    Text("Internal storage")
                }
            }
        }
    }

    // MARK: Diagnostics

    /// Tapping the row starts at once.
    private var diagnostics: some View {
        Section("Diagnostics") {
            #if FEEDBACK_MAIL
            if model.feedbackAddress != nil { SendFeedbackEntrance() }
            #endif
            Button {
                dismiss()
                model.createBugReport()
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "ladybug.fill")
                    Text("Create bug report\u{2026}")
                        .foregroundStyle(Color.accentColor)
                    Spacer()
                }
            }
            // The guest's one adb channel is busy with the transfer.
            .disabled(model.fileBrowser?.busy == true)
        }
        .id("diagnostics")
    }

    // MARK: Recovery

    /// The two ways to restart, and under them, in a group of their own, the two ways to stop. Every row
    /// opens a confirmation, and says so with its ellipsis. One colour for the icons; Force stop alone is red.
    @ViewBuilder
    private var recoveryControls: some View {
        Section("Recovery") {
            recoveryRow(
                .rebootSystem, Text("Reboot to Android\u{2026}"), symbol: "arrow.clockwise",
                identifier: "settings-recovery-reboot-system")
            recoveryRow(
                .rebootRecovery, Text("Reboot to Recovery\u{2026}"), symbol: "arrow.counterclockwise",
                identifier: "settings-recovery-reboot-recovery")
        }
        .id("recovery")
        Section {
            recoveryRow(
                .powerOff, Text("Power off\u{2026}"), symbol: "power", identifier: "settings-recovery-power-off")
            recoveryRow(
                .forceStop, Text("Force stop\u{2026}"), symbol: "xmark.octagon.fill",
                identifier: "settings-recovery-force-stop")
        }
    }

    private func recoveryRow(
        _ action: RecoveryAction, _ title: Text, symbol: String, identifier: String
    ) -> some View {
        let destructive = action == .forceStop
        return Button(role: action.role) {
            confirmingRecoveryAction = action
        } label: {
            HStack(spacing: 12) {
                IconTile(symbol: symbol, color: destructive ? .red : .accentColor)
                title
                    .foregroundStyle(destructive ? Color.red : Color.accentColor)
                Spacer()
            }
        }
        .accessibilityIdentifier(identifier)
    }

    private var recoveryDiagnostics: some View {
        Section("Diagnostics") {
            Button {
                dismiss()
                model.saveRecoveryLog()
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "doc.text.magnifyingglass")
                    Text("Save recovery log\u{2026}")
                        .foregroundStyle(Color.accentColor)
                    Spacer()
                }
            }
            .accessibilityIdentifier("settings-save-recovery-log")
        }
        .id("diagnostics")
    }

    // MARK: Apps

    private var apps: some View {
        Section("Apps") {
            Button {
                importing = true
            } label: {
                HStack(spacing: 12) {
                    IconTile(symbol: "square.and.arrow.down.fill")
                    // The name gets its width first: it wraps only when the
                    // line is too narrow for it alone, and the hint beside
                    // it gives way.
                    Text("Install APK\u{2026}")
                        .foregroundStyle(Color.accentColor)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                    Text("From Files")
                        .font(.subheadline)
                        .foregroundStyle(Color(.secondaryLabel))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
            .disabled(model.fileBrowser?.busy == true)
            // Offered only when the last listing found an app it can apply to.
            if model.session.oldApps.offered { OldAppsRow { oldAppsOpen = true } }
            // Offered while Android runs and its image lists apps.
            if model.offersAddToHomeScreen { AddToHomeScreenRow { addToHomeOpen = true } }
        }
    }

    // MARK: Developer

    /// ADB over network with its footer, and, as a group of its own under that
    /// footer, the entrances to port forwarding and the text message bar, so
    /// the footer describes the toggle alone.
    @ViewBuilder
    private func developer(_ session: SessionState) -> some View {
        if model.capabilities.adbOverNetwork { adbOverNetwork(session) }
        if model.offersPortForwarding || model.offersTextMessage {
            Section {
                if model.offersPortForwarding { PortForwardingRow { portForwardingOpen = true } }
                if model.offersTextMessage { textMessageRow }
            } header: {
                // The group stands alone only where there is no ADB section above it.
                if !model.capabilities.adbOverNetwork { Text("Developer") }
            }
            .id(model.capabilities.adbOverNetwork ? "text-message" : "developer")
        }
    }

    private func adbOverNetwork(_ session: SessionState) -> some View {
        Section {
            Toggle(isOn: Binding(get: { session.adb }, set: { model.setAdbOverNetwork($0) })) {
                HStack(spacing: 12) {
                    IconTile(symbol: "terminal.fill", color: session.adb ? .accentColor : .gray)
                    Text("ADB over network")
                }
            }
            .disabled(!session.adb && !model.adbOverNetworkAvailable)
            .accessibilityFocused($adbSwitchFocused)
            // Recovery has no boot of Android for the choice to act at.
            if !recoverySession {
                Toggle(isOn: Binding(get: { model.keepsAdbOverNetwork }, set: { model.setKeepAdbOverNetwork($0) })) {
                    Text(
                        "Start with Android",
                        comment: "The switch under ADB over network: turn ADB over network on each time Android starts."
                    )
                }
                // With USB debugging off it could only be cleared again.
                .disabled(!model.keepsAdbOverNetwork && !model.adbOverNetworkAvailable)
            }
            if recoverySession {
                Picker("Access", selection: Binding(
                    get: { session.recoveryAdbScope },
                    set: { model.setRecoveryAdbScope($0) })) {
                    Text("USB and this device").tag(AdbBindScope.loopbackOnly)
                    Text("Local network").tag(AdbBindScope.allInterfaces)
                }
                .accessibilityIdentifier("settings-recovery-adb-scope")
                recoveryAdbWho(session.recoveryAdbScope)
            }
            if session.adb {
                // One heading for each place a command is run, and the commands for it.
                let port = AdbNetworkBridge.defaultPort
                if recoverySession, session.recoveryAdbScope == .loopbackOnly {
                    connectCommands(
                        [
                            ConnectCommand(verb: "iproxy", target: "\(port) \(port)"),
                            ConnectCommand(verb: "adb connect", target: "127.0.0.1:\(port)"),
                        ],
                        place: "usb", heading: "Over USB from a computer, run:")
                } else if let address = session.adbAddress {
                    connectCommands(
                        [ConnectCommand(verb: "adb connect", target: "\(address):\(port)")],
                        place: "network", heading: "On a computer on the same network, run:")
                } else {
                    Text("Only apps on this device can connect until this device joins Wi-Fi.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 4)
                }
                // The listener is open to the device's own apps with or without Wi-Fi.
                connectCommands(
                    [ConnectCommand(verb: "adb connect", target: "127.0.0.1:\(port)")],
                    place: "device", heading: "In an app on this device, run:")
            }
        } header: {
            Text("Developer")
        } footer: {
            if let problem = session.adbProblem {
                Text(problem).foregroundStyle(.red)
            } else if recoverySession {
                // Off, the line under Access has said who can connect.
                if session.adb { Text("ADB over network turns off when Recovery restarts or stops.") }
            } else if session.adb {
                if model.keepsAdbOverNetwork {
                    Text(
                        "Android asks before a new computer or app connects. ADB over network turns on each time Android starts until USB debugging or Start with Android is turned off.",
                        comment:
                            "Under ADB over network while it is on and Start with Android is on. ADB over network and Start with Android are the switches above; USB debugging is Android's setting."
                    )
                } else {
                    Text(
                        "Android asks before a new computer or app connects. This turns off when Android stops or USB debugging goes off."
                    )
                }
            } else if !model.adbOverNetworkAvailable {
                Text("Turn on USB debugging in Android\u{2019}s Developer options first.")
            } else if model.keepsAdbOverNetwork {
                Text(
                    "Lets a computer on your network, or an app on this device, connect with adb. ADB over network turns on each time Android starts until USB debugging or Start with Android is turned off.",
                    comment: "Under ADB over network while it is off and Start with Android is on.")
            } else {
                Text("Lets a computer on your network, or an app on this device, connect with adb.")
            }
        }
        .id("developer")
    }

    /// Under Access, who can connect with the choice made: nothing asks before a connection in
    /// Recovery. The warning of the local network has an orange sign and its sentence in the text
    /// colour (orange text is too faint on the row); the sign is the sentence's first baseline and
    /// says nothing more to VoiceOver.
    private func recoveryAdbWho(_ scope: AdbBindScope) -> some View {
        let network = scope == .allInterfaces
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: network ? "exclamationmark.triangle.fill" : "info.circle")
                .foregroundStyle(network ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
            Group {
                if network {
                    Text("Any device on your network can connect without confirmation.")
                } else {
                    Text("A computer over USB or an app on this device can connect without confirmation.")
                }
            }
            .foregroundStyle(network ? Color.primary : Color.secondary)
            Spacer(minLength: 0)
        }
        .font(.subheadline)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings-recovery-adb-who")
    }

    /// The entrance to the text message bar: Settings closes, as Install APK
    /// does, and the bar comes up over Android.
    private var textMessageRow: some View {
        Button {
            dismiss()
            model.presentTextMessage()
        } label: {
            HStack(spacing: 12) {
                IconTile(symbol: "message.fill")
                Text(SmsMessages.row)
                    .foregroundStyle(Color.accentColor)
                Spacer(minLength: 0)
            }
        }
        // The guest's one adb channel is busy with the transfer.
        .disabled(model.fileBrowser?.busy == true)
        .accessibilityIdentifier("settings-text-message")
    }

    /// The commands to type, under the line that says where, each with a button that copies it.
    /// `place` tells the places apart: the same command can stand under two headings.
    private func connectCommands(
        _ commands: [ConnectCommand], place: String, heading: LocalizedStringKey
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(heading)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ForEach(commands, id: \.self) { command in
                connectCommand(command, place: place)
            }
        }
        .padding(.vertical, 4)
        .id("adb-commands-\(place)")
    }

    private func connectCommand(_ command: ConnectCommand, place: String) -> some View {
        let key = CopiedCommand(place: place, command: command.text)
        return HStack(spacing: 10) {
            // It is read to be typed, in one size for every command: on one line, or, where the
            // line is too narrow for it, the verb over the target.
            ViewThatFits(in: .horizontal) {
                Text(command.text)
                    .lineLimit(1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(command.verb)
                    Text(command.target)
                }
            }
            .font(.system(.footnote, design: .monospaced).weight(.medium))
            .textSelection(.enabled)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityRepresentation { Text(verbatim: command.text) }
            Button {
                PasteboardCopy.write(command.text) {
                    withAnimation(.snappy) { copied = key }
                    // The feedback of an earlier press does not end this one's.
                    copyReset?.cancel()
                    copyReset = Task {
                        try? await Task.sleep(for: .seconds(1.6))
                        guard !Task.isCancelled else { return }
                        withAnimation(.snappy) { copied = nil }
                    }
                }
            } label: {
                Image(systemName: copied == key ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 15, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(copied == key ? "Copied" : "Copy command")
            // The rows that have this button: the command tells them apart.
            .accessibilityValue(command.text)
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .frame(minHeight: 46)
        .background(Color(.tertiarySystemFill), in: .rect(cornerRadius: 12, style: .continuous))
    }

    // MARK: iOS Keyboard

    private func iosKeyboardSection(_ session: SessionState) -> some View {
        Section {
            Toggle(isOn: Binding(get: { model.iosKeyboard }, set: { model.setIosKeyboard($0) })) {
                VStack(alignment: .leading, spacing: 2) {
                    rowLabel("Use iOS keyboard", symbol: "keyboard")
                    if let note = iosKeyboardNote(session.iosKeyboardStatus) {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .accessibilityIdentifier("iosKeyboard")
        } footer: {
            Text("Replaces Android's on-screen keyboard with the iOS keyboard, supporting Chinese Pinyin, Emoji, third-party iOS keyboards, and clipboard sync.")
        }
    }

    private func iosKeyboardNote(_ status: IosKeyboardStatus) -> String? {
        switch status {
        case .off: return nil
        case .waitingForBoot: return "Waiting for Android to finish starting"
        case .installing: return "Setting up Android keyboard bridge…"
        case .connecting: return "Connecting to Android keyboard bridge…"
        case .ready: return "Active"
        case .failed(let message): return "Unavailable: \(message)"
        }
    }

    // MARK: Pointer

    /// Off, Android sees a mouse with its own cursor; on, the pointer's clicks
    /// are touches, as a game that only understands touch needs.
    private var pointer: some View {
        Section {
            Toggle(isOn: Binding(get: { model.pointerAsTouch }, set: { model.setPointerAsTouch($0) })) {
                rowLabel("Use the pointer as touch", symbol: "cursorarrow.click")
            }
            .accessibilityIdentifier("pointerAsTouch")
        }
    }

    /// The text field a UI test types into while Settings is open.
    private func inputProbe(_ probe: InputProbe) -> some View {
        @Bindable var probe = probe
        return Section {
            TextField(text: $probe.fieldText) { Text(verbatim: "Input probe") }
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("inputProbeField")
        }
    }

    // MARK: Side keys

    /// How far the closed side keys fade once left alone, from 20 to 100
    /// percent (`SideKeysOverlay`).
    private var sideKeys: some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                // The slider is the row's one stop: it carries the title and the
                // value, so the line above it is for the eye alone. Each text is
                // hidden as well as the line: hiding the line alone left its title
                // a stop of its own once Settings was hosted a second time.
                LabeledContent {
                    value(Self.percent(model.sideKeysIdleOpacity))
                        .accessibilityHidden(true)
                } label: {
                    rowLabel("Side keys opacity when idle", symbol: "capsule.portrait")
                        .accessibilityHidden(true)
                }
                .accessibilityHidden(true)
                Slider(
                    value: Binding(
                        get: { model.sideKeysIdleOpacity },
                        set: { model.sideKeysIdleOpacity = SideKeysPreference.clampedIdleOpacity($0) }),
                    in: SideKeysPreference.minimumIdleOpacity...1,
                    step: SideKeysPreference.idleOpacityStep
                )
                .accessibilityLabel("Side keys opacity when idle")
                .accessibilityValue(Self.percent(model.sideKeysIdleOpacity))
                .accessibilityIdentifier("sideKeysIdleOpacity")
            }
        }
        .id("sideKeys")
    }

    private static func percent(_ opacity: Double) -> String {
        opacity.formatted(.percent.precision(.fractionLength(0)))
    }

    // MARK: Stats

    private func stats(_ session: SessionState) -> some View {
        @Bindable var session = session
        let memoryMiB = model.guest?.memoryMiB ?? Limits.defaultMemoryRangeMiB.lowerBound
        #if !NO_JIT
        let jit = model.runOnJit
        #endif
        return Section("Stats") {
            LabeledContent {
                HStack(spacing: 10) {
                    // The engine this run is on, where there is one to say.
                    #if !NO_JIT
                    if let jit { JitTag(jit: jit) }
                    #endif
                    Sparkline(values: session.readout.history)
                        .frame(width: 44, height: 18)
                    value(session.readout.cpuText)
                        .frame(minWidth: 44, alignment: .trailing)
                }
            } label: {
                rowLabel("CPU", symbol: "cpu")
            }
            // The rows read the statistics while the section shows; the CPU
            // row stands for it, since a modifier on the section would apply
            // to every row.
            .onAppear { model.statistics(.settings, visible: true) }
            .onDisappear { model.statistics(.settings, visible: false) }
            LabeledContent {
                usage(session.readout.memoryText(of: memoryMiB), share: session.readout.memoryFraction(of: memoryMiB))
            } label: {
                rowLabel("Memory", symbol: "memorychip")
            }
            LabeledContent {
                usage(session.readout.vramText, share: session.readout.vramFraction)
            } label: {
                rowLabel("VRAM", symbol: "cube")
            }
            if !recoverySession {
                LabeledContent {
                    value(session.readout.fpsText)
                } label: {
                    rowLabel("Frame rate", symbol: "speedometer")
                }
            }
            Toggle(isOn: $session.showStats.animation(.snappy)) {
                rowLabel("Show on screen", symbol: "rectangle.topthird.inset.filled")
            }
        }
        .id("stats")
    }

    /// A figure of memory in use after a bar of its share, as the CPU
    /// figure follows its sparkline.
    private func usage(_ text: String, share: Double?) -> some View {
        HStack(spacing: 10) {
            ShareBar(share: share)
                .frame(width: 44, height: 6)
            value(text)
        }
    }

    private func rowLabel(_ title: LocalizedStringKey, symbol: String) -> some View {
        HStack(spacing: 12) {
            IconTile(symbol: symbol)
            Text(title)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func value(_ text: String) -> some View {
        Text(text)
            .font(.system(.body, design: .rounded).weight(.medium))
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .contentTransition(.numericText())
    }
}

/// A command to type, in the two parts it may break between.
private struct ConnectCommand: Hashable {
    let verb: String
    let target: String

    var text: String { "\(verb) \(target)" }
}

/// The command a press of Copy last copied, and the place it stands in: the same command can stand
/// under two headings, and a press ticks only the row it was on.
private struct CopiedCommand: Equatable {
    let place: String
    let command: String
}

extension View {
    /// Settings over a session, which hides the status bar. The sheet is
    /// handed the model and keeps the status bar hidden too: on a Mac, SwiftUI
    /// reads a sheet's presentation preferences before the sheet inherits the
    /// session's environment, and a full-height sheet whose status bar differs
    /// from the session's flips its visibility on every layout until AppKit
    /// ends the application.
    func sessionSettings(isPresented: Binding<Bool>, large: Bool, model: AppModel) -> some View {
        sheet(isPresented: isPresented, onDismiss: { model.settingsDismissed() }) {
            PresentedSessionSettings(large: large, model: model)
        }
    }
}

/// A page's size while `page`, and the system's own otherwise. With the full
/// height as its only one, a sheet of the system's own size is a small card in
/// the middle of an iPad.
private struct SettingsSizing: PresentationSizing {
    let page: Bool

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        page
            ? PagePresentationSizing.page.proposedSize(for: root, context: context)
            : AutomaticPresentationSizing.automatic.proposedSize(for: root, context: context)
    }
}

/// The sheet as it is presented over a session. While VoiceOver runs it has the
/// full height alone: at less it is not modal, and VoiceOver gives a touch meant
/// for it to what is behind, where Android's screen reader makes the display one
/// element as large as the screen.
private struct PresentedSessionSettings: View {
    let large: Bool
    let model: AppModel
    /// Read when the sheet comes up and whenever VoiceOver turns on or off
    /// while it is up.
    @State private var voiceOver: Bool

    init(large: Bool, model: AppModel) {
        self.large = large
        self.model = model
        _voiceOver = State(initialValue: model.voiceOverRunning())
    }

    var body: some View {
        SessionSettingsSheet(large: large, voiceOver: voiceOver)
            .environment(model)
            // The sheet follows the interface, which stays upright whatever Android does.
            .environment(\.androidTurn, .upright)
            .statusBarHidden(true)
            // On a turned inner display the sheet rises to the fold and
            // lets touches through to the guest above it.
            .foldSheet(model, reachesBehind: true, fullHeight: voiceOver)
            .onReceive(NotificationCenter.default.publisher(
                for: UIAccessibility.voiceOverStatusDidChangeNotification)) { _ in
                voiceOver = model.voiceOverRunning()
            }
            // A change between reading it in `init` and listening above is not heard.
            .onAppear { voiceOver = model.voiceOverRunning() }
    }
}
