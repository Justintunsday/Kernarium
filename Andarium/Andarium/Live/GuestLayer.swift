// SPDX-License-Identifier: GPL-2.0-or-later

import AndariumCore
import SwiftUI

/// The guest's display, kept under the boot and the run so it is one view
/// from the first frame to the last. The runtime draws into it; the boot
/// screen covers it until the guest has something to show.
struct GuestLayer: View {
    @Environment(AppModel.self) private var model
    /// Whether the window scene fills the screen. Until the view is in a
    /// scene, it is taken to be a window, which is the system's own default.
    @State private var coversScreen = false

    var body: some View {
        let area = model.guestArea
        ZStack {
            // Home states the resolution the guest will get, which is this
            // display's size at the choice, so the display's size is read
            // whether or not the guest is shown.
            DisplayAreaProbe(cornerEdges: SceneCoverage.cornerOffsetEdges(coversScreen: coversScreen))
            if showsGuest {
                // On a display that folds the plan places the guest in window
                // coordinates: the whole safe area, or the upper half while the
                // device stands; on any other display the screen area's
                // rectangle does, once the rule gives the guest more than the
                // safe area (`AppModel.guestArea`). The view keeps its place in
                // the tree whatever the display, so a reading that arrives late
                // never replaces it; while neither places the guest the frame
                // and the offset are none.
                GeometryReader { geo in
                    let centre = CGPoint(x: geo.frame(in: .global).midX, y: geo.frame(in: .global).midY)
                    ZStack {
                        Color.black.ignoresSafeArea()
                        display
                            .frame(width: area?.width, height: area?.height)
                            #if !NO_BACKGROUND_MODES
                        .background { pictureInPictureAnchor }
                            #endif
                            .offset(x: area.map { $0.midX - centre.x } ?? 0, y: area.map { $0.midY - centre.y } ?? 0)
                            // In a window, iPadOS draws its window controls over the
                            // top-left corner of the content, which would cover the
                            // guest's status bar; the system knows where they are. A
                            // scene that covers the screen has none.
                            .containerCornerOffset(
                                SceneCoverage.cornerOffsetEdges(coversScreen: coversScreen), sizeToFit: true)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .ignoresSafeArea(area == nil ? [] : .all)
            }
        }
        .background {
            SceneCoverageReader { coversScreen = $0 }
        }
    }

    #if !NO_BACKGROUND_MODES
    /// Holds the layer of the Picture in Picture window in the view hierarchy,
    /// behind the guest's display: iOS starts the window on its own only for a
    /// layer that is on screen.
    @ViewBuilder
    private var pictureInPictureAnchor: some View {
        if let runtime = model.driver as? LiveRuntime {
            GuestPictureInPictureAnchor(window: runtime.background.window)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
    #endif

    private var display: GuestDisplayView {
        var display = GuestDisplayView(
            scale: model.resolution,
            accessibility: accessibility,
            // A touch beside the side keys reaches the guest, and
            // puts the keys away.
            touchDidBegin: {
                model.session.closeSideKeys()
                model.faceIDPersonActed()
            },
            // The hardware keyboard and mouse: the display takes the
            // keys and the system pointer, except while a sheet or an
            // alert needs them.
            hardwareInput: (model.driver as? LiveRuntime)?.keyboardMouse.input,
            hardwareFocus: model.guestHasKeys
        ) { view, geometry in
            (model.driver as? LiveRuntime)?.viewDidLayout(view, geometry)
        }
        // A UI test's launch sees which touches reach the guest's
        // touchscreen.
        if let probe = model.inputProbe {
            display.contactDidChange = { slot, pressed in
                probe.record("touch \(slot) \(pressed ? "down" : "up")")
            }
        }
        // An Apple Pencil is the guest's stylus where the guest has one.
        display.stylus = (model.driver as? LiveRuntime)?.stylus
        // The cards and keys over the display are asked where they are, and only when VoiceOver wants to know: the
        // display is not updated because one of them comes, moves or goes.
        display.accessibilityCovers = { [model] in model.touchCovers }
        // VoiceOver's action on the display is there only to turn the screen
        // reader on: once it is on, the display takes touches directly.
        display.accessibilityAction = { [model] in model.switchScreenReaderFromAction(true) }
        return display
    }

    /// Android's screen for VoiceOver while the session shows it; the boot
    /// screen covers it before. Touches go straight through while Android's
    /// screen reader is on, which then speaks instead of VoiceOver, or about to
    /// be.
    private var accessibility: GuestDisplayAccessibility? { Self.accessibility(of: model) }

    /// How the display reads for VoiceOver, from the model: the state of the
    /// screen reader as its value, a hint that says what touching does and
    /// how to come back, and direct touch while the screen reader is on, and
    /// while it is about to be turned on, when the display takes no touch for
    /// Android yet. Its label is all it has where VoiceOver has just spoken the
    /// rest.
    static func accessibility(of model: AppModel) -> GuestDisplayAccessibility? {
        guard case .running = model.phase else { return nil }
        let reader = model.session.reader
        let action = reader.isOn ? nil : model.screenReaderAction
        let speaks = model.offersScreenReader && !reader.displayQuiet
        return GuestDisplayAccessibility(
            label: ScreenReaderWords.displayLabel,
            value: speaks && !reader.displayWaitsForRead ? ScreenReaderWords.displayValue(reader) : nil,
            hint: speaks
                ? ScreenReaderWords.displayHint(reader, edge: model.session.keysEdge, offersAction: action != nil)
                : nil,
            directTouch: reader.displayIsTouchArea,
            takesFocus: reader.displayIsTouchArea && model.displayUncovered, focusKept: reader.focusKeptOnKeyBar,
            focusRequests: model.session.displayFocusRequests,
            actionName: action?.name, holdsTouches: reader.handingOver)
    }

    private var showsGuest: Bool { model.phase.showsGuestDisplay }
}
