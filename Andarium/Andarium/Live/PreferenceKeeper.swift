// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Observation

/// Keeps what the person sets across launches: the Display sheet's "120 Hz"
/// row, the display options chosen on Home, the screen area of its Display
/// sheet, Settings' "Show on screen", "Use the pointer as touch", "Side keys
/// opacity when idle" and "When hot", and what iOS showed of reading what other
/// apps copied.
/// Each is written when it changes. A value the launch decided for its own run
/// is not written, so a harness launch never replaces what the person stored
/// (`AppModel.displayOptionsToKeep`, `showStatsToKeep`).
final class PreferenceKeeper {
    private weak var model: AppModel?
    private let defaults: UserDefaults
    private let clipboardDirectory: URL?
    /// The write an observed change has queued, which re-arms the observation
    /// when it ends; a test awaits it.
    private(set) var pending: Task<Void, Never>?

    /// `clipboardDirectory` holds the file that says iOS has asked about a paste (`ClipboardAccessPreference`).
    init(model: AppModel, defaults: UserDefaults = .standard, clipboardDirectory: URL? = nil) {
        self.model = model
        self.defaults = defaults
        self.clipboardDirectory = clipboardDirectory
    }

    func start() {
        observe()
    }

    /// Writes what the model says is the person's.
    func keep() {
        guard let model else { return }
        if let options = model.displayOptionsToKeep { DisplayOptionsStore.save(options, to: defaults) }
        if let on = model.showStatsToKeep { StatsPreference(defaults: defaults).keep(on) }
        if let on = model.pointerAsTouchToKeep { PointerPreference(defaults: defaults).keep(on) }
        if let on = model.iosKeyboardToKeep { IosKeyboardPreference(defaults: defaults).keep(on) }
        // Only a choice is written: what nobody chose stays unstored, so that the
        // default reaches it.
        let keys = SideKeysPreference(defaults: defaults)
        if let opacity = model.sideKeysIdleOpacityToKeep, keys.idleOpacity != opacity { keys.keep(opacity) }
        if let on = model.heatLimitToKeep { HeatLimitPreference(defaults: defaults).keep(on) }
        if let on = model.highRefreshToKeep { HighRefreshPreference(defaults: defaults).keep(on) }
        // Wide colour is on until chosen otherwise: only a value that differs from what is read is written,
        // so an install that never chose keeps no value and follows the default.
        let wideColour = WideColourPreference(defaults: defaults)
        if let on = model.wideColourToKeep, wideColour.isOn != on { wideColour.keep(on) }
        // Only a value that differs from what is read is written, so an install that never
        // chose keeps no value and follows the default (`ScreenAreaPreference.defaultArea`).
        let screenArea = ScreenAreaPreference(defaults: defaults)
        if let area = model.screenAreaToKeep, screenArea.area != area { screenArea.keep(area) }
        let clipboard = ClipboardAccessPreference(defaults: defaults, directory: clipboardDirectory)
        if model.clipboardIOSHasAsked { clipboard.keepIOSHasAsked() }
        if clipboard.state != model.clipboardAccess { clipboard.keep(model.clipboardAccess) }
        if clipboard.stopped != model.clipboardStopped { clipboard.keepStopped(model.clipboardStopped) }
        if clipboard.guideOver != model.clipboardGuideOver { clipboard.keepGuideOver(model.clipboardGuideOver) }
        if let count = model.clipboardOwnWrite, clipboard.ownWrite != count { clipboard.keepOwnWrite(count) }
    }

    private func observe() {
        guard let model else { return }
        withObservationTracking {
            _ = model.sideKeysIdleOpacityToKeep
            _ = (model.displayOptionsToKeep, model.showStatsToKeep, model.pointerAsTouchToKeep, model.heatLimitToKeep)
            _ = model.iosKeyboardToKeep
            _ = model.highRefreshToKeep
            _ = model.wideColourToKeep
            _ = model.screenAreaToKeep
            _ = (model.clipboardAccess, model.clipboardStopped, model.clipboardGuideOver, model.clipboardOwnWrite)
            _ = model.clipboardIOSHasAsked
        } onChange: { [weak self] in
            // The model belongs to the main actor, so the change begins there;
            // the write waits until it has been made.
            MainActor.assumeIsolated {
                self?.pending = Task { @MainActor [weak self] in
                    self?.keep()
                    self?.observe()
                }
            }
        }
    }
}
