// SPDX-License-Identifier: GPL-2.0-or-later

@preconcurrency import GameController
import GuestHostCore

/// iOS 27's setting for a controller's Home button, read and opened through
/// `GCControllerHomeButtonSettingsManager`, which answers only while a
/// controller is connected. The in-app action is the one that says whether a
/// press reaches the application in front.
#if compiler(>=6.4)
@available(iOS 27.0, *)
@MainActor
final class SystemGuideButtonSettings: GamepadGuideButtonSettings {
    var changed: (@MainActor () -> Void)?
    private let manager = GCControllerHomeButtonSettingsManager()
    private var watching: Task<Void, Never>?

    init() {
        let updates = manager.settingsUpdates
        watching = Task { [weak self] in
            for await _ in updates { self?.changed?() }
        }
    }

    deinit { watching?.cancel() }

    var owner: GamepadGuideButtonOwner {
        guard let setting = try? manager.controllerHomeButtonInAppAction else { return .unknown }
        return switch setting.action {
        case .systemDefault: .system
        case .defer: .application
        default: .unknown
        }
    }

    func openSettings() {
        do {
            try manager.openControllerHomeButtonSettings(for: .customizeInAppAction)
        } catch {
            // The notice is gone either way; the person can find the setting.
            print("game controller settings could not be opened: \(error)")
        }
    }
}

#endif

extension GamepadGuideButtonNotice {
    /// The notice over iOS's own setting; nil before iOS 27, which has none.
    static func system(scope: String? = nil, defaults: UserDefaults = .standard) -> GamepadGuideButtonNotice? {
        #if compiler(>=6.4)
        guard #available(iOS 27.0, *) else { return nil }
        return GamepadGuideButtonNotice(settings: SystemGuideButtonSettings(), defaults: defaults, scope: scope)
        #else
        return nil
        #endif
    }
}
