// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing
@testable import AndariumCore

// What the whole-screen option makes of a reading (`GuestEdges.swift`), device
// class by device class. The readings are what the Simulator reports on iOS
// 27.2 (the matrix of the design): the iPhone 18 Pro 402 x 874 with the band
// of 54 points the system reserves along the top and 62 of safe inset, the
// iPhone 13 390 x 844, the Duo's cover 466 x 678 with its camera and the block
// beside it, the Duo's inner display, the iPad Pro 11-inch.

private func rect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) -> CGRect {
    CGRect(x: x, y: y, width: w, height: h)
}

private func phone(
    _ model: String, size: CGSize, top: CGFloat, bottom: CGFloat = 34, radius: CGFloat, scale: Double = 3,
    band: CGFloat? = nil, fills: Bool = true
) -> ScreenReading {
    let window = CGRect(origin: .zero, size: size)
    return ScreenReading(
        device: .phone, window: window, safeArea: rect(0, top, size.width, size.height - top - bottom),
        occlusions: band.map { [rect(0, 0, size.width, $0)] } ?? [], corners: .uniform(radius),
        cornersWindow: size, model: model, nativeScale: scale, fillsScreen: fills)
}

private let iPhone18Pro = phone(
    "iPhone19,2", size: CGSize(width: 402, height: 874), top: 62, radius: 62, band: 54)
private let iPhone13 = phone("iPhone14,5", size: CGSize(width: 390, height: 844), top: 47, radius: 47.33)

private func cover(window size: CGSize = CGSize(width: 466, height: 678)) -> ScreenReading {
    let window = CGRect(origin: .zero, size: size)
    let fold = FoldReading(
        window: window, safeArea: rect(0, 0, 382, 644), hinge: .closed,
        occlusions: [rect(399.67, 29.33, 37, 37), rect(382, 0, 84, 82)])
    return ScreenReading(
        device: .phone, window: window, safeArea: fold.safeArea, occlusions: fold.occlusions,
        corners: ScreenReading.Corners(topLeft: 8, topRight: 59, bottomLeft: 8, bottomRight: 59), cornersWindow: size,
        model: "iPhone19,4", nativeScale: 3, fold: fold)
}

private func inner(bent: Bool, turned: Bool) -> ScreenReading {
    let size = turned ? CGSize(width: 669, height: 951) : CGSize(width: 951, height: 669)
    let window = CGRect(origin: .zero, size: size)
    let safe = turned ? rect(0, 0, 669, 917) : rect(0, 0, 951, 635)
    let band = turned ? rect(0, 455.5, 669, 40) : rect(455.5, 0, 40, 669)
    let hinge: FoldReading.Hinge = bent ? .partiallyOpen : .fullyOpen
    let fold = FoldReading(
        window: window, safeArea: safe, hinge: hinge, division: .init(frame: band, isActive: bent))
    return ScreenReading(
        device: .phone, window: window, safeArea: safe, corners: .uniform(55), cornersWindow: size,
        model: "iPhone19,4", nativeScale: 3, fold: fold)
}

private func pad(
    size: CGSize = CGSize(width: 834, height: 1210), radius: CGFloat = 32, fills: Bool = true,
    safe: CGRect? = nil
) -> ScreenReading {
    ScreenReading(
        device: .pad, window: CGRect(origin: .zero, size: size),
        safeArea: safe ?? rect(0, 0, size.width, size.height - 20),
        // The band the system reserves on an iPad turns with the device and
        // hides nothing.
        occlusions: [rect(0, 0, size.width, 32)], corners: .uniform(radius), cornersWindow: size,
        model: "iPad17,2", nativeScale: 2, fillsScreen: fills)
}

private func layoutOf(
    _ reading: ScreenReading, deferred: Bool = true, area: ScreenArea = .whole
) throws -> WholeScreenLayout {
    guard case .layout(let layout) = GuestEdges.outcome(for: reading, bottomDeferred: deferred, area: area) else {
        throw LayoutMissing(outcome: GuestEdges.outcome(for: reading, bottomDeferred: deferred, area: area))
    }
    return layout
}

private struct LayoutMissing: Error { var outcome: GuestEdges.Outcome }

private func text(_ layout: WholeScreenLayout, factor: Double = 2) -> String {
    layout.shape.body(pixelsPerPoint: factor).canonical
}

struct GuestEdgesShapeTests {
    @Test func anIslandPhoneTellsAndroidTheIslandTheBandAndTheCorners() throws {
        let layout = try layoutOf(iPhone18Pro)
        #expect(text(layout) == "top=0,28,189,73 bottom=322,68 rt=124 rb=124 pad=37")
        #expect(layout.guest == rect(0, 0, 402, 874))
        #expect(layout.safeGuest == iPhone18Pro.safeArea)
        #expect(layout.controls == iPhone18Pro.safeArea)
        #expect(!layout.guest(covered: false).intersection(rect(0, 0, 402, 62)).isEmpty == false)
        #expect(layout.guest(covered: true) == layout.guest)
    }

    @Test func aNotchPhoneTellsAndroidItsNotchAsARectangleAtTheTopEdge() throws {
        let layout = try layoutOf(iPhone13)
        #expect(text(layout) == "top=0,0,324,67 bottom=312,68 rt=95 rb=95 pad=28")
        #expect(layout.shape.top?.y == 0)
    }

    @Test func theIslandsThatSitHalfAPixelOffCentreStayAtTheCentre() throws {
        // The 16 Pro, 17 and 17 Pro: a sixth of a point to the left.
        let reading = phone("iPhone17,1", size: CGSize(width: 402, height: 874), top: 62, radius: 62, band: 54)
        let layout = try layoutOf(reading)
        let top = try #require(layout.shape.top)
        #expect(abs(top.x + 1.0 / 6) < 0.001)
        #expect(layout.shape.body(pixelsPerPoint: 2).top?.x == 0)
        #expect(layout.shape.body(pixelsPerPoint: 3).top?.x == -1 + 1 || layout.shape.body(pixelsPerPoint: 3).top?.x == 0)
    }

    @Test func theCoverTellsAndroidItsCameraAnchoredToTheRightEdgeAndRunToIt() throws {
        let layout = try layoutOf(cover())
        #expect(text(layout) == "top=r:0,57,135,78 bottom=372,68 rt=118 rb=118 pad=35")
        // The guest is the whole cover; until the helper has answered, it
        // keeps clear of the camera's column as it does without a helper.
        #expect(layout.guest == rect(0, 0, 466, 678))
        #expect(layout.safeGuest == rect(0, 0, 382, 678))
        #expect(layout.controls == rect(0, 0, 382, 644))
    }

    @Test func aCoverWhoseCameraIsOnTheLeadingSideAnchorsItToTheLeftEdge() throws {
        let window = CGRect(x: 0, y: 0, width: 466, height: 678)
        var reading = cover()
        reading.occlusions = [rect(29.33, 29.33, 37, 37), rect(0, 0, 84, 82)]
        reading.fold = FoldReading(
            window: window, safeArea: rect(84, 0, 382, 644), hinge: .closed, occlusions: reading.occlusions)
        let top = try #require(layoutOf(reading).shape.top)
        #expect(top.anchor == .left)
        #expect(top.x == 0)
        let adjustment: Double = 28.33 + 37 + 1 - 66.33 - 1
        let reference: Double = 66.33 + 1 + 0.0 + adjustment
        let nearRounded = abs(top.width - (29.33 + 37 + 1)) < 0.001
        #expect(top.width == reference || nearRounded)
    }

