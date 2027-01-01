// SPDX-License-Identifier: GPL-2.0-or-later
import Testing
import UIKit
@testable import Andarium

/// Independent finger paths and slots, cancellation, viewport crossings, the
/// ten-contact limit, releasing all contacts and the spacing a lift keeps from
/// the touchscreen's last report. The host `virtio-input-protocol` unit test
/// covers the advertised multitouch axes, tracking-ID lifetimes and wraparound,
/// and legacy primary-finger coordinates.
@MainActor
struct MultitouchTests {
    private func geometry() throws -> GuestTouchGeometry {
        try #require(GuestTouchGeometry(
            coordinateSpace: GuestInputCoordinateSpace(
                size: CGSize(width: 1000, height: 1000)
            ),
            boundsSize: CGSize(width: 200, height: 100),
            drawableSize: CGSize(width: 200, height: 100),
            contentSize: CGSize(width: 100, height: 100)
        ))
    }

    @Test
    func pinchKeepsIndependentSlotsWhenOneFingerLifts() throws {
        let geometry = try geometry()
        var contacts = GuestTouchContacts<Int>()
        let first = try #require(contacts.begin(
            1, at: CGPoint(x: 80, y: 50), geometry: geometry
        ).first)
        let second = try #require(contacts.begin(
            2, at: CGPoint(x: 120, y: 50), geometry: geometry
        ).first)
        #expect(first.slot != second.slot)
        #expect(first.event == GuestTouchEvent(x: 300, y: 500, pressed: true))
        #expect(second.event == GuestTouchEvent(x: 700, y: 500, pressed: true))
        #expect(contacts.move(
            1, through: [CGPoint(x: 60, y: 50)], geometry: geometry
        ) == [GuestTouchContactEvent(
            slot: first.slot,
            event: GuestTouchEvent(x: 100, y: 500, pressed: true)
        )])
        #expect(contacts.cancel(1) == [GuestTouchContactEvent(
            slot: first.slot,
            event: GuestTouchEvent(
                x: 100, y: 500, pressed: false, cancelled: true
            )
        )])
        #expect(contacts.move(
            2, through: [CGPoint(x: 140, y: 50)], geometry: geometry
        ) == [GuestTouchContactEvent(
            slot: second.slot,
            event: GuestTouchEvent(x: 900, y: 500, pressed: true)
        )])
        let third = try #require(contacts.begin(
            3, at: CGPoint(x: 90, y: 40), geometry: geometry
        ).first)
        #expect(third.slot == first.slot)
        #expect(contacts.cancelAll().map(\.slot).sorted() ==
            [second.slot, third.slot].sorted())
        #expect(contacts.cancelAll().isEmpty)
        #expect(contacts.move(
            2, through: [CGPoint(x: 100, y: 50)], geometry: geometry
        ).isEmpty)
    }

    @Test
    func aMoveKeepsTheCurrentPointExactlyOnceAfterTheSamples() throws {
        let geometry = try geometry()
        let a = CGPoint(x: 80, y: 40)
        let b = CGPoint(x: 110, y: 50)
        let c = CGPoint(x: 120, y: 90)
        var contacts = GuestTouchContacts<Int>()
        _ = contacts.begin(1, at: a, geometry: geometry)
        for points in [[], [a], [a, b], [a, b, c], [a, c, c]] {
            var reference = contacts
            let ordered = GuestTouchSamples.ordered(coalesced: points, current: c)
            let expected = reference.move(1, through: ordered, geometry: geometry)
            let sent = contacts.move(1, coalesced: points, current: c, geometry: geometry)
            #expect(sent == expected)
        }
    }

    @Test
    func coalescedMovesKeepEveryReportAndTheFinalContactState() throws {
        let geometry = try geometry()
        let inside = CGPoint(x: 110, y: 40)
        let points = [
            inside, inside, CGPoint(x: 170, y: 20), CGPoint(x: 30, y: 80),
            CGPoint(x: 60, y: 90), CGPoint(x: CGFloat.nan, y: 80), inside, inside,
        ]
        var batch = GuestTouchContacts<Int>()
        _ = batch.begin(1, at: inside, geometry: geometry)
        var steps = batch
        let reports = batch.move(1, through: points, geometry: geometry)
        let individual = points.flatMap { steps.move(1, through: [$0], geometry: geometry) }
        #expect(reports == individual)
        #expect(reports.prefix(2).map(\.event) == Array(
            repeating: GuestTouchEvent(x: 600, y: 400, pressed: true), count: 2))
        #expect(reports.map(\.event.pressed) == [true, true, false, true, false, true, true, true])
        #expect(batch.cancelAll() == steps.cancelAll())
    }

    @Test
    func viewportCrossingsAndCancellationAffectOnlyTheirContact() throws {
        let geometry = try geometry()
        var contacts = GuestTouchContacts<Int>()
        _ = contacts.begin(1, at: CGPoint(x: 80, y: 50), geometry: geometry)
        _ = contacts.begin(2, at: CGPoint(x: 120, y: 50), geometry: geometry)
        let crossing = contacts.move(
            1,
            through: [CGPoint(x: 160, y: 50), CGPoint(x: 80, y: 50)],
            geometry: geometry
        )
        #expect(crossing.map(\.event.pressed) == [false, true, true])
        #expect(Set(crossing.map(\.slot)).count == 1)
        // Cancellation ends the contact at the last delivered point, even if
        // the display geometry has disappeared; it synthesizes no new motion.
        let cancelled = contacts.cancel(1)
        #expect(cancelled.map(\.event) == [
            GuestTouchEvent(x: 300, y: 500, pressed: false, cancelled: true)
        ])
        #expect(contacts.cancel(1).isEmpty)
        let ended = contacts.end(
            2, at: CGPoint(x: 130, y: 50), geometry: nil
        )
        #expect(ended.map(\.event) == [
            GuestTouchEvent(x: 700, y: 500, pressed: false)
        ])
        #expect(contacts.cancelAll().isEmpty)
    }

    @Test
    func aLiftInTheTurnOfTheLastReportReleasesWhereTheContactWasLastReported() throws {
        let geometry = try geometry()
        var now = 10.0
        var contacts = GuestTouchContacts<Int>(clock: { now })
        let down = try #require(contacts.sent(contacts.begin(
            1, at: CGPoint(x: 100, y: 50), geometry: geometry
        )).first)
        now += 1.0 / 60
        #expect(contacts.sent(contacts.move(
            1, through: [CGPoint(x: 100, y: 40)], geometry: geometry
        )).map(\.event) == [GuestTouchEvent(x: 500, y: 400, pressed: true)])
        now += 0.0001
        // The thumb's roll at the lift is not sent a tenth of a millisecond
        // after the move.
        #expect(contacts.end(
            1, at: CGPoint(x: 100, y: 38), geometry: geometry
        ) == [GuestTouchContactEvent(
            slot: down.slot,
            event: GuestTouchEvent(x: 500, y: 400, pressed: false)
        )])
    }

    @Test
    func aLiftAFrameAfterTheLastReportMovesToItsPointFirst() throws {
        let geometry = try geometry()
        var now = 10.0
        var contacts = GuestTouchContacts<Int>(clock: { now })
        _ = contacts.sent(contacts.begin(
            1, at: CGPoint(x: 100, y: 50), geometry: geometry))
        now += 1.0 / 60
        _ = contacts.sent(contacts.move(
            1, through: [CGPoint(x: 100, y: 40)], geometry: geometry))
        now += 1.0 / 60
        #expect(contacts.end(
            1, at: CGPoint(x: 100, y: 38), geometry: geometry
        ).map(\.event) == [
            GuestTouchEvent(x: 500, y: 380, pressed: true),
            GuestTouchEvent(x: 500, y: 380, pressed: false),
        ])
    }

    @Test
    func aLiftRightAfterASlowHandOverReleasesWhereTheContactWasLastReported() throws {
        let geometry = try geometry()
        var now = 10.0
        var contacts = GuestTouchContacts<Int>(clock: { now })
        let down = try #require(contacts.sent(contacts.begin(
            1, at: CGPoint(x: 100, y: 50), geometry: geometry
        )).first)
        now += 1.0 / 60
        let batch = contacts.move(
            1, through: [CGPoint(x: 100, y: 40)], geometry: geometry)
        #expect(batch.map(\.event) == [GuestTouchEvent(x: 500, y: 400, pressed: true)])
        // The runtime's call stalls on its lock before the report goes out;
        // the guest stamps the report as it arrives, not as it was built.
        now += 0.006
        contacts.didSend(batch)
        now += 0.0001
        #expect(contacts.end(
            1, at: CGPoint(x: 100, y: 38), geometry: geometry
        ) == [GuestTouchContactEvent(
            slot: down.slot,
            event: GuestTouchEvent(x: 500, y: 400, pressed: false)
        )])
    }

    @Test
    func anotherContactsReportCountsForTheLiftSpacing() throws {
        let geometry = try geometry()
        var now = 10.0
        var contacts = GuestTouchContacts<Int>(clock: { now })
        _ = contacts.sent(contacts.begin(
            1, at: CGPoint(x: 80, y: 50), geometry: geometry))
        _ = contacts.sent(contacts.begin(
            2, at: CGPoint(x: 120, y: 50), geometry: geometry))
        now += 1.0
        _ = contacts.sent(contacts.move(
            2, through: [CGPoint(x: 130, y: 50)], geometry: geometry))
        now += 0.0001
        // The guest samples the resting finger at the other's report too.
        #expect(contacts.end(
            1, at: CGPoint(x: 82, y: 50), geometry: geometry
        ).map(\.event) == [GuestTouchEvent(x: 300, y: 500, pressed: false)])
    }

    @Test
    func theLiftMovesToItsPointFirstOnlyWhenTheLastReportIsFourMillisecondsOld() throws {
        let geometry = try geometry()
        // The clock starts at zero so that the interval is exact. The
        // spacing is written out here, not read from the implementation.
        let spacing = 0.004
        for (interval, moves) in [
            (spacing.nextDown, false), (spacing, true), (spacing.nextUp, true),
        ] {
            var now = 0.0
            var contacts = GuestTouchContacts<Int>(clock: { now })
            _ = contacts.sent(contacts.begin(
                1, at: CGPoint(x: 100, y: 50), geometry: geometry))
            _ = contacts.sent(contacts.move(
                1, through: [CGPoint(x: 100, y: 40)], geometry: geometry))
            now = interval
            let lift = contacts.end(
                1, at: CGPoint(x: 100, y: 38), geometry: geometry
            ).map(\.event)
            #expect(lift == (moves
                ? [
                    GuestTouchEvent(x: 500, y: 380, pressed: true),
                    GuestTouchEvent(x: 500, y: 380, pressed: false),
                ]
                : [GuestTouchEvent(x: 500, y: 400, pressed: false)]),
                "a lift \(interval) s after the last report")
        }
    }

    @Test
    func aLiftWithoutGeometryReleasesWhereTheContactWasLastReported() throws {
        let geometry = try geometry()
        var now = 10.0
        var contacts = GuestTouchContacts<Int>(clock: { now })
        let down = try #require(contacts.sent(contacts.begin(
            1, at: CGPoint(x: 100, y: 50), geometry: geometry
        )).first)
        now += 1.0 / 60
        _ = contacts.sent(contacts.move(
            1, through: [CGPoint(x: 100, y: 40)], geometry: geometry))
        now += 1.0 / 60
        // A frame after the last report the lift's point would go out, but
        // with no display to map it to there is only the release.
        #expect(contacts.end(
            1, at: CGPoint(x: 100, y: 38), geometry: nil
        ) == [GuestTouchContactEvent(
            slot: down.slot,
            event: GuestTouchEvent(x: 500, y: 400, pressed: false)
        )])
        // The guest has nothing to release for a contact that never reached it.
        #expect(contacts.begin(
            2, at: CGPoint(x: 100, y: 50), geometry: nil
        ).isEmpty)
        #expect(contacts.end(
            2, at: CGPoint(x: 100, y: 50), geometry: nil
        ).isEmpty)
    }

    @Test
    func aContactThatSendsNothingLeavesTheLiftSpacingAsItWas() throws {
        let geometry = try geometry()
        var now = 10.0
        var contacts = GuestTouchContacts<Int>(clock: { now })
        _ = contacts.sent(contacts.begin(
            1, at: CGPoint(x: 100, y: 50), geometry: geometry))
        // A finger beside the display, which is not the guest's, begins and
        // ends.
        now += 0.003
        #expect(contacts.sent(contacts.begin(
            2, at: CGPoint(x: 10, y: 50), geometry: geometry
        )).isEmpty)
        now += 0.0005
        #expect(contacts.sent(contacts.end(
            2, at: CGPoint(x: 10, y: 50), geometry: geometry
        )).isEmpty)
        // Five milliseconds after the guest's last report.
        now += 0.0015
        #expect(contacts.end(
            1, at: CGPoint(x: 100, y: 48), geometry: geometry
        ).map(\.event) == [
            GuestTouchEvent(x: 500, y: 480, pressed: true),
            GuestTouchEvent(x: 500, y: 480, pressed: false),
        ])
    }

    @Test
    func aBeginningCountsForTheLiftSpacing() throws {
        let geometry = try geometry()
        var now = 10.0
        var contacts = GuestTouchContacts<Int>(clock: { now })
        _ = contacts.sent(contacts.begin(
            1, at: CGPoint(x: 80, y: 50), geometry: geometry))
        now += 1.0
        _ = contacts.sent(contacts.begin(
            2, at: CGPoint(x: 120, y: 50), geometry: geometry))
        now += 0.0001
        #expect(contacts.end(
            1, at: CGPoint(x: 82, y: 50), geometry: geometry
        ).map(\.event) == [GuestTouchEvent(x: 300, y: 500, pressed: false)])
    }

    @Test
    func aCancellationCountsForTheLiftSpacing() throws {
        let geometry = try geometry()
        var now = 10.0
        var contacts = GuestTouchContacts<Int>(clock: { now })
        _ = contacts.sent(contacts.begin(
            1, at: CGPoint(x: 80, y: 50), geometry: geometry))
        _ = contacts.sent(contacts.begin(
            2, at: CGPoint(x: 120, y: 50), geometry: geometry))
        now += 1.0
        #expect(contacts.sent(contacts.cancel(2)).count == 1)
        now += 0.0001
        #expect(contacts.end(
            1, at: CGPoint(x: 82, y: 50), geometry: geometry
        ).map(\.event) == [GuestTouchEvent(x: 300, y: 500, pressed: false)])
    }

    /// What UIKit would hand the display: a contact at a point of the view.
    private final class Finger: UITouch {
        var point = CGPoint.zero
        override func location(in view: UIView?) -> CGPoint { point }
    }

    @Test
    func theViewTellsTheContactsWhenItHasSentAReport() {
        // A view of 200 x 100 points that draws a square display, 100 points
        // wide, in the middle.
        let view = GuestMetalView(
            frame: CGRect(x: 0, y: 0, width: 200, height: 100), device: nil)
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: 200, height: 100)
        view.setGuestDisplay(width: 100, height: 100)
        var sent: [Bool] = []
        view.contactDidChange = { _, pressed in sent.append(pressed) }
        let finger = Finger()
        // The lift follows the move by microseconds; a host that stalls the
        // test for 4 ms between two calls sends the lift's point, so a few
        // tries. A view that never told the contacts would send it every time.
        var releasedWhereItWas = false
        for _ in 0..<20 where !releasedWhereItWas {
            sent.removeAll()
            finger.point = CGPoint(x: 100, y: 50)
            view.touchesBegan([finger], with: nil)
            finger.point = CGPoint(x: 100, y: 40)
            view.touchesMoved([finger], with: nil)
            view.touchesEnded([finger], with: nil)
            releasedWhereItWas = sent == [true, true, false]
        }
        #expect(releasedWhereItWas, "the last attempt sent \(sent)")
    }

    @Test
    func contactLimitDoesNotAdoptAnIgnoredHeldFinger() throws {
        let geometry = try geometry()
        var contacts = GuestTouchContacts<Int>()
        for id in 0..<10 {
            #expect(contacts.begin(
                id, at: CGPoint(x: 100, y: 50), geometry: geometry
            ).count == 1)
        }
        #expect(contacts.begin(
            10, at: CGPoint(x: 100, y: 50), geometry: geometry
        ).isEmpty)
        _ = contacts.cancel(0)
        #expect(contacts.move(
            10, through: [CGPoint(x: 110, y: 50)], geometry: geometry
        ).isEmpty)
        #expect(contacts.end(
            10, at: CGPoint(x: 110, y: 50), geometry: geometry
        ).isEmpty)
        #expect(contacts.begin(
            11, at: CGPoint(x: 100, y: 50), geometry: geometry
        ).count == 1)
        let cancels = contacts.cancelAll()
        #expect(cancels.count == 10)
        #expect(Set(cancels.map(\.slot)).count == 10)
        #expect(cancels.allSatisfy { !$0.event.pressed && $0.event.cancelled })
    }
}

extension GuestTouchContacts {
    /// A batch as the view handles it: it goes out, and the contacts are told.
    fileprivate mutating func sent(
        _ events: [GuestTouchContactEvent]
    ) -> [GuestTouchContactEvent] {
        didSend(events)
        return events
    }
}
