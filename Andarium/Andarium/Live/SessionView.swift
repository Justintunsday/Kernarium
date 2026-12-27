// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// A run: Android's own display fills the screen, and Andarium keeps only
/// the side keys on its edge. The keys are Android's: Power and volume, Back
/// and Home, as the keyboard events a phone's hardware keys would raise.
struct SessionView: View {
    @Environment(AppModel.self) private var model
    let mode: StartMode
    private var runtime: LiveRuntime? { model.driver as? LiveRuntime }

    var body: some View {
        @Bindable var model = model
        content
            // Native iOS keyboard responder bridged to Android's IME.
            .background {
                if let runtime {
                    IosKeyboardOverlay(bridge: runtime.iosKeyboard)
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                }
            }
            // The text message bar, over Android and above the keyboard.
            .overlay(alignment: .bottom) { TextMessageBarOverlay() }
            // The cards, the keys and the bar over Android's picture take their own touches also while Android's
            // screen reader takes the picture's (`AppModel.touchCovers`).
            .collectsTouchCovers(in: model.touchCoverViews)
            .statusBarHidden(true)
            // The system honours the bottom edge's deferral only while the
            // home indicator is visible: with it hidden, one swipe goes Home.
            .persistentSystemOverlays(.visible)
            // The model knows Settings is open, because the guest gives the
            // sheet the keys meanwhile (`GuestLayer`).
            .sessionSettings(isPresented: $model.sessionSettingsOpen, large: false, model: model)
            .sheet(isPresented: $model.appPickerOpen) {
                AndroidAppPickerSheet(openDesktop: {
                    model.appPickerOpen = false
                    runtime?.press(.home)
                })
            }
            .onAppear {
                if mode == .normal, model.useAppPickerInsteadOfHome,
                   model.androidApps.open.pending == nil {
                    model.appPickerOpen = true
                }
            }
            // The screen over the session says why the guest is paused, and a
            // sheet would cover it.
            .onChange(of: model.spacePause != nil) { _, paused in
                if paused {
                    model.sessionSettingsOpen = false
                    model.appPickerOpen = false
                }
            }
            .overlay(alignment: .bottomLeading) {
                if let probe = model.inputProbe { InputProbeReadout(probe: probe) }
            }
    }

    /// Andarium's pieces over the guest: on a display that folds where the plan
    /// puts them (`AndariumCore/FoldLayout.swift`), elsewhere the keys on the
    /// guest's edge and the statistics hanging from its top.
    @ViewBuilder
    private var content: some View {
        @Bindable var model = model
        if let plan = model.sessionPlan {
            Color.clear
                .background { GameControllerEventInteraction().allowsHitTesting(false) }
                .overlay { FoldSessionOverlay(plan: plan, mode: mode, lit: true, actions: actions) }
        } else {
            Color.clear
                // Controller events go to the Game Controller framework only, so
                // iOS makes no focus or press event of them in these screens.
                .background { GameControllerEventInteraction().allowsHitTesting(false) }
                .overlay {
                    SessionHud {
                        StatsOverlay(
                            memoryMiB: model.guest?.memoryMiB ?? Limits.defaultMemoryRangeMiB.lowerBound,
                            recovery: mode == .recovery)
                    }
                }
                .overlay { UprightPasteCard() }
                .overlay {
                    if !model.keyBarShown {
                        SideKeysOverlay(
                            mode: mode, lit: true, open: $model.session.sideKeysOpen,
                            tip: SideKeysTip(offersInstall: model.capabilities.offersApkInstall(in: mode)),
                            actions: actions
                        )
                    }
                }
                .overlay {
                    // While VoiceOver runs, and for the rest of a run it has run in, the key bar
                    // replaces the side keys. VoiceOver's order is Android's screen, then the bar.
                    if model.keyBarShown {
                        SideKeysBar(
                            recovery: mode == .recovery, actions: actions,
                            volume: mode == .recovery ? nil : model.keyBarVolumeChannel())
                            .accessibilitySortPriority(0)
                    }
                }
        }
    }

    private var actions: SideKeyActions { Self.actions(of: model) }

    /// What the keys do in a run of `model`, on the runtime that drives it at the moment of each press.
    static func actions(of model: AppModel) -> SideKeyActions {
        var runtime: LiveRuntime? { model.driver as? LiveRuntime }
        return SideKeyActions(
            power: {
                model.faceIDPersonAsksAgain()
                runtime?.press(.power)
            },
            powerHold: { runtime?.hold(.power) },
            volumeUp: { runtime?.press(.volumeUp) },
            volumeDown: { runtime?.press(.volumeDown) },
            back: { runtime?.press(.back) },
            home: {
                if case .running(.normal) = model.phase, model.useAppPickerInsteadOfHome {
                    model.session.sideKeysOpen = false
                    model.appPickerOpen = true
                } else {
                    runtime?.press(.home)
                }
            },
            settings: { model.sessionSettingsOpen = true },
            overview: { runtime?.press(.overview) },
            androidPlays: { runtime?.androidPlays ?? false }
        )
    }
}

/// What the guest's keyboard and mouse received, for a UI test to read: one
/// accessibility element whose label is the log. It is small and takes no
/// touch.
private struct InputProbeReadout: View {
    let probe: InputProbe

    var body: some View {
        Text(probe.text)
            .font(.system(size: 6, design: .monospaced))
            .foregroundStyle(.white.opacity(0.6))
            .lineLimit(1)
            .frame(width: 60, height: 8, alignment: .leading)
            .clipped()
            .accessibilityElement()
            .accessibilityLabel(probe.text)
            .accessibilityIdentifier("inputProbeLog")
            .allowsHitTesting(false)
    }
}