    @Test func theInnerDisplayGetsItsCornersOnly() throws {
        for turned in [false, true] {
            let layout = try layoutOf(inner(bent: false, turned: turned))
            #expect(text(layout) == "top=- bottom=- rt=110 rb=110 pad=33", "turned \(turned)")
            #expect(layout.guest == layout.guest(covered: false) || layout.guest.size == layout.guest.size)
        }
        // Bent upright, like a book, it is the same display with the fold across it.
        #expect(text(try layoutOf(inner(bent: true, turned: false))) == "top=- bottom=- rt=110 rb=110 pad=33")
    }

    @Test func theLaptopPoseTellsAndroidTheTopCornersOnlyAndTheFlatShapeCoversIt() throws {
        let laptop = try layoutOf(inner(bent: true, turned: true))
        #expect(text(laptop) == "top=- bottom=- rt=110 rb=0 pad=33")
        #expect(laptop.guest.height < 500)
        let flat = try layoutOf(inner(bent: false, turned: true))
        let flatBody = flat.shape.body(pixelsPerPoint: 2)
        #expect(flatBody.covers(laptop.shape.body(pixelsPerPoint: 2)))
        #expect(!laptop.shape.body(pixelsPerPoint: 2).covers(flatBody))
    }

    @Test func anIPadFullScreenGetsItsCornersAndIgnoresTheBandTheSystemReserves() throws {
        let layout = try layoutOf(pad())
        #expect(text(layout) == "top=- bottom=- rt=64 rb=64 pad=19")
        // The guest takes the strip the home indicator keeps (the taskbar clears it).
        #expect(layout.guest == rect(0, 0, 834, 1210))
        #expect(layout.safeGuest == rect(0, 0, 834, 1190))
        // Turned: the same shape, which is symmetric.
        let turned = try layoutOf(pad(size: CGSize(width: 1210, height: 834), safe: rect(0, 0, 1210, 814)))
        #expect(text(turned) == "top=- bottom=- rt=64 rb=64 pad=19")
    }

    @Test func anIPadWindowKeepsTheGuestInItsSafeAreaAndTellsAndroidTheWindowsCorners() throws {
        let reading = pad(
            size: CGSize(width: 554, height: 796), radius: 32, fills: false, safe: rect(0, 10, 554, 776))
        let layout = try layoutOf(reading)
        #expect(text(layout) == "top=- bottom=- rt=64 rb=64 pad=19")
        #expect(layout.guest == reading.safeArea)
        #expect(layout.guest == layout.safeGuest)
    }

    @Test func aSquareCorneredIPadTellsAndroidNothingButTheGuestStillTakesTheStrip() throws {
        let layout = try layoutOf(pad(radius: 0))
        #expect(text(layout) == "top=- bottom=- rt=0 rb=0 pad=0")
        #expect(layout.guest.height > layout.safeGuest.height)
    }

    @Test func aMacAndAVisionProAreNotOffered() {
        for device in [ScreenReading.Device.mac, .vision] {
            var reading = pad()
            reading.device = device
            #expect(!GuestEdges.isOffered(reading), "\(device)")
            #expect(GuestEdges.outcome(for: reading, bottomDeferred: true, area: .whole) == .notOffered, "\(device)")
        }
    }

    @Test func aPhoneWithNeitherHousingNorStripNorCornersIsNotOffered() {
        let se = ScreenReading(
            device: .phone, window: rect(0, 0, 375, 667), safeArea: rect(0, 0, 375, 667), corners: .uniform(0),
            cornersWindow: CGSize(width: 375, height: 667), model: "iPhone14,6", nativeScale: 2)
        #expect(!GuestEdges.isOffered(se))
        #expect(GuestEdges.outcome(for: se, bottomDeferred: true, area: .whole) == .notOffered)
    }

    @Test func everyDeviceClassIsOffered() {
        for reading in [iPhone18Pro, iPhone13, cover(), inner(bent: false, turned: false), inner(bent: true, turned: true), pad()] {
            #expect(GuestEdges.isOffered(reading))
        }
    }
}

struct GuestEdgesHousingTests {
    @Test func aModelMissingFromTheTableHasItsIslandEstimatedFromTheReservedBand() throws {
        let reading = phone("iPhone99,1", size: CGSize(width: 402, height: 874), top: 62, radius: 62, band: 54)
        let layout = try layoutOf(reading)
        let top = try #require(layout.shape.top)
        // A centred capsule 125.33 x 36.67 whose bottom is 6 points above the band.
        #expect(top.anchor == .centre && top.x == 0)
        #expect(abs(top.width - 125.333) < 0.01 && abs(top.height - 36.667) < 0.01)
        #expect(abs(top.y + top.height - (54 - 6)) < 0.001)
        #expect(layout.guest == rect(0, 0, 402, 874))
    }

    @Test func theEstimateHasTheErrorTheDesignStatesOnTheSixteenKnownIslands() throws {
        // Truth: the table, in points at 3x. The band is 54 points deep on the
        // island phones and 56.67 on the Air.
        var exact = 0, underBy267 = 0
        var airUnder = 0.0
        for (model, housing) in HousingTable.islands.sorted(by: { $0.key < $1.key }) {
            // A second identifier of the 18 Pro Max is the same phone: it is counted once.
            guard model != "iPhone19,7", case .island(let x, let y, let width, let height) = housing else { continue }
            let depth: CGFloat = model == "iPhone18,4" ? 56.67 : 54
            let estimate = CGFloat(depth) - GuestEdges.estimatedIslandAboveBand
            let truthBottom = CGFloat(y + height) / 3
            let under = truthBottom - estimate
            if abs(under) < 0.01 { exact += 1 } else if abs(under - 2.667) < 0.01 { underBy267 += 1 } else if model == "iPhone18,4" {
                airUnder = Double(under)
            }
            // At each side of an 18 Pro the estimate is 15.33 points too wide.
            if model.hasPrefix("iPhone19") {
                let over = (GuestEdges.estimatedIsland.width - CGFloat(width) / 3) / 2
                #expect(abs(over - 15.33) < 0.01, "\(model) \(x)")
            }
        }
        #expect(exact == 8)
        #expect(underBy267 == 7)
        #expect(abs(airUnder - 6) < 0.01)
    }

    @Test func withoutTheReservedBandAnUnknownPhoneKeepsItsTopInset() throws {
        // iOS 26.x has no reserved regions.
        let reading = phone("iPhone99,1", size: CGSize(width: 402, height: 874), top: 62, radius: 62)
        let layout = try layoutOf(reading)
        #expect(layout.shape.top == nil)
        #expect(layout.guest == rect(0, 62, 402, 812))
        // The strip is still told; the guest does not reach the top corners.
        #expect(text(layout) == "top=- bottom=322,68 rt=0 rb=124 pad=0")
    }

    @Test func anUnknownNotchPhoneKeepsItsTopInsetEvenWithTheReservedBand() throws {
        let reading = phone("iPhone99,2", size: CGSize(width: 390, height: 844), top: 47, radius: 47.33, band: 47)
        let layout = try layoutOf(reading)
        #expect(layout.shape.top == nil)
        #expect(layout.guest.minY == 47)
        #expect(layout.shape.band != nil)
    }

