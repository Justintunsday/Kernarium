// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import Foundation
import Observation

/// Keeps what the person sets across launches: Home's "120 Hz" row,
/// the display options chosen on Home, Home's "Screen area", and Settings'
/// "Show on screen", "Use the pointer as touch", "Side keys opacity when
/// idle" and "When hot".
/// Each is written when it changes. A value the launch decided for its own run
/// is not written, so a harness launch never replaces what the person stored
/// (`AppModel.displayOptionsToKeep`, `showStatsToKeep`).
final class PreferenceKeeper {
    private weak var model: AppModel?
    private let defaults: UserDefaults
    /// The write an observed change has queued, which re-arms the observation
    /// when it ends; a test awaits it.
    private(set) var pending: Task<Void, Never>?

    init(model: AppModel, defaults: UserDefaults = .standard) {
        self.model = model
        self.defaults = defaults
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
        // Only a value that differs from what is read is written, so an install that never
        // chose keeps no value and follows the default (`ScreenAreaPreference.defaultArea`).
        let screenArea = ScreenAreaPreference(defaults: defaults)
        if let area = model.screenAreaToKeep, screenArea.area != area { screenArea.keep(area) }
    }

    private func observe() {
        guard let model else { return }
        withObservationTracking {
            _ = model.sideKeysIdleOpacityToKeep
            _ = (model.displayOptionsToKeep, model.showStatsToKeep, model.pointerAsTouchToKeep, model.heatLimitToKeep)
            _ = model.iosKeyboardToKeep
            _ = model.highRefreshToKeep
            _ = model.screenAreaToKeep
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
