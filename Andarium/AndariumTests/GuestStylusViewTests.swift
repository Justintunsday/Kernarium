// SPDX-License-Identifier: GPL-2.0-or-later

import CoreGraphics
import GuestHostCore
import ObjectiveC
import Testing
import UIKit
@testable import Andarium

/// A touch of a given kind at a given point, with the Pencil's own readings.
private final class PenTouch: UITouch {
    var kind: UITouch.TouchType = .pencil
    var point = CGPoint.zero
    var pressure: CGFloat = 1
    override var type: UITouch.TouchType { kind }
    override func location(in view: UIView?) -> CGPoint { point }
    override func preciseLocation(in view: UIView?) -> CGPoint { point }
    override var force: CGFloat { pressure }
    override var maximumPossibleForce: CGFloat { 4 }
    override var altitudeAngle: CGFloat { .pi / 3 }
    override func azimuthUnitVector(in view: UIView?) -> CGVector { CGVector(dx: 1, dy: 0) }

    init(_ kind: UITouch.TouchType, at point: CGPoint) {
        super.init()
        self.kind = kind
        self.point = point
    }
}

/// A hover of the Pencil as UIKit's recogniser reports it.
private final class PenHover: UIHoverGestureRecognizer {
    var phase = UIGestureRecognizer.State.began
    var point = CGPoint.zero
    override var state: UIGestureRecognizer.State {
        get { phase }
        set {}
    }
    override func location(in view: UIView?) -> CGPoint { point }
    override var zOffset: CGFloat { 0.3 }
    override var altitudeAngle: CGFloat { .pi / 3 }
    override func azimuthUnitVector(in view: UIView?) -> CGVector { CGVector(dx: 1, dy: 0) }

    init(at point: CGPoint) {
        super.init(target: nil, action: nil)
        self.point = point
    }
}

/// An event that has the samples UIKit coalesced into a move and the ones it
/// predicted after it.
private final class PenEvent: UIEvent {
    var coalesced: [UITouch] = []
    var predicted: [UITouch] = []
    override func coalescedTouches(for touch: UITouch) -> [UITouch]? { coalesced }
    override func predictedTouches(for touch: UITouch) -> [UITouch]? { predicted }
}

@MainActor
private final class DisplayTransition: NSObject, UIViewControllerTransitionCoordinator {
    let containerView = UIView()
    let targetTransform = CGAffineTransform.identity
    let presentationStyle = UIModalPresentationStyle.none
    let isAnimated = true
    let initiallyInteractive = false
    let isInteractive = false
    let isInterruptible = false
    let isCancelled = false
    let transitionDuration = 0.25
    let percentComplete: CGFloat = 0
    let completionVelocity: CGFloat = 0
    let completionCurve = UIView.AnimationCurve.easeInOut

    func viewController(forKey key: UITransitionContextViewControllerKey) -> UIViewController? { nil }
    func view(forKey key: UITransitionContextViewKey) -> UIView? { nil }
    func animate(
        alongsideTransition animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?
    ) -> Bool { true }
    func animateAlongsideTransition(
        in view: UIView?,
        animation: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?,
        completion: ((any UIViewControllerTransitionCoordinatorContext) -> Void)?
    ) -> Bool { true }
    func notifyWhenInteractionChanges(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
    func notifyWhenInteractionEnds(_ handler: @escaping (any UIViewControllerTransitionCoordinatorContext) -> Void) {}
}

/// What the display view does with an Apple Pencil's touches, through the view
/// itself: both destinations recorded, the finger path and the stylus.
@MainActor
@Suite(.serialized)
struct GuestStylusViewTests {
    /// Where the view's two destinations were told what, in order.
    @MainActor
    private final class Rig {
        let view = GuestMetalView(frame: CGRect(x: 0, y: 0, width: 200, height: 100), device: nil)
        var samples: [GuestStylusSample] = []
        /// The finger path: a contact's slot and whether it is pressed (a cancel
        /// is a release here, as the view reports both the same way).
        var contacts: [(slot: Int, pressed: Bool)] = []
        private(set) var state: GuestStylusState?

        /// A square display of 100 points, centred in a view of 200 x 100:
        /// the display spans x 50 through 150.
        init(stylus: Bool = true, hardwareInput: Bool = false) {
            view.autoResizeDrawable = false
            view.drawableSize = CGSize(width: 200, height: 100)
            view.setGuestDisplay(width: 100, height: 100)
            view.contactDidChange = { [unowned self] slot, pressed in contacts.append((slot, pressed)) }
            if hardwareInput { view.hardwareInput = GuestHardwareInput(clock: { 10 }) }
            if stylus {
                let state = GuestStylusState { [unowned self] in samples.append($0) }
                self.state = state
                view.stylus = state
            }
        }