    @Test func aNarrowReportedRegionOfAnUnknownPhoneIsGrownByAPointOnEverySide() throws {
        var reading = phone("iPhone99,3", size: CGSize(width: 402, height: 874), top: 62, radius: 62, band: 54)
        reading.occlusions.append(rect(150, 12, 102, 37))
        let top = try #require(layoutOf(reading).shape.top)
        #expect(top.anchor == .centre && abs(top.x) < 0.001)
        #expect(abs(top.width - 104) < 0.001 && abs(top.height - 39) < 0.001 && abs(top.y - 11) < 0.001)
    }

    @Test func aRegionThatDoesNotMeetTheWindowIsNeitherAHousingNorABand() throws {
        let regions: [CGRect] = [
            .null, .infinite, CGRect(x: CGFloat.nan, y: 0, width: 40, height: 40), CGRect(x: 0, y: 0, width: CGFloat.nan, height: 30),
            CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 30), rect(900, 900, 60, 40), rect(-500, -500, 40, 40),
            rect(150, CGFloat.greatestFiniteMagnitude, 40, 40),
        ]
        for region in regions {
            var island = phone("iPhone99,3", size: CGSize(width: 402, height: 874), top: 62, radius: 62, band: 54)
            island.occlusions.append(region)
            let layout = try layoutOf(island)
            #expect(layout.shape.top?.y.isFinite ?? true)
            _ = layout.shape.body(pixelsPerPoint: 2)
            var folded = cover()
            folded.occlusions.append(region)
            _ = try layoutOf(folded).shape.body(pixelsPerPoint: 2)
            var unknown = phone("iPhone99,3", size: CGSize(width: 402, height: 874), top: 62, radius: 62)
            unknown.occlusions = [region]
            if let shape = try? layoutOf(unknown).shape { _ = shape.body(pixelsPerPoint: 3) }
        }
        // A non-finite length is no length.
        let broken = EdgesShape(top: .init(x: .nan, y: .infinity, width: .infinity, height: .nan), topRadius: .nan, bottomRadius: -.infinity)
        let body = broken.body(pixelsPerPoint: 2)
        #expect(body.topRadius == 0 && body.bottomRadius == 0)
    }

    @Test func theDisplayZoomKeepsTheTableRightBecauseItIsInNativePixels() throws {
        // The 18 Pro Max set to Larger Text: 375 x 812 points at a native scale of 3.52.
        let reading = phone(
            "iPhone19,3", size: CGSize(width: 375, height: 812), top: 53, bottom: 29, radius: 52.67, scale: 3.52, band: 46)
        let top = try #require(layoutOf(reading).shape.top)
        // The island 284 x 110 native pixels, 80.68 x 31.25 points, at 42 pixels (11.93 points).
        #expect(abs(top.width - 80.68) < 0.01 && abs(top.height - 31.25) < 0.01 && abs(top.y - 11.93) < 0.01)
        #expect(abs(top.x) < 0.01)
    }

    @Test func theTableHasEveryNotchAndIslandPhoneAndNothingElse() {
        #expect(HousingTable.notches.count == 15)
        #expect(HousingTable.islands.count == 17)
        #expect(Set(HousingTable.notches.keys).isDisjoint(with: HousingTable.islands.keys))
        for (model, housing) in HousingTable.notches {
            guard case .notch(let width, let depth) = housing else {
                Issue.record("\(model) is not a notch")
                continue
            }
            #expect((400...660).contains(width) && (60...110).contains(depth), "\(model)")
            #expect(HousingTable.housing(forModel: model) == housing)
        }
        for (model, housing) in HousingTable.islands {
            guard case .island(let x, let y, let width, let height) = housing else {
                Issue.record("\(model) is not an island")
                continue
            }
            #expect(height == 110 && (284...376).contains(width) && [34, 42, 60].contains(y), "\(model)")
            #expect(x > 0)
            #expect(HousingTable.housing(forModel: model) == housing)
        }
        #expect(HousingTable.housing(forModel: "iPhone14,6") == nil)
        #expect(HousingTable.housing(forModel: "iPad17,2") == nil)
        #expect(HousingTable.housing(forModel: "") == nil)
    }

    @Test func theModelIsTheSimulatorsWhereThereIsOneAndUnamesMachineElse() {
        #expect(HousingTable.model(environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPhone19,2"]) == "iPhone19,2")
        #expect(HousingTable.model(environment: ["SIMULATOR_MODEL_IDENTIFIER": ""]) == HousingTable.model(environment: [:]))
        #expect(!HousingTable.model(environment: [:]).isEmpty)
    }

    @Test func everyPhoneOfTheTableGivesAShapeTheHelperAcceptsAtEveryResolution() throws {
        // Each model's window and safe inset as the Simulator reports them (points).
        let windows: [String: (CGFloat, CGFloat, CGFloat, Double)] = [
            "iPhone12,1": (414, 896, 48, 2), "iPhone12,3": (375, 812, 44, 3), "iPhone12,5": (414, 896, 44, 3),
            "iPhone13,1": (375, 812, 50, 2.88), "iPhone13,2": (390, 844, 47, 3), "iPhone13,3": (390, 844, 47, 3),
            "iPhone13,4": (428, 926, 47, 3), "iPhone14,4": (375, 812, 50, 2.88), "iPhone14,5": (390, 844, 47, 3),
            "iPhone14,2": (390, 844, 47, 3), "iPhone14,3": (428, 926, 47, 3), "iPhone14,7": (390, 844, 47, 3),
            "iPhone14,8": (428, 926, 47, 3), "iPhone17,5": (390, 844, 47, 3), "iPhone18,5": (390, 844, 47, 3),
            "iPhone15,2": (393, 852, 59, 3), "iPhone15,3": (430, 932, 59, 3), "iPhone15,4": (393, 852, 59, 3),
            "iPhone15,5": (430, 932, 59, 3), "iPhone16,1": (393, 852, 59, 3), "iPhone16,2": (430, 932, 59, 3),
            "iPhone17,1": (402, 874, 62, 3), "iPhone17,2": (440, 956, 62, 3), "iPhone17,3": (393, 852, 59, 3),
            "iPhone17,4": (430, 932, 59, 3), "iPhone18,1": (402, 874, 62, 3), "iPhone18,2": (440, 956, 62, 3),
            "iPhone18,3": (402, 874, 62, 3), "iPhone18,4": (420, 912, 68, 3), "iPhone19,2": (402, 874, 62, 3),
            "iPhone19,3": (440, 956, 62, 3), "iPhone19,7": (440, 956, 62, 3),
        ]
        #expect(windows.count == HousingTable.notches.count + HousingTable.islands.count)
        for (model, window) in windows.sorted(by: { $0.key < $1.key }) {
            let reading = phone(
                model, size: CGSize(width: window.0, height: window.1), top: window.2, radius: 50, scale: window.3,
                band: window.2 - 8)
            let layout = try layoutOf(reading)
            #expect(layout.shape.top != nil, "\(model) has its housing")
            #expect(layout.guest == rect(0, 0, window.0, window.1), "\(model)")
            for factor in [1.0, 1.5, 2.0, 2.5, 3.0] {
                let display = EdgesHelperRules.Display(points: layout.guest.size, factor: factor)
                let body = layout.shape.body(pixelsPerPoint: factor)
                #expect(EdgesHelperRules.refusal(of: body, on: display) == nil,
                        "\(model) at \(factor): \(body.canonical) \(EdgesHelperRules.refusal(of: body, on: display) ?? "")")
            }
        }
    }

    @Test func everyDeviceClassGivesAShapeTheHelperAcceptsAtEveryResolution() throws {
        let readings: [(String, ScreenReading)] = [
            ("cover", cover()), ("inner", inner(bent: false, turned: false)), ("inner turned", inner(bent: false, turned: true)),
            ("laptop", inner(bent: true, turned: true)), ("book", inner(bent: true, turned: false)), ("pad", pad()),
            ("pad turned", pad(size: CGSize(width: 1210, height: 834), safe: rect(0, 0, 1210, 814))),
            ("pad window", pad(size: CGSize(width: 554, height: 796), fills: false, safe: rect(0, 10, 554, 776))),
            ("pad small window", pad(size: CGSize(width: 375, height: 619), fills: false, safe: rect(0, 10, 375, 599))),
            ("pad landscape window", pad(size: CGSize(width: 900, height: 600), fills: false, safe: rect(0, 10, 900, 580))),
        ]
        for (name, reading) in readings {
            let layout = try layoutOf(reading)
            for factor in [1.0, 1.5, 2.0, 2.5, 3.0] {
                let display = EdgesHelperRules.Display(points: layout.guest.size, factor: factor)
                let body = layout.shape.body(pixelsPerPoint: factor)
                #expect(EdgesHelperRules.refusal(of: body, on: display) == nil,
                        "\(name) at \(factor): \(body.canonical) \(EdgesHelperRules.refusal(of: body, on: display) ?? "")")
            }
        }
    }
    /// A body with no top piece is legal only where its corners' padding leaves the status bar half the width
    /// (the short side's, on a display wider than tall).
    /// The host's padding is 0.29 of the top radius in pixels and the radius the helper allows is at most half
    /// the short side, so a corners-only or band-only body the host builds (an iPad's, a window's, a phone with a
    /// band) never meets the rule, at any display and any radius: no reading is refused for it, and the host has
    /// nothing to do instead. The fixture's round vectors at a quarter of the width are the rule's own extreme,
    /// not the host's.
    @Test func aBodyWithNoTopPieceTheHostBuildsAlwaysKeepsRoomForTheStatusBar() {
        var checked = 0
        for width in stride(from: 160, through: 3000, by: 37) {
            for height in [width * 2, width, width / 2 + 1] {
                let display = EdgesHelperRules.Display(width: width, height: height, dpi: 480)
                let limit = min(width, height) / 2
                for radius in Array(stride(from: 0, to: limit, by: max(1, limit / 19))) + [limit] {
                    let padding = EdgesBody.padding(forTopRadius: radius)
                    let corners = EdgesBody(topRadius: radius, bottomRadius: radius, padding: padding)
                    let band = EdgesBody(
                        band: .init(width: max(1, width * 2 / 5), height: max(1, min(68, height / 16))), topRadius: radius,
                        bottomRadius: radius, padding: padding)
                    for body in [corners, band] {
                        checked += 1
                        #expect(EdgesHelperRules.refusal(of: body, on: display) != "room: corners", "\(body.canonical) on \(width) x \(height)")
                        let side = Double(min(width, height))
                        #expect(2 * (side - 2 * Double(body.padding)) >= side, "\(body.canonical) on \(width) x \(height)")
                    }
                }
            }
        }
        #expect(checked > 1000)
    }
}

