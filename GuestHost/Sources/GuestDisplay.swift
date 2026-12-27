// SPDX-License-Identifier: GPL-2.0-or-later

import Combine
import Foundation
import GuestHostCore
import MetalKit
import SwiftUI
import UIKit

struct GuestDisplayGeometry {
    let pixelSize: CGSize
    let dotsPerInch: UInt32
}

/// What VoiceOver makes of the guest's display, in the application's words.
/// The display is a container of one element that covers it. Without
/// `directTouch` VoiceOver's own gestures work over it. With `directTouch` it
/// is a direct-touch area: its touches reach the guest, so a screen reader in
/// the guest takes them, and VoiceOver says nothing of them. The element is a
/// child of the display, not the display itself, because VoiceOver passes
/// touches on only to a child element, and asks only a container what is under
/// a finger (`GuestMetalView.accessibilityHitTest`). Activating the element, a
/// VoiceOver double-tap, sends the guest no touch.
struct GuestDisplayAccessibility: Equatable {
    var label: String
    /// What the display says of the guest, as its value.
    var value: String?
    var hint: String?
    var directTouch = false
    /// Whether VoiceOver's focus may go to the direct-touch element as it
    /// appears: false while another screen covers the display or an
    /// announcement is still being spoken.
    var takesFocus = false
    /// VoiceOver's focus is being taken elsewhere on purpose, to an element
    /// of the application that the display shares the screen with: the
    /// element does not take it as it appears or as the cover goes, and the
    /// end of this is not such a moment.
    var focusKept = false
    /// Each rise of this number moves VoiceOver to the direct-touch element, once, where it may take
    /// focus and no key bar keeps it.
    var focusRequests = 0
    /// The name of an action VoiceOver offers on the element, beside its own
    /// gestures; nil for none. `GuestDisplayView.accessibilityAction` runs it.
    var actionName: String?
    /// Whether the touches that begin on the display are kept from the guest,
    /// each to its end: the display is the direct-touch area already and the
    /// screen reader that is to take its touches is not on yet. A touch that
    /// began before is the guest's still.
    var holdsTouches = false
}

struct GuestDisplayView: UIViewControllerRepresentable {
    /// Opts the display into on-screen text input when it is created. Keep
    /// the binding in place and change its value to show or hide the system
    /// keyboard independently of hardware focus. Set it to false while a
    /// sheet or alert has the keys. A system dismissal writes false back.
    var keyboardVisible: Binding<Bool>?
    /// How many guest pixels the display draws to a point of the view, or the
    /// screen's own pixels (`GuestDisplayScale`). The density the guest is told
    /// follows it, so the guest's interface keeps its size.
    let scale: GuestDisplayScale
    /// What VoiceOver makes of the display; nil leaves it out of VoiceOver,
    /// as while another screen covers it.
    var accessibility: GuestDisplayAccessibility?
    /// What of the window over the display takes its touches itself, in the
    /// window's coordinates: a finger there finds no display
    /// (`GuestMetalView.accessibilityHitTest`). VoiceOver takes a touch
    /// anywhere in a direct-touch element's frame without asking what is over
    /// it, so that element also keeps to a part of the display that none of
    /// these reach. Asked each time VoiceOver wants to know, so what moves over
    /// the display needs no update of it.
    var accessibilityCovers: (@MainActor () -> [CGRect])?
    /// What VoiceOver's action on the display does
    /// (`GuestDisplayAccessibility.actionName`).
    var accessibilityAction: (@MainActor () -> Void)?
    /// Told each time touches begin on the display, after their contacts have
    /// gone to the guest. An application that draws controls over the display
    /// uses it to put them away when a touch lands on the guest instead.
    var touchDidBegin: (@MainActor () -> Void)?
    /// The hardware keyboard and mouse. A display with one takes the keys the
    /// system delivers to it and the system pointer's hover, buttons and
    /// scroll; a display without leaves them to the system. Kernarium's
    /// display, which has the on-screen keyboard's text input, then takes the
    /// characters of a hardware keyboard through it.
    var hardwareInput: GuestHardwareInput?
    /// Whether the display holds the keyboard focus the hardware keys need:
    /// the application says no while a sheet or an alert has the keys. A
    /// display with the on-screen keyboard's text input and no hardware input
    /// takes the characters of the keys with this focus alone, and shows no
    /// keyboard for it.
    var hardwareFocus = false
    /// The guest's stylus, when it has one: a display with it sends an Apple
    /// Pencil's touches, hover, double tap and squeeze to it, and every other
    /// touch to the touchscreen as before. A display without one takes the
    /// Pencil for a finger.
    var stylus: GuestStylusState?
    /// Told of each contact sent to the guest's touchscreen: its slot, and
    /// whether it is down. A test uses it to see which touches the guest got.
    var contactDidChange: (@MainActor (_ slot: Int, _ pressed: Bool) -> Void)?
    /// The guest's display size in pixels where it is fixed for the run: an
    /// application whose guest picks its resolution once, when it starts, and
    /// keeps it through a turn of the screen, a Split View or a window resize.
    /// Such a display draws into a drawable of exactly this size, reports its
    /// first layout once and nothing after it (no geometry, no hold on the
    /// guest's mode), and leaves the compositor to scale the frames it has
    /// presented into the view's new bounds. The view should have the shape of
    /// the display, as the pointer's mapping assumes. Nil, the default, is a
    /// display that follows the view: Andarium's, and Kernarium's with its
    /// resize setting.
    var fixedDisplaySize: CGSize?
    let viewDidLayout: @MainActor (
        GuestMetalView,
        GuestDisplayGeometry
    ) -> Void

    @MainActor
    final class Coordinator {
        var keyboardVisible: Binding<Bool>?
        private var dismissalPending = false

        var softwareKeyboardWanted: Bool {
            !dismissalPending && keyboardVisible?.wrappedValue == true
        }

        func softwareKeyboardDidResign(_ view: GuestMetalView) {
            dismissalPending = true
            // Let UIKit finish changing responders before asking for focus
            // again, and don't write SwiftUI state from a responder callback.
            Task { @MainActor [weak self, weak view] in
                guard let self, let view, dismissalPending else { return }
                keyboardVisible?.wrappedValue = false
                dismissalPending = false
                view.finishSoftwareKeyboardDismissal()
            }
        }