        func taken() -> [GuestStylusSample] {
            defer { samples = [] }
            return samples
        }

        /// The view's own hover action, as the recogniser calls it.
        func hover(_ recognizer: PenHover) {
            _ = view.perform(NSSelectorFromString("pencilHovered:"), with: recognizer)
        }

        var fingerEvents: [String] { contacts.map { "\($0.slot)\($0.pressed ? "+" : "-")" } }

        /// What the finger path reports for one touch of `kind` that begins at
        /// `from`, moves to `to` and ends, with nothing else on the view: the
        /// reference the Pencil's touches must leave the finger path's as.
        static func reference(_ kind: UITouch.TouchType, from: CGPoint, to: CGPoint) -> [String] {
            let rig = Rig(stylus: false)
            let touch = PenTouch(kind, at: from)
            rig.view.touchesBegan([touch], with: nil)
            touch.point = to
            rig.view.touchesMoved([touch], with: nil)
            rig.view.touchesEnded([touch], with: nil)
            return rig.fingerEvents
        }
    }

    private static func at(_ x: CGFloat, _ y: CGFloat = 50) -> CGPoint { CGPoint(x: x, y: y) }

    /// The touchscreen range's value of a view x on the display.
    private static func range(_ x: CGFloat) -> Double { Double(((x - 50) * 32768 / 100).rounded(.down)) }

    // MARK: Routing

    @Test(arguments: [false, true])
    func aPencilTouchIsTheStylusAndAFingerTheTouchscreenWhetherOrNotTheApplicationRoutesHardwareInput(
        hardwareInput: Bool
    ) {
        let rig = Rig(hardwareInput: hardwareInput)
        let pen = PenTouch(.pencil, at: Self.at(100))
        let finger = PenTouch(.direct, at: Self.at(60))
        rig.view.touchesBegan([pen, finger], with: nil)
        // The Pencil is a stylus contact; the finger is a touch and nothing else.
        #expect(rig.samples.count == 1 && rig.samples[0].contact && rig.samples[0].x == Self.range(100))
        pen.point = Self.at(110)
        finger.point = Self.at(70)
        rig.view.touchesMoved([pen, finger], with: nil)
        rig.view.touchesEnded([pen, finger], with: nil)
        let seen = rig.taken()
        #expect(seen.allSatisfy { $0.x == Self.range(100) || $0.x == Self.range(110) || !$0.inRange }, "\(seen.map(\.x))")
        #expect(seen.last?.inRange == false, "the lift")
        let alone = Rig.reference(.direct, from: Self.at(60), to: Self.at(70))
        #expect(rig.fingerEvents == alone, "the finger's own contact only: \(rig.fingerEvents) against \(alone)")
    }

    @Test func aPencilTouchOnAViewWithNoStylusIsAFinger() {
        let rig = Rig(stylus: false)
        let pen = PenTouch(.pencil, at: Self.at(100))
        rig.view.touchesBegan([pen], with: nil)
        pen.point = Self.at(110)
        rig.view.touchesMoved([pen], with: nil)
        rig.view.touchesEnded([pen], with: nil)
        #expect(rig.samples.isEmpty)
        let finger = Rig.reference(.direct, from: Self.at(100), to: Self.at(110))
        #expect(!finger.isEmpty && rig.fingerEvents == finger, "\(rig.fingerEvents) against \(finger)")
    }

    @Test func aTouchKeepsItsDestinationWhenTheViewGainsOrLosesTheStylusMeanwhile() {
        let rig = Rig(stylus: false)
        let pen = PenTouch(.pencil, at: Self.at(100))
        rig.view.touchesBegan([pen], with: nil)
        let state = GuestStylusState { rig.samples.append($0) }
        rig.view.stylus = state
        pen.point = Self.at(110)
        rig.view.touchesMoved([pen], with: nil)
        rig.view.touchesEnded([pen], with: nil)
        #expect(rig.samples.isEmpty, "the stylus took a touch that began as a finger's")
        let finger = Rig.reference(.direct, from: Self.at(100), to: Self.at(110))
        #expect(!finger.isEmpty && rig.fingerEvents == finger, "\(rig.fingerEvents) against \(finger)")
    }

    // MARK: A display that holds touches back

    /// The display as it is during the hand-over to Android's screen reader, or as it is after it.
    private static func display(holdsTouches: Bool) -> GuestDisplayAccessibility {
        var accessibility = GuestDisplayAccessibility(label: "Android screen", directTouch: true)
        accessibility.holdsTouches = holdsTouches
        return accessibility
    }