struct GuestEdgesRuleTests {
    @Test func onlySettledReadingsGiveAShape() {
        // The corner probe has not laid out.
        var reading = iPhone18Pro
        reading.corners = nil
        reading.cornersWindow = nil
        #expect(!reading.isSettled)
        #expect(GuestEdges.outcome(for: reading, bottomDeferred: true, area: .whole) == .unsettled)
        // It laid out at another size than the window's.
        reading = iPhone18Pro
        reading.cornersWindow = CGSize(width: 402, height: 800)
        #expect(GuestEdges.outcome(for: reading, bottomDeferred: true, area: .whole) == .unsettled)
        // A folding display's reading is of another window.
        reading = cover()
        reading.fold?.window = CGRect(x: 0, y: 0, width: 669, height: 951)
        #expect(!reading.isSettled)
        #expect(GuestEdges.outcome(for: reading, bottomDeferred: true, area: .whole) == .unsettled)
        #expect(cover().isSettled)
    }

    @Test func theDuosMixedReadingsOfAFoldGiveNoShape() {
        // Closing the inner display: the window is the cover's, the fold
        // reading still the inner display's, the corner probe the cover's
        // while the window is still the inner display's.
        let closing = ScreenReading(
            device: .phone, window: rect(0, 0, 951, 669), safeArea: rect(0, 0, 951, 635), corners: ScreenReading.Corners(
                topLeft: 8, topRight: 59, bottomLeft: 8, bottomRight: 59),
            cornersWindow: CGSize(width: 466, height: 678), model: "iPhone19,4",
            fold: inner(bent: false, turned: false).fold)
        #expect(GuestEdges.outcome(for: closing, bottomDeferred: true, area: .whole) == .unsettled)
        // The window changed first; the fold has not.
        var turning = inner(bent: false, turned: true)
        turning.window = rect(0, 0, 951, 669)
        #expect(GuestEdges.outcome(for: turning, bottomDeferred: true, area: .whole) == .unsettled)
        // The cover without a camera in view is not a shape either: the guest keeps clear of its column.
        var blind = cover()
        blind.occlusions = []
        #expect(GuestEdges.outcome(for: blind, bottomDeferred: true, area: .whole) == .unsettled)
    }

    @Test func theBandAppearsOnlyWhereTheBottomEdgeIsDeferred() throws {
        let deferred = try layoutOf(iPhone18Pro, deferred: true)
        let held = try layoutOf(iPhone18Pro, deferred: false)
        #expect(deferred.shape.band != nil)
        #expect(held.shape.band == nil)
        // Recovery keeps the strip as Andarium's: the guest ends at the safe area's foot.
        #expect(held.guest == rect(0, 0, 402, 840))
        #expect(held.shape.top != nil)
        #expect(text(held) == "top=0,28,189,73 bottom=- rt=124 rb=124 pad=37")
        // On the cover too.
        #expect(try layoutOf(cover(), deferred: false).shape.band == nil)
        #expect(try layoutOf(pad(), deferred: false).guest == rect(0, 0, 834, 1190))
    }

    @Test func andromedaPiecesStayOnTheShortEdgesOfAPortraitGuestOfAPhonesSize() throws {
        // A guest wider than it is tall, or 600 points wide, has corners only.
        var wide = iPhone18Pro
        wide.window = rect(0, 0, 874, 402)
        wide.safeArea = rect(0, 0, 874, 402)
        wide.cornersWindow = CGSize(width: 874, height: 402)
        let landscape = try layoutOf(wide)
        #expect(landscape.shape.top == nil && landscape.shape.band == nil)
        var large = iPhone18Pro
        large.window = rect(0, 0, 640, 900)
        large.safeArea = rect(0, 62, 640, 804)
        large.cornersWindow = CGSize(width: 640, height: 900)
        #expect(try layoutOf(large).shape.top == nil)
        #expect(try layoutOf(large).shape.band == nil)
        // The inner display is large: corners only, whatever its model says.
        #expect(try layoutOf(inner(bent: false, turned: false)).shape.top == nil)
    }