        func dismantle() {
            keyboardVisible = nil
            dismissalPending = false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> GuestDisplayViewController {
        let device = MTLCreateSystemDefaultDevice()
        let view: GuestMetalView = keyboardVisible == nil
            ? GuestMetalView(frame: .zero, device: device)
            : TextGuestMetalView(frame: .zero, device: device)
        view.viewDidLayout = viewDidLayout
        view.touchDidBegin = touchDidBegin
        view.contactDidChange = contactDidChange
        view.fixedDisplaySize = fixedDisplaySize
        view.scale = scale
        view.isPaused = true
        view.enableSetNeedsDisplay = true
        view.autoResizeDrawable = false
        view.isMultipleTouchEnabled = true
        view.hardwareInput = hardwareInput
        view.stylus = stylus
        view.accessibilityActionHandler = accessibilityAction
        view.accessibilityCovers = accessibilityCovers
        view.applyAccessibility(accessibility)
        let coordinator = context.coordinator
        coordinator.keyboardVisible = keyboardVisible
        view.softwareKeyboardDidResign = { [weak coordinator] in coordinator?.softwareKeyboardDidResign($0) }
        return GuestDisplayViewController(metalView: view)
    }

    func updateUIViewController(
        _ controller: GuestDisplayViewController,
        context: Context
    ) {
        let view = controller.metalView
        view.touchDidBegin = touchDidBegin
        view.contactDidChange = contactDidChange
        view.fixedDisplaySize = fixedDisplaySize
        view.scale = scale
        view.hardwareInput = hardwareInput
        view.stylus = stylus
        view.accessibilityActionHandler = accessibilityAction
        view.accessibilityCovers = accessibilityCovers
        view.applyAccessibility(accessibility)
        context.coordinator.keyboardVisible = keyboardVisible
        view.setKeyboardFocus(softwareVisible: context.coordinator.softwareKeyboardWanted, hardwareFocus: hardwareFocus)
        // While the display is described to VoiceOver the guest's screen is up, and an update that leaves the size, the
        // scale and the screen as they are, as one of the description alone does, is no new layout: Andarium ends a
        // request for Face ID whose place may have changed. Without a description every update is reported: a start
        // that was refused or has to wait is asked for again with the next layout (Kernarium's `EmulatorLauncher`).
        if accessibility == nil || view.layoutChanged { view.reportLayout() }
    }

    static func dismantleUIViewController(
        _ controller: GuestDisplayViewController,
        coordinator: Coordinator
    ) {
        coordinator.dismantle()
        controller.metalView.softwareKeyboardDidResign = nil
        controller.metalView.cancelTrackedTouches()
        controller.stopObservingSceneGeometry()
        controller.metalView.finishHostResize()
        controller.metalView.hardwareInput = nil
        // The stylus is let go of last: a view that is replaced attached its
        // replacement first, so this reaches a state that is no longer its own.
        controller.metalView.stylus = nil
        controller.metalView.setKeyboardFocus(softwareVisible: false, hardwareFocus: false)
    }
}



/// A window scene supplies the resize-gesture state independently of the
/// view controller's size transitions.
protocol GuestDisplaySceneGeometry: AnyObject {
    func observeInteractiveResize(_ changed: @escaping @MainActor (Bool) -> Void) -> NSKeyValueObservation
}

extension UIWindowScene: GuestDisplaySceneGeometry {
    func observeInteractiveResize(_ changed: @escaping @MainActor (Bool) -> Void) -> NSKeyValueObservation {
        observe(\.effectiveGeometry, options: [.initial, .new]) { scene, _ in
            MainActor.assumeIsolated { changed(scene.effectiveGeometry.isInteractivelyResizing) }
        }
    }
}

final class GuestDisplayViewController: UIViewController {
    let metalView: GuestMetalView
    private var resizeHold = GuestResizeHold()
    private(set) weak var observedScene: (any GuestDisplaySceneGeometry)?
    private weak var disconnectedScene: UIWindowScene?
    private var sceneGeometryObservation: NSKeyValueObservation?
    private var followsScene = true

    init(metalView: GuestMetalView) {
        self.metalView = metalView
        super.init(nibName: nil, bundle: nil)
        metalView.windowDidChange = { [weak self] in self?.updateSceneGeometryObservation() }
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(sceneDidDisconnect(_:)), name: UIScene.didDisconnectNotification, object: nil)
        center.addObserver(self, selector: #selector(sceneDidActivate(_:)), name: UIScene.didActivateNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func loadView() {
        view = metalView
    }

    override func viewWillTransition(
        to size: CGSize,
        with coordinator: UIViewControllerTransitionCoordinator
    ) {
        metalView.endStylusHover()
        // A display of a fixed size has no mode to hold: the turn is the
        // compositor's alone.
        guard metalView.followsHostSize else {
            super.viewWillTransition(to: size, with: coordinator)
            return
        }
        let (token, action) = resizeHold.transitionWillBegin()
        perform(action)
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.perform(self.resizeHold.transitionDidComplete(token: token))
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateSceneGeometryObservation()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        // A retained window can change scenes without the view changing windows.
        updateSceneGeometryObservation()
    }

    private func updateSceneGeometryObservation() {
        guard followsScene, metalView.followsHostSize else { return }
        let scene = metalView.window?.windowScene
        bindSceneGeometry(scene === disconnectedScene ? nil : scene)
    }

    @objc private func sceneDidDisconnect(_ notification: Notification) {
        guard followsScene, let scene = notification.object as? UIWindowScene, observedScene === scene else { return }
        // A hidden retained window may have no layout or window movement.
        // Do not follow the disconnected scene even if UIKit still reports it.
        disconnectedScene = scene
        bindSceneGeometry(nil)
    }

    @objc private func sceneDidActivate(_ notification: Notification) {
        if let scene = notification.object as? UIWindowScene, disconnectedScene === scene { disconnectedScene = nil }
        updateSceneGeometryObservation()
    }

    fileprivate func stopObservingSceneGeometry() {
        followsScene = false
        bindSceneGeometry(nil)
    }

    func bindSceneGeometry(_ scene: (any GuestDisplaySceneGeometry)?) {
        if let scene, observedScene === scene { return }
        guard scene != nil || sceneGeometryObservation != nil else { return }
        sceneGeometryObservation?.invalidate()
        sceneGeometryObservation = nil
        observedScene = scene
        // Let go of the old scene's gesture, not an ongoing view transition.
        sceneInteractiveResizeChanged(false)
        sceneGeometryObservation = scene?.observeInteractiveResize { [weak self, weak scene] resizing in
            guard let self, let scene, self.observedScene === scene else { return }
            self.sceneInteractiveResizeChanged(resizing)
        }
    }

    func sceneInteractiveResizeChanged(_ resizing: Bool) {
        guard metalView.followsHostSize else { return }
        perform(resizeHold.interactiveResizeChanged(resizing))
    }

    private func perform(_ action: GuestResizeHold.Action) {
        switch action {
        case .none: break
        case .begin: metalView.beginHostResize()
        case .finish: metalView.finishHostResize()
        }
    }
}



/// The display's accessibility element: it covers the display and takes no
/// activation. Its frame is the display's to say each time it is read.
final class GuestDisplayElement: UIAccessibilityElement {
    override func accessibilityActivate() -> Bool { true }