    /// Neither a finger's touch nor the Pencil's reaches the guest from a touch that began while the display held
    /// touches back, whenever it ends; the next one reaches it again.
    @Test(arguments: [false, true])
    func aDisplayThatHoldsTouchesGivesTheGuestNone(hardwareInput: Bool) {
        let rig = Rig(hardwareInput: hardwareInput)
        rig.view.applyAccessibility(Self.display(holdsTouches: true))
        let pen = PenTouch(.pencil, at: Self.at(100))
        let finger = PenTouch(.direct, at: Self.at(60))
        let pointer = PenTouch(.indirectPointer, at: Self.at(80))
        rig.view.touchesBegan([pen, finger, pointer], with: nil)
        finger.point = Self.at(70)
        rig.view.touchesMoved([pen, finger, pointer], with: nil)
        // The hold ends while they are down: they are held to their end.
        rig.view.applyAccessibility(Self.display(holdsTouches: false))
        rig.view.touchesMoved([pen, finger, pointer], with: nil)
        rig.view.touchesEnded([pen, pointer], with: nil)
        rig.view.touchesCancelled([finger], with: nil)
        #expect(rig.samples.isEmpty && rig.fingerEvents.isEmpty, "\(rig.fingerEvents)")

        let next = PenTouch(.direct, at: Self.at(60))
        rig.view.touchesBegan([next], with: nil)
        rig.view.touchesEnded([next], with: nil)
        #expect(rig.fingerEvents.first == "0+" && rig.fingerEvents.last == "0-", "\(rig.fingerEvents)")
    }

    @Test func aTouchThatBeganBeforeTheHoldStaysTheGuests() {
        let rig = Rig(stylus: false)
        let finger = PenTouch(.direct, at: Self.at(60))
        rig.view.touchesBegan([finger], with: nil)
        rig.view.applyAccessibility(Self.display(holdsTouches: true))
        rig.view.touchesEnded([finger], with: nil)
        #expect(rig.fingerEvents.first == "0+" && rig.fingerEvents.last == "0-", "\(rig.fingerEvents)")
    }

    // MARK: Samples

    @Test func aMoveSendsTheCoalescedSamplesInOrderAndNeverThePredictedOnes() {
        let rig = Rig()
        let pen = PenTouch(.pencil, at: Self.at(80))
        rig.view.touchesBegan([pen], with: nil)
        _ = rig.taken()
        let event = PenEvent()
        event.coalesced = [PenTouch(.pencil, at: Self.at(84)), PenTouch(.pencil, at: Self.at(88)), PenTouch(.pencil, at: Self.at(92))]
        event.predicted = [PenTouch(.pencil, at: Self.at(130)), PenTouch(.pencil, at: Self.at(140))]
        pen.point = Self.at(92)
        rig.view.touchesMoved([pen], with: event)
        let moved = rig.taken()
        #expect(moved.map(\.x) == [84, 88, 92].map { Self.range($0) }, "\(moved.map(\.x))")
        #expect(moved.allSatisfy { $0.contact && $0.inRange })
        // A touch whose position is past the last coalesced sample adds its own.
        let again = PenEvent()
        again.coalesced = [PenTouch(.pencil, at: Self.at(94))]
        again.predicted = [PenTouch(.pencil, at: Self.at(150))]
        pen.point = Self.at(96)
        rig.view.touchesMoved([pen], with: again)
        #expect(rig.taken().map(\.x) == [94, 96].map { Self.range($0) })
        rig.view.touchesEnded([pen], with: nil)
    }

    @Test func theFingerPathDoesNotSeeACoalescedPencilMoveAndTheStylusDoesNotSeeAFingersOne() {
        let rig = Rig()
        let pen = PenTouch(.pencil, at: Self.at(80))
        let finger = PenTouch(.direct, at: Self.at(60))
        rig.view.touchesBegan([pen, finger], with: nil)
        _ = rig.taken()
        let event = PenEvent()
        event.coalesced = [PenTouch(.pencil, at: Self.at(84)), PenTouch(.pencil, at: Self.at(88))]
        pen.point = Self.at(88)
        finger.point = Self.at(66)
        rig.view.touchesMoved([pen, finger], with: event)
        #expect(rig.taken().map(\.x) == [84, 88].map { Self.range($0) })
        #expect(rig.fingerEvents.count >= 2 && Set(rig.fingerEvents) == ["0+"], "the finger moved: \(rig.fingerEvents)")
    }