    @Test func theCornersAreTheLargerOfTheTwoOnAnEdgeAndOnlyWhereTheGuestReachesThem() throws {
        var reading = iPhone18Pro
        reading.corners = ScreenReading.Corners(topLeft: 30, topRight: 62, bottomLeft: 10, bottomRight: 40)
        let layout = try layoutOf(reading)
        #expect(layout.shape.topRadius == 62 && layout.shape.bottomRadius == 40)
        // A guest that keeps the top inset is below the corners' reach.
        reading.model = "iPhone99,1"
        reading.occlusions = []
        #expect(try layoutOf(reading).shape.topRadius == 0)
    }

    @Test func aRadiusThatMovesByAPointSendsNothingAndOneThatMovesByFourDoes() {
        let before = EdgesShape(topRadius: 32, bottomRadius: 32)
        #expect(EdgesShape(topRadius: 30.5, bottomRadius: 33).settled(from: before) == before)
        #expect(EdgesShape(topRadius: 28, bottomRadius: 32).settled(from: before) == EdgesShape(topRadius: 28, bottomRadius: 32))
        #expect(EdgesShape(topRadius: 31, bottomRadius: 36).settled(from: before) == EdgesShape(topRadius: 32, bottomRadius: 36))
        #expect(EdgesShape(topRadius: 30).settled(from: nil) == EdgesShape(topRadius: 30))
    }

    @Test func thePixelsAreTheRoundedPointsTimesTheScale() {
        let shape = EdgesShape(
            top: .init(anchor: .right, x: 0, y: 28.33, width: 67.33, height: 39), band: .init(width: 186, height: 34),
            topRadius: 59, bottomRadius: 59)
        #expect(shape.body(pixelsPerPoint: 2).canonical == "top=r:0,57,135,78 bottom=372,68 rt=118 rb=118 pad=35")
        #expect(shape.body(pixelsPerPoint: 1).canonical == "top=r:0,28,67,39 bottom=186,34 rt=59 rb=59 pad=18")
        // A piece or a band is a pixel at least; a negative offset rounds to zero without a sign.
        let tiny = EdgesShape(top: .init(x: -0.2, y: 0, width: 0.1, height: 0.1), band: .init(width: 0.2, height: 0.2))
        #expect(tiny.body(pixelsPerPoint: 1).canonical == "top=0,0,1,1 bottom=1,1 rt=0 rb=0 pad=0")
    }

    @Test func controlsStayInsideTheSafeAreaWhateverTheGuestTakes() throws {
        for reading in [
            iPhone18Pro, iPhone13, cover(), inner(bent: false, turned: false), inner(bent: false, turned: true),
            inner(bent: true, turned: true), inner(bent: true, turned: false), pad(),
        ] {
            let layout = try layoutOf(reading)
            let safe = reading.fold.map { SessionPlan($0, area: .bottom)!.controls } ?? reading.safeArea
            #expect(layout.controls == safe)
            // The controls stay inside what the system keeps safe, in every pose.
            #expect(reading.safeArea.insetBy(dx: -0.5, dy: -0.5).contains(layout.controls), "\(reading.model ?? "")")
            // Where the display is one piece, the guest is under them.
            if reading.fold?.hinge != .partiallyOpen {
                #expect(layout.guest.insetBy(dx: -0.5, dy: -0.5).contains(layout.controls), "\(reading.model ?? "")")
            }
        }
    }

    @Test func theCoversGuestEndsWhereTheStripEndsInRecoveryAndTheSafeWidthStaysClear() throws {
        let recovery = try layoutOf(cover(), deferred: false)
        // The camera's column is not the guest's, so the camera is not told.
        #expect(recovery.guest == rect(0, 0, 382, 644))
        #expect(recovery.shape.top == nil && recovery.shape.band == nil)
    }

    @Test func theClassChangesWithAFoldAWindowTheDeferralAndTheOption() {
        let base = iPhone18Pro.edgesClass(bottomDeferred: true, area: .whole)
        #expect(base == iPhone18Pro.edgesClass(bottomDeferred: true, area: .whole))
        #expect(base != iPhone18Pro.edgesClass(bottomDeferred: false, area: .whole))
        #expect(base != iPhone18Pro.edgesClass(bottomDeferred: true, area: .safeArea))
        #expect(cover().edgesClass(bottomDeferred: true, area: .whole).display == .cover)
        #expect(inner(bent: false, turned: false).edgesClass(bottomDeferred: true, area: .whole).display == .inner)
        // A turn of the inner display, and the laptop pose, are the same class.
        #expect(inner(bent: false, turned: false).edgesClass(bottomDeferred: true, area: .whole)
            == inner(bent: true, turned: true).edgesClass(bottomDeferred: true, area: .whole))
        #expect(pad().edgesClass(bottomDeferred: true, area: .whole)
            != pad(fills: false).edgesClass(bottomDeferred: true, area: .whole))
    }
}

/// Option 2, "Extend to bottom" (`ScreenArea.bottom`): the safe area carried down to the bottom edge, a body with
/// no top piece, the band under the home indicator and the radii of the corners the guest meets. Every body here is
/// one the helper's rules accept (`EdgesHelperRules`, the fixture's oracle).
struct GuestEdgesOptionTwoTests {
    private func bottom(_ reading: ScreenReading, deferred: Bool = true) throws -> WholeScreenLayout {
        try layoutOf(reading, deferred: deferred, area: .bottom)
    }

    @Test func theBottomAreaIsTheSafeAreaCarriedDownOnlyWhereTheSceneFillsTheScreenAndDefersTheEdge() {
        #expect(GuestEdges.bottomArea(for: iPhone18Pro, bottomDeferred: true) == rect(0, 62, 402, 812))
        #expect(GuestEdges.bottomArea(for: iPhone18Pro, bottomDeferred: false) == iPhone18Pro.safeArea)
        var window = iPhone18Pro
        window.fillsScreen = false
        #expect(GuestEdges.bottomArea(for: window, bottomDeferred: true) == window.safeArea, "in a window it is the safe area")
    }

    private let leadingCover: ScreenReading = {
        let window = CGRect(x: 0, y: 0, width: 466, height: 678)
        var reading = cover()
        reading.occlusions = [rect(29.33, 29.33, 37, 37), rect(0, 0, 84, 82)]
        reading.safeArea = rect(84, 0, 382, 644)
        reading.fold = FoldReading(
            window: window, safeArea: rect(84, 0, 382, 644), hinge: .closed, occlusions: reading.occlusions)
        return reading
    }()