    override var accessibilityFrameInContainerSpace: CGRect {
        get {
            (accessibilityContainer as? GuestMetalView)?.displayElementFrame
                ?? super.accessibilityFrameInContainerSpace
        }
        set { super.accessibilityFrameInContainerSpace = newValue }
    }
}

private extension Notification.Name {
    static let guestDisplayResizeWillBegin = Notification.Name(
        "org.linux-um-darwin.guest-display-resize-will-begin"
    )
    static let guestDisplayResizeDidEnd = Notification.Name(
        "org.linux-um-darwin.guest-display-resize-did-end"
    )
}

class GuestMetalView: MTKView, UIGestureRecognizerDelegate, UIPointerInteractionDelegate, UIPencilInteractionDelegate {
    var viewDidLayout: (@MainActor (
        GuestMetalView,
        GuestDisplayGeometry
    ) -> Void)?
    /// What VoiceOver's action on the display's element does.
    var accessibilityActionHandler: (@MainActor () -> Void)?
    /// What takes its own touches over the display (`GuestDisplayView.accessibilityCovers`).
    var accessibilityCovers: (@MainActor () -> [CGRect])?
    var touchDidBegin: (@MainActor () -> Void)?
    var contactDidChange: (@MainActor (_ slot: Int, _ pressed: Bool) -> Void)?
    var scale = GuestDisplayScale.points
    @objc private(set) var umlGuestResizeInProgress = false
    /// A host resize has ended: the final layout was reported while it ran, and the flag is clear.
    var resizeDidEnd: (@MainActor () -> Void)?
    fileprivate var windowDidChange: (@MainActor () -> Void)?
    fileprivate var softwareKeyboardDidResign: (@MainActor (GuestMetalView) -> Void)?
    private var touchContacts = GuestTouchContacts<ObjectIdentifier>()
    private var guestContentSize: CGSize?
    /// The usable `fixedDisplaySize`: a display of that size, laid out and
    /// reported once.
    var fixedDisplaySize: CGSize? {
        didSet {
            guard fixedDisplay != oldValue.flatMap(Self.usable) else { return }
            fixedLayoutReported = false
            if let fixed = fixedDisplay { drawableSize = fixed }
            setNeedsLayout()
        }
    }
    private var fixedLayoutReported = false
    fileprivate private(set) var hardwareFocusWanted = false
    fileprivate private(set) var softwareKeyboardWanted = false
    private var hoverRecognizer: UIHoverGestureRecognizer?
    private var scrollRecognizers: [UIPanGestureRecognizer] = []
    private var pointerInteraction: UIPointerInteraction?
    /// The touches of the system pointer's buttons that began as the guest's
    /// mouse: the rest of such a touch is the mouse's whatever the routing
    /// became meanwhile, and a touch that began as a finger stays one.
    private var pointerTouchIDs = Set<ObjectIdentifier>()
    /// The touches that began while the display held them back
    /// (`GuestDisplayAccessibility.holdsTouches`).
    private var heldTouchIDs = Set<ObjectIdentifier>()
    private var windowObserver: NSObjectProtocol?
    /// Which touches are the stylus's; see `stylus`.
    private var stylusRouting = GuestStylusRouting<ObjectIdentifier>()
    private var stylusOwner: GuestStylusState.Owner?
    /// The mapping the Pencil's samples were last read through (`checkStylusMapping`).
    private var stylusMapping: GuestPointerMapping?
    private var stylusHoverRecognizer: UIHoverGestureRecognizer?
    private var pencilInteraction: UIPencilInteraction?
    private var stylusObservers: [NSObjectProtocol] = []
    /// What the mouse's hover recogniser takes while the guest has no stylus.
    private var mouseHoverTouchTypes: [NSNumber]?
    /// The display's element while the display describes itself, and whether
    /// the focus was last allowed to go to it as a direct-touch element.
    private var displayElement: GuestDisplayElement?
    private var focusWasAllowed = false
    /// How VoiceOver's focus is taken to the direct-touch element, and whether VoiceOver runs; a test answers
    /// for both.
    var postsScreenChange: (Any) -> Void = { UIAccessibility.post(notification: .screenChanged, argument: $0) }
    var voiceOverRunning: () -> Bool = { UIAccessibility.isVoiceOverRunning }
    /// What the display last described itself as, for `didMoveToWindow`.
    private var appliedAccessibility: GuestDisplayAccessibility?

    /// The hardware keyboard and mouse this view hands the system's events
    /// to. Without one the view leaves presses, hover and scroll to UIKit, and
    /// every touch is the touchscreen's. Setting another, or none, lifts
    /// whatever the old one holds down.
    var hardwareInput: GuestHardwareInput? {
        didSet {
            guard hardwareInput !== oldValue else { return }
            // A view that has handed the input to another (SwiftUI makes the
            // new view before it lets go of the old) leaves it as it is.
            if let oldValue, oldValue.pointerStyleOwner == nil || oldValue.pointerStyleOwner === self {
                oldValue.releaseAll()
                oldValue.hidesSystemPointerDidChange = nil
                oldValue.pointerStyleOwner = nil
            }
            pointerTouchIDs.removeAll()
            releaseStylus()
            if let hardwareInput {
                hardwareInput.pointerStyleOwner = self
                hardwareInput.hidesSystemPointerDidChange = { [weak self] in self?.pointerStyleDidChange() }
                installPointerRecognizers()
            } else {
                removePointerRecognizers()
            }
        }
    }

    /// The guest's stylus, when it has one. A view becomes the stylus's owner
    /// when it takes it and stops being it when it lets it go; the state sends
    /// nothing a view that is no longer its owner does, so a replaced view
    /// cannot end its replacement's stroke. With a stylus the view takes the
    /// Pencil's touches at their beginning (before anything decides whether the
    /// touch is a finger's or the mouse's), its hover, double tap and squeeze.
    var stylus: GuestStylusState? {
        didSet {
            guard stylus !== oldValue else { return }
            if let oldValue, let stylusOwner { oldValue.retire(stylusOwner) }
            stylusOwner = stylus?.attach()
            if stylus != nil {
                installStylusRecognizers()
            } else {
                removeStylusRecognizers()
            }
            restrictMouseHover()
            #if DEBUG
            GuestStylusScriptSource.shared.view(self, hasStylus: stylus != nil)
            #endif
        }
    }

    override init(frame frameRect: CGRect, device: MTLDevice?) {
        super.init(frame: frameRect, device: device)
        keepAspectWhileResizing()
    }

    required init(coder: NSCoder) {
        super.init(coder: coder)
        keepAspectWhileResizing()
    }

    /// The layer shows the last presented frame until the guest draws again,
    /// and its default `.resize` stretches that frame to whatever bounds the
    /// layer has meanwhile, which a rotation or a window resize makes another
    /// shape for a moment. Aspect-fit keeps the frame's proportions, and the
    /// bars it leaves beside the frame are black, as the guest's own bars are,
    /// whatever lies behind the view. Where the frame and the view have the
    /// same shape (the drawable is cleared to opaque black) nothing shows of
    /// either, bar the sliver that rounding the drawable down can leave.
    private func keepAspectWhileResizing() {
        layer.contentsGravity = .resizeAspect
        layer.backgroundColor = UIColor.black.cgColor
    }

    override var canBecomeFirstResponder: Bool { true }
    // While the guest has the keyboard focus, three fingers are the guest's
    // touches, not UIKit's undo, redo, copy and paste gestures.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override func layoutSubviews() {
        super.layoutSubviews()
        reportLayout()
        checkStylusMapping()
        pointerStyleDidChange()
    }

    private static func usable(_ size: CGSize) -> CGSize? {
        size.width.isFinite && size.height.isFinite && size.width >= 1 && size.height >= 1 ? size : nil
    }

    private var fixedDisplay: CGSize? { fixedDisplaySize.flatMap(Self.usable) }

    /// Whether the guest's display follows the size of this view (the default),
    /// or has a size of its own (`fixedDisplaySize`).
    var followsHostSize: Bool { fixedDisplay == nil }

    /// What the last layout reported was made from.
    private struct ReportedLayout: Equatable {
        let size: CGSize
        let scale: GuestDisplayScale
        let screen: ObjectIdentifier
    }

    private var reportedLayout: ReportedLayout?

    private var currentLayout: ReportedLayout? {
        window.map { ReportedLayout(size: bounds.size, scale: scale, screen: ObjectIdentifier($0.screen)) }
    }

    /// Whether the size, the scale or the screen is another than when a layout was last reported.
    fileprivate var layoutChanged: Bool { currentLayout != reportedLayout }

