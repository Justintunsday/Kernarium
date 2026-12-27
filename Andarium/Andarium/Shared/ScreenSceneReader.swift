// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import UIKit

/// Reads what the system says of the scene's window for the whole-screen
/// layout (`ScreenReading`), from public APIs only: the safe area, the regions
/// the system reserves (iOS 27.1 and later), the corners' radii and whether the
/// scene covers its screen. The sensor housing has no public API and comes from
/// a table by model (`HousingTable`), which `GuestEdges` consults.
///
/// The corners are read from a probe view the size of the window, which
/// reports from its own layout: until it has laid out at the window's size the
/// reading does not agree with the window, and nothing is computed from it
/// (`ScreenReading.isSettled`). A fold or a turn changes the window first and
/// the probe after.
@MainActor
final class ScreenSceneReader {
    private let probe = CornerProbeView()
    /// Called when the probe has measured, which the root reads again for.
    var probeDidLayout: (() -> Void)?
    /// A reading a test supplies in place of the system's.
    var stub: (@MainActor () -> ScreenReading?)?

    func attach(to view: UIView) {
        guard probe.superview == nil else { return }
        probe.isUserInteractionEnabled = false
        probe.isAccessibilityElement = false
        probe.accessibilityElementsHidden = true
        probe.alpha = 0
        probe.cornerConfiguration = .corners(radius: .containerConcentric())
        probe.reported = { [weak self] in self?.probeDidLayout?() }
        view.insertSubview(probe, at: 0)
    }

    /// The scene root's view as the system reports it now; nil while the view
    /// is not in a scene. `fold` is what the fold reader made of the same view.
    func read(_ view: UIView, fold: FoldReading?) -> ScreenReading? {
        if let stub { return stub() }
        guard let scene = view.window?.windowScene else { return nil }
        let window = view.bounds
        if probe.frame != window {
            probe.frame = window
            probe.layoutIfNeeded()
        }
        let isPhone = UIDevice.current.userInterfaceIdiom == .phone
        var insets = view.safeAreaInsets
        // A phone with a home indicator has a sensor housing, whose inset
        // stays when the status bar hides; elsewhere the top inset is the bar's.
        if !(isPhone && insets.bottom > 0) { insets.top = 0 }
        let safe = fold?.sessionSafeArea ?? window.inset(by: insets)
        var occlusions = [CGRect]()
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            occlusions = view.reservedRegions(kind: .occlusion).map(\.frame)
        }
        #endif
        let screenBounds = scene.screen.bounds.size
        let sceneBounds = scene.effectiveGeometry.coordinateSpace.bounds.size
        let fills = abs(sceneBounds.width - screenBounds.width) < 0.5 && abs(sceneBounds.height - screenBounds.height) < 0.5
        return ScreenReading(
            device: Self.device(isPhone: isPhone), window: window, safeArea: safe, occlusions: occlusions,
            corners: probe.corners, cornersWindow: probe.measuredSize, model: HousingTable.model(),
            nativeScale: Double(scene.screen.nativeScale), fillsScreen: fills, fold: fold)
    }

    private static func device(isPhone: Bool) -> ScreenReading.Device {
        if ProcessInfo.processInfo.isiOSAppOnMac { return .mac }
        if #available(iOS 26.1, *), ProcessInfo.processInfo.isiOSAppOnVision { return .vision }
        return isPhone ? .phone : .pad
    }
}

/// A view as large as the window whose corners follow the display's: what it
/// reports of its own radii is the display's corner radii, whatever the window
/// does of them.
private final class CornerProbeView: UIView {
    var reported: (() -> Void)?
    private(set) var corners: ScreenReading.Corners?
    private(set) var measuredSize: CGSize?

    override func layoutSubviews() {
        super.layoutSubviews()
        let next = ScreenReading.Corners(
            topLeft: effectiveRadius(corner: .topLeft), topRight: effectiveRadius(corner: .topRight),
            bottomLeft: effectiveRadius(corner: .bottomLeft), bottomRight: effectiveRadius(corner: .bottomRight))
        guard next != corners || measuredSize != bounds.size else { return }
        corners = next
        measuredSize = bounds.size
        // The root reads again once this layout pass is over.
        DispatchQueue.main.async { [weak self] in self?.reported?() }
    }
}