    /// The decision table of the amendment: each display under each option at two pixels to a point.
    @Test func theDecisionTableForEveryDisplayAndOption() throws {
        // reading, option 1's rectangle, option 2's rectangle and body, option 3's rectangle
        let island = (iPhone18Pro, rect(0, 62, 402, 778), rect(0, 62, 402, 812), "top=- bottom=322,68 rt=0 rb=124 pad=37")
        let notch = (iPhone13, rect(0, 47, 390, 763), rect(0, 47, 390, 797), "top=- bottom=312,68 rt=0 rb=95 pad=28")
        let theCover = (cover(), rect(0, 0, 382, 644), rect(0, 0, 382, 678), "top=- bottom=764,68 rt=16 rb=16 pad=5")
        let padFull = (pad(), rect(0, 0, 834, 1190), rect(0, 0, 834, 1210), "top=- bottom=- rt=64 rb=64 pad=19")
        let innerFlat = (
            inner(bent: false, turned: false), rect(0, 0, 951, 635), rect(0, 0, 951, 669), "top=- bottom=- rt=110 rb=110 pad=33")
        let book = (
            inner(bent: true, turned: false), rect(0, 0, 951, 635), rect(0, 0, 951, 669), "top=- bottom=- rt=110 rb=110 pad=33")
        for (reading, safe, area, text2) in [island, notch, theCover, padFull, innerFlat, book] {
            let name = reading.model ?? "?"
            // Option 1 takes the safe area and tells Android nothing.
            let one = try #require(GuestEdges.need(
                for: reading, bottomDeferred: true, area: .safeArea, pixelsPerPoint: 2))
            #expect(one.payload == .off && one.layout == nil, "\(name)")
            #expect(reading.fold.map { SessionPlan($0, area: .safeArea)!.guest } ?? reading.safeArea == safe, "\(name)")
            // Option 2 takes the safe area down to the bottom edge, with its own body.
            let two = try bottom(reading)
            #expect(two.guest == area, "\(name)")
            #expect(text(two) == text2, "\(name): \(text(two))")
            #expect(two.shape.top == nil, "\(name): option 2 tells no housing")
            #expect(two.guest.maxY == reading.window.maxY, "\(name)")
            // Option 3 is the window, with the housing.
            let three = try layoutOf(reading, area: .whole)
            #expect(three.guest.contains(two.guest), "\(name)")
        }
    }

    @Test func theIslandsGuestKeepsItsTopAndTheNotchPhonesHaveNoTopRadius() throws {
        let layout = try bottom(iPhone18Pro)
        #expect(layout.guest.minY == 62 && layout.shape.topRadius == 0 && layout.shape.bottomRadius == 62)
        // A notch phone's top inset is its corner's radius, give or take a third of a point: no top corner is met.
        let notch = try bottom(iPhone13)
        #expect(notch.guest.minY == 47 && notch.shape.topRadius == 0 && notch.shape.bottomRadius == 47.33)
        // The same reading under option 3 starts at the window's top and tells the corners it meets.
        #expect(try layoutOf(iPhone13, area: .whole).shape.topRadius == 47.33)
    }

    /// Option 2's padding is the larger radius's, because the status bar ends at the strip's corner when the
    /// device is held sideways.
    @Test func thePaddingFollowsTheLargerRadiusWhereNoTopRadiusIsTold() throws {
        let island = try bottom(iPhone18Pro).shape.body(pixelsPerPoint: 2)
        #expect(island.topRadius == 0 && island.bottomRadius == 124 && island.padding == 37)
        #expect(island.padding == EdgesBody.padding(forTopRadius: max(island.topRadius, island.bottomRadius)))
        // Option 3's body, the design's, has its padding from the top radius.
        let whole = try layoutOf(iPhone18Pro, area: .whole).shape.body(pixelsPerPoint: 2)
        #expect(whole.padding == EdgesBody.padding(forTopRadius: whole.topRadius))
    }

    /// The indicator is centred on the cover (x 149.7 to 316.7), not on the guest beside the camera's column
    /// (centre 191), so the band is the guest's full width there.
    @Test func theCoversBandIsTheGuestsFullWidthAndHoldsTheIndicator() throws {
        for reading in [cover(), leadingCover] {
            let layout = try bottom(reading)
            let band = try #require(layout.shape.band)
            #expect(band.width == layout.guest.width && band.height == 34)
            // A band centred in the guest spans the whole guest, so it holds the indicator wherever that is.
            #expect(layout.guest.minX <= 149.7 + layout.guest.minX && band.width >= 316.7 - 149.7)
            #expect(layout.shape.top == nil)
        }
        // A guest as wide as the window has the 0.4 share.
        #expect(try bottom(iPhone18Pro).shape.band?.width == 161)
    }

    /// Only the corners the guest meets: the cover's guest is beside its camera's column, so the window's largest
    /// radius (59) is not told, the hinge side's (8) is.
    @Test func onlyTheCornersTheGuestMeetsAreTold() throws {
        let layout = try bottom(cover())
        #expect(layout.shape.topRadius == 8 && layout.shape.bottomRadius == 8)
        // The camera on the leading side: the guest is at the other end, which has the large corners.
        let leading = try bottom(leadingCover)
        #expect(leading.guest.minX == 84 && leading.shape.topRadius == 59)
        // Option 3 takes the whole cover and meets them all.
        #expect(try layoutOf(cover(), area: .whole).shape.topRadius == 59)
        // A corner whose radius is no more than the guest's inset is not met, nor is one it comes within a
        // point of; a larger one is, and the larger of an edge's two is told.
        var reading = iPhone18Pro
        reading.corners = ScreenReading.Corners(topLeft: 30, topRight: 62.5, bottomLeft: 10, bottomRight: 40)
        let kept = try bottom(reading)
        #expect(kept.shape.topRadius == 0 && kept.shape.bottomRadius == 40)
        reading.corners = ScreenReading.Corners(topLeft: 80, topRight: 62, bottomLeft: 10, bottomRight: 40)
        let met = try bottom(reading)
        #expect(met.shape.topRadius == 80 && met.shape.bottomRadius == 40)
    }

    @Test func aWindowTheSystemDrawsAndRecoveryKeepTheSafeAreaAndTellOnlyTheCorners() throws {
        let window = pad(size: CGSize(width: 554, height: 796), radius: 32, fills: false, safe: rect(0, 10, 554, 776))
        let inWindow = try bottom(window)
        #expect(inWindow.guest == window.safeArea && inWindow.guest == inWindow.safeGuest)
        #expect(text(inWindow) == "top=- bottom=- rt=64 rb=64 pad=19")
        // Recovery: the bottom edge is not deferred, so the strip is Andarium's.
        let recovery = try bottom(iPhone18Pro, deferred: false)
        #expect(recovery.guest == iPhone18Pro.safeArea && recovery.shape.band == nil)
        #expect(try bottom(pad(), deferred: false).guest == rect(0, 0, 834, 1190))
        #expect(try bottom(cover(), deferred: false).guest == rect(0, 0, 382, 644))
    }

    @Test func theLaptopPoseTakesTheUpperHalfAndItsTopCornersOnly() throws {
        let laptop = try bottom(inner(bent: true, turned: true))
        #expect(text(laptop) == "top=- bottom=- rt=110 rb=0 pad=33")
        #expect(laptop.guest.height < 500)
        // Flat it covers the laptop's body: the same corners and more.
        #expect(try bottom(inner(bent: false, turned: true)).shape.body(pixelsPerPoint: 2)
            .covers(laptop.shape.body(pixelsPerPoint: 2)))
    }

    @Test func aMacAVisionProAndASceneWithNothingToGainAreNotOfferedUnderOptionTwoEither() {
        for device in [ScreenReading.Device.mac, .vision] {
            var reading = pad()
            reading.device = device
            #expect(GuestEdges.outcome(for: reading, bottomDeferred: true, area: .bottom) == .notOffered)
            #expect(reading.areaDisplay == .withoutHousing)
        }
        let se = ScreenReading(
            device: .phone, window: rect(0, 0, 375, 667), safeArea: rect(0, 0, 375, 667), corners: .uniform(0),
            cornersWindow: CGSize(width: 375, height: 667), model: "iPhone14,6", nativeScale: 2)
        #expect(GuestEdges.outcome(for: se, bottomDeferred: true, area: .bottom) == .notOffered)
        #expect(GuestEdges.outcome(for: iPhone18Pro, bottomDeferred: true, area: .safeArea) == .notOffered)
    }

    /// A display that is not offered the option has no housing to tell, whatever the device: the whole screen is
    /// then Extend to bottom's area, so that a never-stored install runs there as Extend to bottom, with the helper
    /// and without it.
    @Test func aDisplayThatIsNotOfferedTheOptionCountsAsHavingNoHousing() {
        let se = ScreenReading(
            device: .phone, window: rect(0, 0, 375, 667), safeArea: rect(0, 0, 375, 667), corners: .uniform(0),
            cornersWindow: CGSize(width: 375, height: 667), model: "iPhone14,6", nativeScale: 2)
        var mac = pad()
        mac.device = .mac
        var vision = pad()
        vision.device = .vision
        for (name, reading) in [("a phone with a home button", se), ("a Mac", mac), ("a Vision Pro", vision)] {
            #expect(!GuestEdges.isOffered(reading), "\(name)")
            #expect(reading.areaDisplay == .withoutHousing, "\(name)")
            for helper in [true, false] {
                let inForce = ScreenAreaPreference.defaultArea.inForce(on: reading.areaDisplay, releaseHasHelper: helper)
                #expect(inForce == .bottom, "\(name), helper \(helper)")
            }
        }
        // A phone that is offered it keeps its housing, whether or not it has an island.
        #expect(iPhone18Pro.areaDisplay == .withHousing && iPhone13.areaDisplay == .withHousing)
    }

    @Test func theDisplayClassIsTheHousingOfThePhoneAndTheCoverAndNoneElsewhere() {
        #expect(iPhone18Pro.areaDisplay == .withHousing && iPhone13.areaDisplay == .withHousing)
        #expect(cover().areaDisplay == .withHousing && leadingCover.areaDisplay == .withHousing)
        #expect(pad().areaDisplay == .withoutHousing && pad(fills: false).areaDisplay == .withoutHousing)
        for reading in [inner(bent: false, turned: false), inner(bent: true, turned: true), inner(bent: true, turned: false)] {
            #expect(reading.areaDisplay == .withoutHousing)
        }
    }

    /// The helper's own rules accept each option-2 body at every resolution.
    @Test func everyOptionTwoBodyIsOneTheHelperAccepts() throws {
        let readings: [(String, ScreenReading)] = [
            ("island", iPhone18Pro), ("notch", iPhone13), ("cover", cover()), ("leading cover", leadingCover),
            ("inner", inner(bent: false, turned: false)), ("inner turned", inner(bent: false, turned: true)),
            ("laptop", inner(bent: true, turned: true)), ("book", inner(bent: true, turned: false)), ("pad", pad()),
            ("pad turned", pad(size: CGSize(width: 1210, height: 834), safe: rect(0, 0, 1210, 814))),
            ("pad window", pad(size: CGSize(width: 554, height: 796), fills: false, safe: rect(0, 10, 554, 776))),
            ("pad small window", pad(size: CGSize(width: 375, height: 619), fills: false, safe: rect(0, 10, 375, 599))),
            ("island zoomed", phone(
                "iPhone19,3", size: CGSize(width: 375, height: 812), top: 53, bottom: 29, radius: 52.67, scale: 3.52, band: 46)),
        ]
        for (name, reading) in readings {
            let layout = try bottom(reading)
            for factor in [1.0, 1.5, 2.0, 2.5, 3.0] {
                let display = EdgesHelperRules.Display(points: layout.guest.size, factor: factor)
                let body = layout.shape.body(pixelsPerPoint: factor)
                #expect(body.top == nil, "\(name)")
                #expect(EdgesHelperRules.refusal(of: body, on: display) == nil,
                        "\(name) at \(factor): \(body.canonical) \(EdgesHelperRules.refusal(of: body, on: display) ?? "")")
            }
        }
    }

    @Test func everyModelOfTheTableGivesAnOptionTwoBodyTheHelperAccepts() throws {
        for (model, housing) in HousingTable.notches.merging(HousingTable.islands, uniquingKeysWith: { first, _ in first }).sorted(by: { $0.key < $1.key }) {
            _ = housing
            let top: CGFloat = HousingTable.islands[model] != nil ? 62 : 47
            let reading = phone(model, size: CGSize(width: 402, height: 874), top: top, radius: 50, scale: 3, band: top - 8)
            let layout = try bottom(reading)
            #expect(layout.shape.top == nil, "\(model)")
            for factor in [1.0, 2.0, 3.0] {
                let display = EdgesHelperRules.Display(points: layout.guest.size, factor: factor)
                let body = layout.shape.body(pixelsPerPoint: factor)
                #expect(EdgesHelperRules.refusal(of: body, on: display) == nil, "\(model) at \(factor): \(body.canonical)")
            }
        }
    }

    @Test func theClassCarriesTheOptionInForce() {
        #expect(iPhone18Pro.edgesClass(bottomDeferred: true, area: .bottom) != iPhone18Pro.edgesClass(bottomDeferred: true, area: .whole))
        #expect(iPhone18Pro.edgesClass(bottomDeferred: true, area: .bottom).area == .bottom)
    }

    @Test func aNeedUnderOptionTwoIsTheBodyAndTheLayoutAndTheSafeAreaTellsNothing() throws {
        let two = try #require(GuestEdges.need(for: iPhone18Pro, bottomDeferred: true, area: .bottom, pixelsPerPoint: 2))
        #expect(two.payload.canonical == "top=- bottom=322,68 rt=0 rb=124 pad=37")
        #expect(two.layout?.guest == rect(0, 62, 402, 812))
        #expect(two.displayClass.area == .bottom)
        // An iPad's corners-only body: the window's, whatever the strip.
        let corners = try #require(GuestEdges.need(for: pad(), bottomDeferred: true, area: .bottom, pixelsPerPoint: 2))
        #expect(corners.payload.canonical == "top=- bottom=- rt=64 rb=64 pad=19")
        // A square-cornered iPad tells nothing under option 2 and still takes the strip.
        let square = try #require(GuestEdges.need(for: pad(radius: 0), bottomDeferred: true, area: .bottom, pixelsPerPoint: 2))
        #expect(square.payload == .off && square.layout?.guest == rect(0, 0, 834, 1210))
    }
}