    func reportLayout() {
        reportedLayout = currentLayout
        guard let screen = window?.screen,
              // SwiftUI supplies safe-area-excluded point bounds, which the
              // scale turns into guest pixels, fractional native scales
              // included.
              let layout = GuestDisplayLayout(
                  scale: scale, points: bounds.size, nativeScale: Double(screen.nativeScale)
              ) else { return }
        if let fixed = fixedDisplay {
            // The drawable is the display's own from the first layout on and
            // the geometry is told once: what the view's size does after that
            // is the compositor's to show, and neither the renderer nor the
            // guest hears of it.
            guard !fixedLayoutReported else { return }
            fixedLayoutReported = true
            if drawableSize != fixed { drawableSize = fixed }
            viewDidLayout?(
                self,
                GuestDisplayGeometry(pixelSize: fixed, dotsPerInch: UInt32(layout.dotsPerInch)))
            return
        }
        if drawableSize != layout.pixelSize { drawableSize = layout.pixelSize }
        viewDidLayout?(
            self,
            GuestDisplayGeometry(
                pixelSize: layout.pixelSize,
                dotsPerInch: UInt32(layout.dotsPerInch)
            )
        )
    }

    func beginHostResize() {
        guard !umlGuestResizeInProgress else { return }
        umlGuestResizeInProgress = true
        NotificationCenter.default.post(
            name: .guestDisplayResizeWillBegin,
            object: self
        )
    }

    func finishHostResize() {
        guard umlGuestResizeInProgress else { return }
        reportLayout()
        umlGuestResizeInProgress = false
        NotificationCenter.default.post(
            name: .guestDisplayResizeDidEnd,
            object: self
        )
        resizeDidEnd?()
    }

    @objc(umlSetGuestDisplayWidth:height:)
    func setGuestDisplay(width: UInt32, height: UInt32) {
        cancelTrackedTouches()
        releaseStylus()
        defer { pointerStyleDidChange() }
        guard width > 0, height > 0 else {
            guestContentSize = nil
            return
        }
        guestContentSize = CGSize(
            width: CGFloat(width),
            height: CGFloat(height)
        )
        // The release above is the change's: the new mapping is the baseline.
        stylusMapping = pointerMapping()
    }

    func applyAccessibility(_ accessibility: GuestDisplayAccessibility?) {
        if accessibility == appliedAccessibility {
            guard let accessibility else { return }
            let mayPost = accessibility.directTouch && accessibility.takesFocus && window != nil
            if displayElement != nil, !accessibility.directTouch || mayPost == focusWasAllowed {
                return
            }
        }
        let requested = appliedAccessibility.map { (accessibility?.focusRequests ?? 0) > $0.focusRequests } ?? false
        appliedAccessibility = accessibility
        guard let accessibility else {
            displayElement = nil
            focusWasAllowed = false
            accessibilityElements = nil
            return
        }
        // Another element as direct touch begins and as it ends, not the old
        // one with another trait.
        let traits: UIAccessibilityTraits = accessibility.directTouch ? .allowsDirectInteraction : .none
        let kept = displayElement.flatMap { $0.accessibilityTraits == traits ? $0 : nil }
        let element = kept ?? GuestDisplayElement(accessibilityContainer: self)
        element.accessibilityLabel = accessibility.label
        element.accessibilityValue = accessibility.value
        element.accessibilityHint = accessibility.hint
        // The trait first: the options apply to a direct-touch element.
        element.accessibilityTraits = traits
        if accessibility.directTouch { element.accessibilityDirectTouchOptions = .silentOnTouch }
        // Set only as the name changes: VoiceOver keeps the action it is on.
        if element.accessibilityCustomActions?.first?.name != accessibility.actionName {
            element.accessibilityCustomActions = accessibility.actionName.map { name in
                [UIAccessibilityCustomAction(name: name) { [weak self] _ in
                    guard let handler = self?.accessibilityActionHandler else { return false }
                    handler()
                    return true
                }]
            }
        }
        displayElement = element
        accessibilityElements = [element]
        guard accessibility.directTouch else {
            focusWasAllowed = false
            return
        }
        // VoiceOver's focus is on the element before the first touch, as the
        // element appears or as nothing covers it any more, so that touch is
        // not spent moving the focus there. A post before the view is in a
        // window is lost: it waits for `didMoveToWindow`.
        let mayPost = accessibility.takesFocus && window != nil
        if mayPost, !accessibility.focusKept, kept == nil || !focusWasAllowed || requested, voiceOverRunning() {
            postsScreenChange(element)
        }
        focusWasAllowed = mayPost
    }

    /// The element covers the display, but for what takes its own touches
    /// while it is a direct-touch element (`GuestDisplayView.accessibilityCovers`).
    fileprivate var displayElementFrame: CGRect {
        guard appliedAccessibility?.directTouch == true, let accessibilityCovers else { return bounds }
        return Self.largestPart(of: bounds, beside: accessibilityCovers().map { convert($0, from: nil) })
    }

    /// The largest rectangle of `area` that nothing in `covered` is over. The covers count together: below the
    /// message bar there can be more of the display than above it, and the keyboard is over all of that.
    static func largestPart(of area: CGRect, beside covered: [CGRect]) -> CGRect {
        let covered = covered.map { area.intersection($0) }.filter { !$0.isEmpty }
        guard !covered.isEmpty else { return area }
        // Each side of a largest rectangle is on a side of the area or of a cover.
        let xs = ([area.minX, area.maxX] + covered.flatMap { [$0.minX, $0.maxX] }).sorted()
        let ys = ([area.minY, area.maxY] + covered.flatMap { [$0.minY, $0.maxY] }).sorted()
        var largest = CGRect(origin: area.origin, size: .zero)
        for (first, left) in xs.enumerated() {
            for right in xs[first...] {
                for (second, top) in ys.enumerated() {
                    for bottom in ys[second...] {
                        let part = CGRect(x: left, y: top, width: right - left, height: bottom - top)
                        // The sides are compared as they are: the part's own far sides are sums, a bit off.
                        let isOver = { (cover: CGRect) in
                            cover.minX < right && cover.maxX > left && cover.minY < bottom && cover.maxY > top
                        }
                        if part.width * part.height > largest.width * largest.height, !covered.contains(where: isOver) {
                            largest = part
                        }
                    }
                }
            }
        }
        return largest
    }

    /// VoiceOver reads the display only where a finger would touch it. Asked
    /// for what is under a finger, UIKit answers with the first element in
    /// reading order that is there, and the display is read before the
    /// application's own views over it. The window's hit test alone does not
    /// say so on iOS 26: there it answers with the display under SwiftUI's
    /// views too, though their touches are theirs.
    override func accessibilityHitTest(_ point: CGPoint, event: UIEvent?) -> Any? {
        guard let window, let displayElement else { return super.accessibilityHitTest(point, event: event) }
        let place = convert(point, to: nil)
        if accessibilityCovers?().contains(where: { $0.contains(place) }) == true { return nil }
        let touched = window.hitTest(place, with: nil)
        return touched?.isDescendant(of: self) == true ? displayElement : nil
    }