    @Test func aFingerMoveSendsOnlyItsCurrentSampleEvenWhenCoalescedSamplesExist() {
        let rig = Rig(stylus: false)
        let finger = PenTouch(.direct, at: Self.at(60))
        rig.view.touchesBegan([finger], with: nil)
        let event = PenEvent()
        event.coalesced = [
            PenTouch(.direct, at: Self.at(62)),
            PenTouch(.direct, at: Self.at(64)),
            PenTouch(.direct, at: Self.at(66)),
        ]
        finger.point = Self.at(66)
        rig.view.touchesMoved([finger], with: event)
        #expect(rig.fingerEvents == ["0+", "0+"], "\(rig.fingerEvents)")
    }

    // MARK: Cancel

    @Test func aCancelledPencilTouchLiftsTheStylusAtOnceWithoutAnyLaterEvent() {
        let rig = Rig()
        let pen = PenTouch(.pencil, at: Self.at(100))
        rig.view.touchesBegan([pen], with: nil)
        pen.point = Self.at(110)
        rig.view.touchesMoved([pen], with: nil)
        _ = rig.taken()
        rig.view.touchesCancelled([pen], with: nil)
        // Before anything else: the lift is the cancel's own, not a cleanup's.
        let cancelled = rig.taken()
        #expect(cancelled.count == 1 && !cancelled[0].inRange && !cancelled[0].contact, "\(cancelled)")
        #expect(rig.state?.phase == .out)
        // The finger path saw nothing of the Pencil.
        #expect(rig.fingerEvents.isEmpty)
        // A late end of the same touch adds nothing.
        rig.view.touchesEnded([pen], with: nil)
        #expect(rig.taken().isEmpty)
    }

    @Test func aCancelledFingerStaysOnTheFingerPathWhileThePencilKeepsDrawing() {
        let rig = Rig()
        let pen = PenTouch(.pencil, at: Self.at(100))
        let finger = PenTouch(.direct, at: Self.at(60))
        rig.view.touchesBegan([pen, finger], with: nil)
        _ = rig.taken()
        let begun = rig.fingerEvents
        rig.view.touchesCancelled([finger], with: nil)
        #expect(!begun.isEmpty && rig.fingerEvents.count == begun.count + 1 && rig.fingerEvents.last == "0-", "\(rig.fingerEvents)")
        #expect(rig.taken().isEmpty)
        #expect(rig.state?.phase == .contact)
        rig.view.touchesEnded([pen], with: nil)
        #expect(rig.taken().last?.inRange == false)
    }

    // MARK: A touch with no position

    @Test func aPencilTouchWithNoPositionEndsTheHoverTheGuestHeldAndItsLaterSamplesAreItsOwn() {
        let rig = Rig()
        let hover = PenHover(at: Self.at(100))
        rig.hover(hover)
        let hovering = rig.taken()
        #expect(hovering.count == 1 && hovering[0].inRange && !hovering[0].contact, "\(hovering)")
        // The tip comes down at a location that is not a number: the view has
        // no position for it, and the state still follows the touch.
        let pen = PenTouch(.pencil, at: CGPoint(x: CGFloat.nan, y: CGFloat.nan))
        rig.view.touchesBegan([pen], with: nil)
        let begun = rig.taken()
        #expect(begun.count == 1 && !begun[0].inRange, "the hover went on after the touch began: \(begun)")
        #expect(rig.state?.phase == .out)
        hover.phase = .ended
        rig.hover(hover)
        #expect(rig.taken().isEmpty, "UIKit's hover end after the touch's beginning")
        // The same touch's first position over the display is a stroke.
        pen.point = Self.at(110)
        rig.view.touchesMoved([pen], with: nil)
        let moved = rig.taken()
        #expect(moved.count == 1 && moved[0].contact && moved[0].x == Self.range(110), "\(moved)")
        rig.view.touchesEnded([pen], with: nil)
        let ended = rig.taken()
        #expect(ended.last?.inRange == false, "\(ended)")
        #expect(rig.state?.phase == .out)
        #expect(rig.fingerEvents.isEmpty)
    }

    // MARK: The mapping

    @Test func aDisplayTransitionEndsHoverBeforeTheMappingChanges() {
        let rig = Rig()
        let controller = GuestDisplayViewController(metalView: rig.view)
        let bounds = rig.view.bounds
        rig.hover(PenHover(at: Self.at(100)))
        #expect(rig.taken().map(\.inRange) == [true])

        controller.viewWillTransition(to: CGSize(width: 300, height: 100), with: DisplayTransition())

        #expect(rig.view.bounds == bounds)
        #expect(rig.taken().map(\.inRange) == [false])
        #expect(rig.state?.phase == .out)
    }