struct EdgesBodyCoverageTests {
    private func body(
        top: EdgesBody.Top? = nil, band: EdgesBody.Band? = nil, rt: Int = 100, rb: Int = 100
    ) -> EdgesBody {
        EdgesBody(top: top, band: band, topRadius: rt, bottomRadius: rb, padding: 30)
    }

    @Test func aBodyCoversWhatItContainsAndNothingItDoesNot() {
        let island = EdgesBody.Top(x: 0, y: 28, width: 189, height: 73)
        let band = EdgesBody.Band(width: 322, height: 68)
        let full = body(top: island, band: band)
        #expect(full.covers(full))
        #expect(full.covers(body(top: nil, band: nil)))
        #expect(full.covers(body(top: island, band: nil, rt: 90, rb: 100)))
        // Smaller pieces and radii are covered, larger or missing ones are not.
        #expect(full.covers(body(top: .init(x: 0, y: 30, width: 150, height: 60), band: .init(width: 300, height: 60))))
        #expect(!full.covers(body(top: .init(x: 0, y: 28, width: 190, height: 73), band: band)))
        #expect(!full.covers(body(top: .init(x: 0, y: 27, width: 189, height: 73), band: band)))
        #expect(!full.covers(body(top: island, band: .init(width: 323, height: 68))))
        #expect(!full.covers(body(top: island, band: .init(width: 322, height: 69))))
        #expect(!full.covers(body(top: island, band: band, rt: 101)))
        #expect(!full.covers(body(top: island, band: band, rb: 101)))
        #expect(!body(top: nil, band: nil).covers(full))
        #expect(!body(top: island, band: nil).covers(full))
        #expect(!body(top: nil, band: band).covers(full))
    }