    // MARK: Touches

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        reclaimHardwareFocus()
        // A Pencil's touch is the stylus's before it can be a finger's or the
        // mouse's, whatever the application gives the display.
        let (stylusTouches, others) = splitStylus(guestTouches(touches, beginning: true), beginning: true)
        for touch in stylusTouches { stylusTouchBegan(touch) }
        let (pointerTouches, fingers) = split(others, beginning: true)
        for touch in fingers where touch.type == .indirectPointer {
            hardwareInput?.pointerTouchBeganUnrouted()
        }
        if !fingers.isEmpty {
            let geometry = touchGeometry()
            for touch in fingers {
                sendTouchEvents(touchContacts.begin(
                    ObjectIdentifier(touch),
                    at: touch.location(in: self),
                    geometry: geometry
                ))
            }
        }
        forward(pointerTouches, .began, event)
        touchDidBegin?()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        let (stylusTouches, others) = splitStylus(guestTouches(touches, beginning: false), beginning: false)
        for touch in stylusTouches { stylusTouchMoved(touch, event) }
        let (pointerTouches, fingers) = split(others, beginning: false)
        if !fingers.isEmpty {
            let geometry = touchGeometry()
            // Send one finger sample per UIKit callback rather than bursting
            // sub-frame coalesced touches: virtio-input carries no timestamp,
            // so back-to-back samples multiply guest IRQ/InputReader work and
            // distort Android's velocity estimation.
            for touch in fingers {
                sendTouchEvents(touchContacts.move(
                    ObjectIdentifier(touch),
                    through: [touch.location(in: self)],
                    geometry: geometry
                ))
            }
        }
        forward(pointerTouches, .moved, event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        let (stylusTouches, others) = splitStylus(guestTouches(touches, beginning: false), beginning: false)
        for touch in stylusTouches {
            stylusTouchEnded(touch)
            stylusRouting.finish(ObjectIdentifier(touch))
        }
        let (pointerTouches, fingers) = split(others, beginning: false)
        if !fingers.isEmpty {
            let geometry = touchGeometry()
            for touch in fingers {
                sendTouchEvents(touchContacts.end(
                    ObjectIdentifier(touch),
                    at: touch.location(in: self),
                    geometry: geometry
                ))
            }
        }
        forward(pointerTouches, .ended, event)
        for touch in touches {
            pointerTouchIDs.remove(ObjectIdentifier(touch))
            heldTouchIDs.remove(ObjectIdentifier(touch))
        }
    }

    override func touchesCancelled(
        _ touches: Set<UITouch>,
        with event: UIEvent?
    ) {
        super.touchesCancelled(touches, with: event)
        let (stylusTouches, others) = splitStylus(guestTouches(touches, beginning: false), beginning: false)
        for touch in stylusTouches {
            stylusTouchCancelled(touch)
            stylusRouting.finish(ObjectIdentifier(touch))
        }
        let (pointerTouches, fingers) = split(others, beginning: false)
        for touch in fingers {
            sendTouchEvents(touchContacts.cancel(ObjectIdentifier(touch)))
        }
        forward(pointerTouches, .cancelled, event)
        for touch in touches {
            pointerTouchIDs.remove(ObjectIdentifier(touch))
            heldTouchIDs.remove(ObjectIdentifier(touch))
        }
    }

    /// The touches of `touches` that are the guest's: none of one that began
    /// while the display held touches back.
    private func guestTouches(_ touches: Set<UITouch>, beginning: Bool) -> Set<UITouch> {
        if beginning {
            let holds = appliedAccessibility?.holdsTouches == true
            for touch in touches {
                if holds {
                    heldTouchIDs.insert(ObjectIdentifier(touch))
                } else {
                    heldTouchIDs.remove(ObjectIdentifier(touch))
                }
            }
        }
        return touches.filter { !heldTouchIDs.contains(ObjectIdentifier($0)) }
    }

    /// The touches of the system pointer's buttons go to the guest's mouse
    /// when the application gives it one; every other touch is a finger of
    /// the touchscreen, as is a pointer's when there is no mouse. A touch is
    /// the mouse's from the moment it begins to its end, whatever the routing
    /// does meanwhile, and a finger's likewise.
    private func split(_ touches: Set<UITouch>, beginning: Bool) -> (pointer: [UITouch], fingers: [UITouch]) {
        guard let hardwareInput else { return ([], Array(touches)) }
        var pointer: [UITouch] = []
        var fingers: [UITouch] = []
        for touch in touches {
            let identity = ObjectIdentifier(touch)
            guard touch.type == .indirectPointer else {
                fingers.append(touch)
                continue
            }
            if beginning {
                if hardwareInput.isActive, hardwareInput.routesPointer {
                    pointerTouchIDs.insert(identity)
                    pointer.append(touch)
                } else {
                    fingers.append(touch)
                }
            } else if pointerTouchIDs.contains(identity) {
                pointer.append(touch)
            } else {
                fingers.append(touch)
            }
        }
        return (pointer, fingers)
    }

    private func forward(_ touches: [UITouch], _ phase: GuestPointerTracker.Phase, _ event: UIEvent?) {
        guard let hardwareInput else { return }
        let mapping = pointerMapping()
        for touch in touches {
            let buttons = HardwareButtons.normalized(uiKitMask: event?.buttonMask.rawValue ?? 0)
            hardwareInput.pointerTouch(
                phase, at: mapping?.position(of: touch.location(in: self)), buttons: buttons)
        }
    }

    private func touchGeometry() -> GuestTouchGeometry? {
        GuestTouchGeometry(
            coordinateSpace: .touchscreen,
            boundsSize: bounds.size,
            drawableSize: drawableSize,
            contentSize: guestContentSize ?? drawableSize
        )
    }

    func pointerMapping() -> GuestPointerMapping? {
        GuestPointerMapping(
            boundsSize: bounds.size,
            drawableSize: drawableSize,
            contentSize: guestContentSize ?? drawableSize
        )
    }

    private func sendTouchEvents(_ events: [GuestTouchContactEvent]) {
        for contact in events {
            if contact.event.cancelled {
                kernarium_runtime_loader_cancel_touch(contact.slot)
                contactDidChange?(Int(contact.slot), false)
                continue
            }
            kernarium_runtime_loader_send_touch(
                contact.slot,
                contact.event.x,
                contact.event.y,
                contact.event.pressed ? 1 : 0
            )
            contactDidChange?(Int(contact.slot), contact.event.pressed)
        }
        touchContacts.didSend(events)
    }

    func cancelTrackedTouches() {
        sendTouchEvents(touchContacts.cancelAll())
        pointerTouchIDs.removeAll()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let windowObserver {
            NotificationCenter.default.removeObserver(windowObserver)
            self.windowObserver = nil
        }
        if let window {
            // Keys held when the window stops being the key one (another
            // window or app took the focus) are not released by UIKit.
            windowObserver = NotificationCenter.default.addObserver(
                forName: UIWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.hardwareInput?.releaseKeys() }
            }
        }
        if window == nil {
            cancelTrackedTouches()
            hardwareInput?.releaseAll()
            releaseStylus()
        } else if hardwareFocusWanted || softwareKeyboardWanted {
            claimKeyboardFocus()
        }
        if window != nil, appliedAccessibility?.takesFocus == true, !focusWasAllowed {
            applyAccessibility(appliedAccessibility)
        }
        windowDidChange?()
    }

    // MARK: Keyboard focus

    func setKeyboardFocus(softwareVisible: Bool, hardwareFocus: Bool) {
        let softwareWanted = softwareVisible && self is TextGuestMetalView
        let reload = isFirstResponder && softwareKeyboardWanted != softwareWanted
        updateSoftwareKeyboardWanted(softwareWanted)
        setHardwareFocus(hardwareFocus)
        if reload, isFirstResponder { reloadInputViews() }
    }

    private func updateSoftwareKeyboardWanted(_ wanted: Bool) {
        guard wanted != softwareKeyboardWanted else { return }
        softwareKeyboardWanted = wanted
        (self as? TextGuestMetalView)?.softwareKeyboardChanged()
    }