    @Test func onlyTheOwningSceneEndsHoverAndInactiveChangesCannotEnter() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first {
            $0.activationState == .foregroundActive
        })
        let window = try #require(scene.windows.first)
        let rig = Rig()
        let hover = PenHover(at: Self.at(100))
        let center = NotificationCenter.default
        rig.hover(hover)
        #expect(rig.taken().map(\.inRange) == [true])
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        #expect(rig.taken().isEmpty, "a scene that does not own the view")

        window.addSubview(rig.view)
        defer { rig.view.removeFromSuperview() }
        #expect(rig.view.window?.windowScene === scene)
        // The observer gets UIKit's notification on the main thread.
        center.post(name: UIScene.willDeactivateNotification, object: scene)
        #expect(rig.taken().map(\.inRange) == [false])

        // Substitute the UIKit getter only for this scene and synchronous
        // callback. The actual hover action still reads window.windowScene.
        let getter = #selector(getter: UIScene.activationState)
        let method = try #require(class_getInstanceMethod(type(of: scene), getter))
        let original = method_getImplementation(method)
        let read = unsafeBitCast(original, to: (@convention(c) (AnyObject, Selector) -> Int).self)
        let inactive: @convention(block) (AnyObject) -> Int = { candidate in
            candidate === scene ? UIScene.ActivationState.foregroundInactive.rawValue : read(candidate, getter)
        }
        let replacement = imp_implementationWithBlock(inactive)
        hover.phase = .changed
        do {
            method_setImplementation(method, replacement)
            defer {
                method_setImplementation(method, original)
                imp_removeBlock(replacement)
            }
            rig.hover(hover)
            #expect(rig.taken().isEmpty)
        }
        rig.hover(hover)
        #expect(rig.taken().map(\.inRange) == [true])
    }

    @Test func aWindowWidenedWithTheGuestsDisplayAsItWasEndsTheStrokeAndItsTouchIsRetired() {
        let rig = Rig()
        let pen = PenTouch(.pencil, at: Self.at(100))
        rig.view.touchesBegan([pen], with: nil)
        rig.view.touchesMoved([pen], with: nil)
        #expect(rig.taken().last?.contact == true)
        // Host only: the guest's display is the same 100 x 100.
        rig.view.frame = CGRect(x: 0, y: 0, width: 300, height: 100)
        rig.view.layoutIfNeeded()
        let released = rig.taken()
        #expect(released.count == 1 && !released[0].inRange, "the stroke goes on through a mapping that changed: \(released)")
        #expect(rig.state?.phase == .out)
        // The same touch goes on moving: it is nobody's, and its end adds nothing.
        pen.point = Self.at(120)
        rig.view.touchesMoved([pen], with: nil)
        rig.view.touchesEnded([pen], with: nil)
        #expect(rig.taken().isEmpty)
        // The next stroke is a new one, in the new mapping.
        let next = PenTouch(.pencil, at: Self.at(120))
        rig.view.touchesBegan([next], with: nil)
        let begun = rig.taken()
        #expect(begun.count == 1 && begun[0].contact)
        // 120 points of 300 are 80 of the 200 the display is drawn in.
        #expect(begun[0].x == Self.range(80))
        rig.view.touchesEnded([next], with: nil)
    }

    @Test func aMoveThatArrivesBeforeTheLayoutPassSeesTheNewMappingAndEndsTheStroke() {
        let rig = Rig()
        let pen = PenTouch(.pencil, at: Self.at(100))
        rig.view.touchesBegan([pen], with: nil)
        _ = rig.taken()
        // The bounds change, and the touch moves before the view lays out.
        rig.view.bounds = CGRect(x: 0, y: 0, width: 300, height: 100)
        pen.point = Self.at(120)
        rig.view.touchesMoved([pen], with: nil)
        let seen = rig.taken()
        #expect(seen.count == 1 && !seen[0].inRange, "\(seen)")
        rig.view.touchesEnded([pen], with: nil)
        #expect(rig.taken().isEmpty)
    }

    @Test func aLayoutThatChangesNothingEndsNothing() {
        let rig = Rig()
        let pen = PenTouch(.pencil, at: Self.at(100))
        rig.view.touchesBegan([pen], with: nil)
        _ = rig.taken()
        rig.view.setNeedsLayout()
        rig.view.layoutIfNeeded()
        rig.view.touchesMoved([pen], with: nil)
        #expect(rig.taken().allSatisfy { $0.contact })
        #expect(rig.state?.phase == .contact)
        rig.view.touchesEnded([pen], with: nil)
    }
}