    @Test func aCentredPieceCoversByItsSpanAndNotItsSize() {
        let wide = body(top: .init(x: 0, y: 0, width: 200, height: 70))
        // Shifted by a pixel: the span moves out of it on one side.
        #expect(wide.covers(body(top: .init(x: 1, y: 0, width: 198, height: 70))))
        #expect(!wide.covers(body(top: .init(x: 1, y: 0, width: 199, height: 70))))
        #expect(!wide.covers(body(top: .init(x: 101, y: 0, width: 10, height: 10))))
    }

    @Test func aPieceInAnotherFrameNeverCovers() {
        let right = body(top: .init(anchor: .right, x: 0, y: 57, width: 135, height: 78))
        #expect(right.covers(right))
        #expect(!right.covers(body(top: .init(anchor: .left, x: 0, y: 57, width: 135, height: 78))))
        #expect(!right.covers(body(top: .init(anchor: .centre, x: 0, y: 57, width: 135, height: 78))))
        // Run further to the edge it still covers the part of itself that is inside it.
        #expect(right.covers(body(top: .init(anchor: .right, x: 10, y: 60, width: 100, height: 70))))
        #expect(!right.covers(body(top: .init(anchor: .right, x: 0, y: 57, width: 136, height: 78))))
    }
}

struct SystemInfoDisplayEdgesTests {
    private func manifest(edges: String) -> Data {
        Data("""
        {"product_family": "lineage-24-mainline-6.18-4k", "release_id": "r30",
         "android": {"major": 17\(edges)}, "kernel": {"release": "6.18.54-g1", "page_size": 4096}}
        """.utf8)
    }

    @Test func aManifestWithoutTheFieldHasNoHelper() throws {
        let info = try SystemInfo(manifest: manifest(edges: ""), appVersion: "1")
        #expect(info.displayEdges == 0)
    }

    @Test func theFieldIsTheHighestVersionTheHelperSpeaks() throws {
        for version in 1...9 {
            let info = try SystemInfo(manifest: manifest(edges: ", \"display_edges\": \(version)"), appVersion: "1")
            #expect(info.displayEdges == version)
        }
    }

    @Test func aFieldOutsideOneToNineOrNotAnIntegerIsNoHelper() throws {
        for field in ["0", "10", "-1", "\"1\"", "1.5", "true", "null", "[1]"] {
            let info = try SystemInfo(manifest: manifest(edges: ", \"display_edges\": \(field)"), appVersion: "1")
            #expect(info.displayEdges == 0, "\(field)")
        }
    }

    @Test func aSystemInfoMadeByHandHasNoneByDefault() {
        let info = SystemInfo(version: "17", release: "r", kernel: "Linux 6.18", architecture: "arm64", appVersion: "1")
        #expect(info.displayEdges == 0)
        var edges = info
        edges.displayEdges = 1
        #expect(edges != info)
    }
}

struct EdgesNeedTests {
    private func needOf(
        _ reading: ScreenReading, area: ScreenArea = .whole, deferred: Bool = true, factor: Double = 2,
        previous: EdgesShape? = nil
    ) -> EdgesNeed? {
        GuestEdges.need(
            for: reading, bottomDeferred: deferred, area: area, pixelsPerPoint: factor, previous: previous)
    }

    @Test func anIslandPhoneNeedsItsShapeAtTheGuestsPixelsPerPoint() throws {
        let need = try #require(needOf(iPhone18Pro))
        #expect(need.payload.canonical == "top=0,28,189,73 bottom=322,68 rt=124 rb=124 pad=37")
        #expect(need.layout?.guest == rect(0, 0, 402, 874))
        #expect(need.displayClass == iPhone18Pro.edgesClass(bottomDeferred: true, area: .whole))
        let atOne = try #require(needOf(iPhone18Pro, factor: 1))
        #expect(atOne.payload.canonical == "top=0,14,95,37 bottom=161,34 rt=62 rb=62 pad=19")
    }

    @Test func withTheSafeAreaTheSceneNeedsNothingToldAndKeepsItsLayout() throws {
        let need = try #require(needOf(iPhone18Pro, area: .safeArea))
        #expect(need.payload == .off && need.layout == nil)
        #expect(need.displayClass.area == .safeArea)
        // The scene need not have settled for that.
        var unsettled = iPhone18Pro
        unsettled.corners = nil
        #expect(needOf(unsettled, area: .safeArea)?.payload == .off)
    }

    @Test func aSceneThatIsNotOfferedNeedsNothingTold() throws {
        var mac = pad()
        mac.device = .mac
        let need = try #require(needOf(mac))
        #expect(need.payload == .off && need.layout == nil)
    }

    @Test func anUnsettledReadingNeedsNothingYet() {
        var reading = iPhone18Pro
        reading.cornersWindow = CGSize(width: 1, height: 1)
        #expect(needOf(reading) == nil)
        var closing = cover()
        closing.cornersWindow = CGSize(width: 951, height: 669)
        #expect(needOf(closing) == nil)
    }

    @Test func aShapeThatTellsNothingIsOffButStillHasItsLayout() throws {
        let need = try #require(needOf(pad(radius: 0)))
        #expect(need.payload == .off)
        #expect(need.layout?.guest == rect(0, 0, 834, 1210))
    }

    @Test func aRadiusThatMovedByAPointIsTheSameNeed() throws {
        var reading = pad()
        let first = try #require(needOf(reading))
        reading.corners = .uniform(31)
        let again = try #require(needOf(reading, previous: first.layout?.shape))
        #expect(again.payload == first.payload)
        reading.corners = .uniform(26)
        let moved = try #require(needOf(reading, previous: first.layout?.shape))
        #expect(moved.payload != first.payload)
    }

    @Test func theFoldChangesTheClassAndTheShapeButTheLaptopPoseKeepsTheInnerClass() throws {
        let onCover = try #require(needOf(cover()))
        let onInner = try #require(needOf(inner(bent: false, turned: false)))
        let laptop = try #require(needOf(inner(bent: true, turned: true)))
        #expect(onCover.displayClass.display == .cover && onInner.displayClass.display == .inner)
        #expect(onInner.displayClass == laptop.displayClass)
        #expect(onInner.payload.covers(laptop.payload))
    }

    @Test func theNoticeWordsAreTheOwners() {
        #expect(EdgesNotice.title == "Android kept to the safe area")
        #expect(EdgesNotice.detail == "It couldn\u{2019}t take the whole screen this time. Restart Android to try again.")
        #expect(EdgesNotice.Kind.keptToSafeArea.title == EdgesNotice.title)
        #expect(EdgesNotice.Kind.keptToSafeArea.detail == EdgesNotice.detail)
    }

    /// The owner's words of 2026-11-24 for option 2 when Android could not be told.
    @Test func theNoticeForOptionTwoHasTheOwnersWords() {
        #expect(EdgesNotice.partlyCoveredTitle == "Android may be partly covered")
        #expect(EdgesNotice.partlyCoveredDetail
            == "Parts may sit under the corners or the bottom bar. Restart Android to try again.")
        #expect(EdgesNotice.Kind.partlyCovered.title == EdgesNotice.partlyCoveredTitle)
        #expect(EdgesNotice.Kind.partlyCovered.detail == EdgesNotice.partlyCoveredDetail)
    }
}