    /// Whether the system's hardware keys reach the guest through this view:
    /// as positions, with a hardware input, or as the characters of a text
    /// view.
    fileprivate var takesHardwareKeys: Bool { hardwareInput != nil }

    func setHardwareFocus(_ wanted: Bool) {
        hardwareFocusWanted = wanted && takesHardwareKeys
        if hardwareFocusWanted || softwareKeyboardWanted {
            claimKeyboardFocus()
        } else if isFirstResponder {
            resignFirstResponder()
        }
    }

    private func claimKeyboardFocus() {
        guard window != nil, !isFirstResponder else { return }
        becomeFirstResponder()
    }

    /// A touch on the display is the person turning to the guest: it takes
    /// the keys back from anything that had them.
    private func reclaimHardwareFocus() {
        if hardwareFocusWanted { claimKeyboardFocus() }
    }

    @discardableResult
    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { hardwareInput?.gate?.gateResponderChanged(true) }
        return became
    }

    @discardableResult
    override func resignFirstResponder() -> Bool {
        // When the display asks to resign, it has already cleared software intent.
        if isFirstResponder, softwareKeyboardWanted, let softwareKeyboardDidResign {
            guard super.resignFirstResponder() else { return false }
            updateSoftwareKeyboardWanted(false)
            softwareKeyboardDidResign(self)
            return true
        }
        // Keys held when the keys go elsewhere are not released by anyone else.
        hardwareInput?.releaseKeys()
        let resigned = super.resignFirstResponder()
        if resigned { hardwareInput?.gate?.gateResponderChanged(false) }
        return resigned
    }

    fileprivate func finishSoftwareKeyboardDismissal() {
        if hardwareFocusWanted, window?.isKeyWindow == true { claimKeyboardFocus() }
        if !isFirstResponder {
            hardwareInput?.releaseKeys()
            hardwareInput?.gate?.gateResponderChanged(false)
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let hardwareInput else {
            super.pressesBegan(presses, with: event)
            return
        }
        // A press the guest does not take (a remote's button) is the system's.
        var others = Set<UIPress>()
        var keys: [UInt32: Bool] = [:]
        for press in presses {
            guard let key = press.key else {
                others.insert(press)
                continue
            }
            keys[UInt32(truncatingIfNeeded: key.keyCode.rawValue)] = key.modifierFlags.contains(.alphaShift)
        }
        var passedUp = Set<UIPress>()
        for usage in HardwareKeyboardState.ordered(Array(keys.keys), pressing: true)
        where hardwareInput.keyDown(usage: usage, alphaShift: keys[usage] ?? false) {
            // The bridge's Cmd-V: the V goes on up the responder chain, to the key command.
            passedUp.formUnion(presses.filter { Self.usage(of: $0) == usage })
        }
        if !passedUp.isEmpty { super.pressesBegan(passedUp, with: event) }
        if !others.isEmpty { super.pressesBegan(others, with: event) }
    }

    private static func usage(of press: UIPress) -> UInt32? {
        press.key.map { UInt32(truncatingIfNeeded: $0.keyCode.rawValue) }
    }

    // MARK: Cmd-V for the clipboard bridge

    /// Cmd-V exists only while the bridge claims it: the V that goes up the
    /// responder chain (`GuestKeyGate`) then runs it, and `paste(_:)` is the
    /// one place the pasteboard is read for a key. Nothing else of the view
    /// answers a paste.
    override var keyCommands: [UIKeyCommand]? {
        guard hardwareInput?.gate?.gateClaimsPaste == true else { return super.keyCommands }
        let command = UIKeyCommand(action: #selector(paste(_:)), input: "v", modifierFlags: .command)
        command.wantsPriorityOverSystemBehavior = true
        return (super.keyCommands ?? []) + [command]
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return hardwareInput?.gate?.gateClaimsPaste == true }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        hardwareInput?.gate?.gatePaste()
    }

    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard hardwareInput != nil else {
            super.pressesChanged(presses, with: event)
            return
        }
        let others = presses.filter { $0.key == nil }
        if !others.isEmpty { super.pressesChanged(others, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let hardwareInput else {
            super.pressesEnded(presses, with: event)
            return
        }
        let usages = presses.compactMap { $0.key.map { UInt32(truncatingIfNeeded: $0.keyCode.rawValue) } }
        var passedUp = Set<UIPress>()
        for usage in HardwareKeyboardState.ordered(usages, pressing: false) where hardwareInput.keyUp(usage: usage) {
            passedUp.formUnion(presses.filter { Self.usage(of: $0) == usage })
        }
        if !passedUp.isEmpty { super.pressesEnded(passedUp, with: event) }
        let others = presses.filter { $0.key == nil }
        if !others.isEmpty { super.pressesEnded(others, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard let hardwareInput else {
            super.pressesCancelled(presses, with: event)
            return
        }
        // The system took the keys (Command-H, an alert): none of the ones
        // held will come up on its own.
        hardwareInput.releaseKeys()
        let others = presses.filter { $0.key == nil }
        if !others.isEmpty { super.pressesCancelled(others, with: event) }
    }

    // MARK: System pointer

    private func installPointerRecognizers() {
        guard hoverRecognizer == nil else { return }
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hovered(_:)))
        hover.delegate = self
        addGestureRecognizer(hover)
        hoverRecognizer = hover
        restrictMouseHover()
        // A trackpad's two-finger scroll is continuous and a wheel's step is
        // discrete; the two differ in how far a step of the guest's wheel is.
        for mask in [UIScrollTypeMask.continuous, .discrete] {
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scrolled(_:)))
            scroll.allowedScrollTypesMask = mask
            // Only a scroll event: a finger's drag is a touch of the guest's.
            scroll.maximumNumberOfTouches = 0
            scroll.cancelsTouchesInView = false
            scroll.delaysTouchesBegan = false
            scroll.delaysTouchesEnded = false
            scroll.delegate = self
            addGestureRecognizer(scroll)
            scrollRecognizers.append(scroll)
        }
        let interaction = UIPointerInteraction(delegate: self)
        addInteraction(interaction)
        pointerInteraction = interaction
    }

    private func removePointerRecognizers() {
        if let hoverRecognizer { removeGestureRecognizer(hoverRecognizer) }
        hoverRecognizer = nil
        mouseHoverTouchTypes = nil
        for recognizer in scrollRecognizers { removeGestureRecognizer(recognizer) }
        scrollRecognizers = []
        if let pointerInteraction { removeInteraction(pointerInteraction) }
        pointerInteraction = nil
    }

    /// Asks UIKit to ask again whether the system pointer is hidden over the
    /// display, after `GuestHardwareInput.routesPointer` changed.
    func pointerStyleDidChange() {
        pointerInteraction?.invalidate()
    }

    @objc private func hovered(_ recognizer: UIHoverGestureRecognizer) {
        guard let hardwareInput else { return }
        switch recognizer.state {
        case .began, .changed:
            // A hovering Apple Pencil is not a mouse.
            guard recognizer.zOffset == 0 else { return }
            let point = recognizer.location(in: self)
            hardwareInput.hover(pointerMapping()?.position(of: point), at: point, beginning: recognizer.state == .began)
        case .ended, .cancelled, .failed:
            hardwareInput.hover(nil, at: nil, beginning: false)
        default:
            break
        }
    }

    @objc private func scrolled(_ recognizer: UIPanGestureRecognizer) {
        guard let hardwareInput else { return }
        switch recognizer.state {
        case .began, .changed:
            let translation = recognizer.translation(in: self)
            recognizer.setTranslation(.zero, in: self)
            hardwareInput.scroll(
                translation: translation, continuous: recognizer.allowedScrollTypesMask == .continuous,
                beginning: recognizer.state == .began)
        default:
            break
        }
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }

    /// The pointer is hidden over the guest's display only, not over the bars
    /// beside it: that is where the system's pointer is still the person's.
    func pointerInteraction(
        _ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest,
        defaultRegion: UIPointerRegion
    ) -> UIPointerRegion? {
        hiddenPointerRegion(at: request.location).map { UIPointerRegion(rect: $0) }
    }

    /// The part of the view where the system pointer is hidden, if `location`
    /// is in it: the guest's display while the mouse is the guest's.
    func hiddenPointerRegion(at location: CGPoint) -> CGRect? {
        guard hardwareInput?.hidesSystemPointer == true,
              let frame = pointerMapping()?.displayFrame, frame.contains(location) else { return nil }
        return frame
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        hardwareInput?.hidesSystemPointer == true ? .hidden() : nil
    }
}

/// Kernarium's guest view, which also takes the characters of the system
/// keyboard: the on-screen keyboard types into the guest through the Linux
/// keyboard map, by character. Andarium's view takes no text, and its keys
/// are positions (`GuestHardwareInput`). The keyboard repeats a held Delete
/// for a `UITextInput` with text before its caret (`GuestKeyboardText`).
final class TextGuestMetalView: GuestMetalView, UIKeyInput {
    private lazy var emptyInputView = UIView(frame: .zero)
    private let sendKey: @MainActor (UInt16, Bool) -> Void
    private var savedAssistantGroups: (leading: [UIBarButtonItemGroup], trailing: [UIBarButtonItemGroup])?
    var keyboardText = GuestKeyboardText()
    weak var inputDelegate: (any UITextInputDelegate)?
    var markedTextStyle: [NSAttributedString.Key: Any]?
    private(set) lazy var tokenizer: any UITextInputTokenizer = UITextInputStringTokenizer(textInput: self)

    init(
        frame: CGRect, device: MTLDevice?,
        sendKey: @escaping @MainActor (UInt16, Bool) -> Void = { code, pressed in
            kernarium_runtime_loader_send_key(code, pressed ? 1 : 0)
        }
    ) {
        self.sendKey = sendKey
        super.init(frame: frame, device: device)
        addInteraction(UIScribbleInteraction(delegate: self))
        updateAssistantBar()
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// The keyboard opens on a text it has typed none of, and a composition
    /// does not outlive it.
    fileprivate func softwareKeyboardChanged() {
        keyboardText.marked = ""
        forgetTypedText()
        updateAssistantBar()
    }

    /// The guest's caret may have moved: the keyboard is told that nothing is
    /// before it but a line break.
    func forgetTypedText() {
        guard !keyboardText.typed.isEmpty || keyboardText.selection != nil else { return }
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.textWillChange(self)
        keyboardText.forget()
        inputDelegate?.textDidChange(self)
        inputDelegate?.selectionDidChange(self)
    }

    private lazy var touchNotice: GuestTouchNotice = {
        let notice = GuestTouchNotice()
        notice.began = { [weak self] in self?.forgetTypedText() }
        return notice
    }()

    override func didMoveToWindow() {
        super.didMoveToWindow()
        touchNotice.view?.removeGestureRecognizer(touchNotice)
        window?.addGestureRecognizer(touchNotice)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        // A hardware key may move the guest's caret.
        if presses.contains(where: { $0.key != nil }) { forgetTypedText() }
        super.pressesBegan(presses, with: event)
    }

    fileprivate func updateAssistantBar() {
        let item = inputAssistantItem
        if softwareKeyboardWanted {
            guard let savedAssistantGroups else { return }
            item.leadingBarButtonGroups = savedAssistantGroups.leading
            item.trailingBarButtonGroups = savedAssistantGroups.trailing
            self.savedAssistantGroups = nil
        } else {
            savedAssistantGroups = (item.leadingBarButtonGroups, item.trailingBarButtonGroups)
            item.leadingBarButtonGroups = []
            item.trailingBarButtonGroups = []
        }
    }

    fileprivate override var takesHardwareKeys: Bool { true }

    /// Characters are the guest's keys while the on-screen keyboard is
    /// wanted, and while the view holds the hardware keyboard's focus and has
    /// no input of its own that takes the keys as positions (which keeps them
    /// from UIKit's text input).
    private var wantsCharacters: Bool { softwareKeyboardWanted || (hardwareFocusWanted && hardwareInput == nil) }

    // Replace the system keyboard, not the first responder, while only
    // hardware keys are wanted.
    override var inputView: UIView? { softwareKeyboardWanted ? nil : emptyInputView }
    var hasText: Bool { wantsCharacters }
    var keyboardType: UIKeyboardType = .asciiCapable
    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var smartDashesType: UITextSmartDashesType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var spellCheckingType: UITextSpellCheckingType = .no
    var inlinePredictionType: UITextInlinePredictionType = .no

    /// A character the guest's map cannot type is dropped with nothing logged:
    /// it may be part of a password.
    func insertText(_ text: String) {
        guard wantsCharacters else { return }
        inputDelegate?.textWillChange(self)
        defer { inputDelegate?.textDidChange(self) }
        // What commits a composition takes its place.
        keyboardText.marked = ""
        keyboardText.selection = nil
        for character in LinuxKeyboard.asciiForm(of: text) {
            guard let stroke = LinuxKeyboard.stroke(for: character) else { continue }
            keyboardText.type(character)
            if stroke.shifted {
                sendKey(LinuxKeyboard.leftShift, true)
            }
            sendKey(stroke.code, true)
            sendKey(stroke.code, false)
            if stroke.shifted {
                sendKey(LinuxKeyboard.leftShift, false)
            }
        }
    }

    func deleteBackward() {
        guard wantsCharacters else { return }
        inputDelegate?.textWillChange(self)
        defer { inputDelegate?.textDidChange(self) }
        // A selection of typed text goes whole.
        let selected = keyboardText.selection.map { keyboardText.typedCount(in: $0) } ?? 0
        keyboardText.selection = nil
        // What is being composed has not reached the guest.
        if keyboardText.marked.isEmpty {
            for _ in 0..<max(1, selected) {
                keyboardText.deleteLast()
                sendKey(LinuxKeyboard.backspace, true)
                sendKey(LinuxKeyboard.backspace, false)
            }
        } else {
            keyboardText.marked.removeLast()
        }
    }
}

// MARK: Apple Pencil

/// The guest's stylus (`GuestMetalView.stylus`): what UIKit says of an Apple
/// Pencil, as the plain values `GuestStylusState` decides on. The view only
/// reads UIKit; nothing here decides what the guest is told.
extension GuestMetalView {
    /// A Pencil touch is the stylus's from the moment it begins, when the guest
    /// has a stylus, whatever the application gives the display (the mouse's
    /// routing, the finger path's early return); every other touch is as it was
    /// before the stylus existed, a Pencil touch on a guest without one
    /// included. A touch keeps its destination to its end.
    fileprivate func splitStylus(
        _ touches: Set<UITouch>, beginning: Bool
    ) -> (stylus: [UITouch], others: Set<UITouch>) {
        var taken: [UITouch] = []
        var others = touches
        for touch in touches {
            let identity = ObjectIdentifier(touch)
            let destination = beginning
                ? stylusRouting.begin(identity, isPencil: touch.type == .pencil, hasStylus: stylus != nil)
                : stylusRouting.follow(identity)
            if destination == .stylus {
                taken.append(touch)
                others.remove(touch)
            }
        }
        return (taken, others)
    }

    /// Where the Pencil is at `touch`'s sample, in the touchscreen's range;
    /// nil while the view has no display to map to.
    private func pencilPose(_ touch: UITouch) -> GuestStylusPose? {
        guard let position = pointerMapping()?.position(of: touch.preciseLocation(in: self)) else { return nil }
        let azimuth = touch.azimuthUnitVector(in: self)
        return GuestStylusPose(
            x: Double(position.x), y: Double(position.y), inside: position.inside,
            force: Double(touch.force), maximumForce: Double(touch.maximumPossibleForce),
            altitude: Double(touch.altitudeAngle), azimuthX: Double(azimuth.dx), azimuthY: Double(azimuth.dy))
    }

    /// A host-only change of the view (a resize with the guest's display as it
    /// was, a window that is widened) changes where a point of the view lies on
    /// the display without a guest-size notice, which a display change is the
    /// only other cause of. What the Pencil held was drawn through the old
    /// mapping, so it ends here, and the touch it belonged to is retired through
    /// its end like any forced release's.
    fileprivate func checkStylusMapping() {
        guard stylus != nil else { return }
        let mapping = pointerMapping()
        if let before = stylusMapping, before != mapping { releaseStylus() }
        stylusMapping = mapping
    }

    fileprivate func stylusTouchBegan(_ touch: UITouch) {
        checkStylusMapping()
        guard let stylus, let stylusOwner else { return }
        // A touch with no position is the state's as well: it ends a hover
        // the guest still shows, and the touch's later samples are its own.
        stylus.touchBegan(stylusOwner, touch: ObjectIdentifier(touch), pose: pencilPose(touch))
    }

    /// One pose for each of UIKit's coalesced samples, and the touch's own when
    /// it is not the last of them.
    fileprivate func stylusTouchMoved(_ touch: UITouch, _ event: UIEvent?) {
        checkStylusMapping()
        guard let stylus, let stylusOwner else { return }
        var poses = (event?.coalescedTouches(for: touch) ?? []).compactMap { pencilPose($0) }
        if let current = pencilPose(touch) {
            let last = poses.last
            if last == nil || last?.x != current.x || last?.y != current.y || last?.force != current.force {
                poses.append(current)
            }
        }
        stylus.touchMoved(stylusOwner, touch: ObjectIdentifier(touch), poses: poses)
    }

    fileprivate func stylusTouchEnded(_ touch: UITouch) {
        checkStylusMapping()
        guard let stylus, let stylusOwner else { return }
        stylus.touchEnded(stylusOwner, touch: ObjectIdentifier(touch), pose: pencilPose(touch))
    }

    fileprivate func stylusTouchCancelled(_ touch: UITouch) {
        guard let stylus, let stylusOwner else { return }
        stylus.touchCancelled(stylusOwner, touch: ObjectIdentifier(touch))
    }

    /// The view stops being in a state to hold the Pencil: it leaves its
    /// window, its display changes, the application leaves the front.
    fileprivate func releaseStylus() {
        guard let stylus, let stylusOwner else { return }
        stylus.release(stylusOwner)
    }

    fileprivate func endStylusHover() {
        guard let stylus, let stylusOwner else { return }
        stylus.hoverEnded(stylusOwner)
    }

    fileprivate func installStylusRecognizers() {
        if stylusHoverRecognizer == nil {
            let hover = UIHoverGestureRecognizer(target: self, action: #selector(pencilHovered(_:)))
            hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
            hover.delegate = self
            addGestureRecognizer(hover)
            stylusHoverRecognizer = hover
        }
        if pencilInteraction == nil {
            let interaction = UIPencilInteraction(delegate: self)
            addInteraction(interaction)
            pencilInteraction = interaction
        }
        if stylusObservers.isEmpty {
            stylusObservers = [
                UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification,
                UIScene.willDeactivateNotification,
            ].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notice in
                    let scene = notice.object as? UIScene
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if let scene, scene !== self.window?.windowScene { return }
                        self.releaseStylus()
                    }
                }
            }
        }
    }

    fileprivate func removeStylusRecognizers() {
        if let stylusHoverRecognizer { removeGestureRecognizer(stylusHoverRecognizer) }
        stylusHoverRecognizer = nil
        if let pencilInteraction { removeInteraction(pencilInteraction) }
        pencilInteraction = nil
        for observer in stylusObservers { NotificationCenter.default.removeObserver(observer) }
        stylusObservers = []
    }

    /// The mouse's hover recogniser takes the system pointer alone while the
    /// guest has a stylus, so that a hovering Pencil reaches the stylus's
    /// recogniser only; it takes what it did before, with none.
    fileprivate func restrictMouseHover() {
        guard let hover = hoverRecognizer else { return }
        if stylus != nil {
            if mouseHoverTouchTypes == nil { mouseHoverTouchTypes = hover.allowedTouchTypes }
            hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        } else if let saved = mouseHoverTouchTypes {
            hover.allowedTouchTypes = saved
            mouseHoverTouchTypes = nil
        }
    }

    @objc fileprivate func pencilHovered(_ recognizer: UIHoverGestureRecognizer) {
        checkStylusMapping()
        guard let stylus, let stylusOwner else { return }
        switch recognizer.state {
        case .began, .changed:
            if let scene = window?.windowScene, scene.activationState != .foregroundActive { return }
            guard let position = pointerMapping()?.position(of: recognizer.location(in: self)) else { return }
            let azimuth = recognizer.azimuthUnitVector(in: self)
            let height = Double(recognizer.zOffset)
            stylus.hoverChanged(stylusOwner, pose: GuestStylusPose(
                x: Double(position.x), y: Double(position.y), inside: position.inside,
                altitude: Double(recognizer.altitudeAngle), azimuthX: Double(azimuth.dx), azimuthY: Double(azimuth.dy),
                distance: height.isFinite ? min(max(height, 0), 1) : 0))
        case .ended, .cancelled, .failed:
            stylus.hoverEnded(stylusOwner)
        default:
            break
        }
    }

    /// What the iPad's Pencil setting says an interaction does, in the terms of
    /// the state: a setting that leaves it to the application, the system's
    /// shortcut, or off.
    private static func pencilAction(_ preferred: UIPencilPreferredAction) -> GuestPencilAction {
        switch preferred {
        case .ignore: .ignore
        case .runSystemShortcut: .systemShortcut
        default: .application
        }
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        guard let stylus, let stylusOwner else { return }
        stylus.doubleTap(stylusOwner, action: Self.pencilAction(UIPencilInteraction.preferredTapAction))
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard let stylus, let stylusOwner else { return }
        let phase: GuestPencilPhase
        switch squeeze.phase {
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended: phase = .ended
        case .cancelled: phase = .cancelled
        @unknown default: phase = .cancelled
        }
        stylus.squeeze(
            stylusOwner, phase: phase, action: Self.pencilAction(UIPencilInteraction.preferredSqueezeAction))
    }

    #if DEBUG
    /// A scripted run drives the state as this view's owner: the view that
    /// replaced this one retires the token, and the run's calls are refused as
    /// a dismantled view's late callbacks are.
    func scriptedStylusRun() -> GuestStylusScriptRun? {
        guard let stylus, let stylusOwner else { return nil }
        return GuestStylusScriptRun(state: stylus, owner: stylusOwner)
    }
    #endif
}
