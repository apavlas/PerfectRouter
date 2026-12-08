import CoreLocation
import MapKit
import XCTest
@testable import PerfectRouter

/// Road-pick via: snap, ride order, there-and-back rejection, the delta
/// line, undo, and the flag-off long-press. No MapKit directions.
final class RoadPickViaTests: XCTestCase {

    private var origin: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 0, longitude: 0)
    }

    private func east(_ meters: Double) -> CLLocationCoordinate2D {
        RoadPick.offset(origin, northMeters: 0, eastMeters: meters)
    }

    private func north(of coordinate: CLLocationCoordinate2D, _ meters: Double) -> CLLocationCoordinate2D {
        RoadPick.offset(coordinate, northMeters: meters, eastMeters: 0)
    }

    // MARK: - Flag

    func testFlagIsOnAndTheLongPressPicksARoadOnceARouteIsShowingAndSaysPlanFirstBefore() {
        XCTAssertTrue(FeatureFlags.roadPickVia)
        XCTAssertEqual(RoadPick.maxVias, 1)
        XCTAssertEqual(MapLongPress.action(roadPickEnabled: false, hasRoute: false, hasWaypoints: false), .dropStart)
        XCTAssertEqual(MapLongPress.action(roadPickEnabled: false, hasRoute: true, hasWaypoints: true), .dropStart)
        // Empty plan: the hold still sets the start.
        XCTAssertEqual(MapLongPress.action(roadPickEnabled: true, hasRoute: false, hasWaypoints: false), .dropStart)
        // A waypoint but no route yet: say plan first.
        XCTAssertEqual(MapLongPress.action(roadPickEnabled: true, hasRoute: false, hasWaypoints: true), .planFirst)
        XCTAssertEqual(MapLongPress.action(roadPickEnabled: true, hasRoute: true, hasWaypoints: true), .pickRoad)
    }

    // MARK: - Feedback on every hold

    func testTheHoldIsHalfASecondWithTenPointsOfDrift() {
        XCTAssertEqual(MapRoadPickHold.seconds, 0.5)
        XCTAssertEqual(MapRoadPickHold.driftPoints, 10)
    }

    @MainActor
    func testAHoldOnAnEmptyPlanDropsTheStartPoint() {
        let viewModel = RoutePlannerViewModel(stopSearch: EmptyCorridorSearch(), directions: ScriptedRoadDirections())
        viewModel.roadPickEnabledOverride = true
        viewModel.roadPickToastClock = RoadPickToastTestClock.never
        XCTAssertTrue(viewModel.waypoints.isEmpty)

        let action = MapLongPress.action(
            roadPickEnabled: true,
            hasRoute: !viewModel.legs.isEmpty,
            hasWaypoints: !viewModel.waypoints.isEmpty
        )
        XCTAssertEqual(action, .dropStart)
        viewModel.addStart(Waypoint(name: "Start", coordinate: CLLocationCoordinate2D(latitude: 0, longitude: 0)))

        XCTAssertEqual(viewModel.waypoints.map(\.name), ["Start"])
        XCTAssertNil(viewModel.roadPickToast)
    }

    @MainActor
    func testAHoldWithNoRouteTellsTheRiderToPlanFirstAndChangesNothing() {
        let viewModel = RoutePlannerViewModel(stopSearch: EmptyCorridorSearch(), directions: ScriptedRoadDirections())
        viewModel.roadPickEnabledOverride = true
        viewModel.roadPickToastClock = RoadPickToastTestClock.never
        let start = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        viewModel.waypoints = [Waypoint(name: "Start", coordinate: start)]

        viewModel.noteRoadPickWithoutRoute()

        XCTAssertEqual(viewModel.roadPickToast?.message, "Plan a route first to pick a road.")
        XCTAssertEqual(viewModel.roadPickToast?.offersUndo, false)
        XCTAssertEqual(viewModel.waypoints.map(\.name), ["Start"])
        XCTAssertTrue(viewModel.legs.isEmpty)
    }

    @MainActor
    func testAHoldMoreThanFiftyMetersFromAnyRoadSaysNoRoadHereAndKeepsTheRoute() async {
        let directions = ScriptedRoadDirections()
        let viewModel = RoutePlannerViewModel(stopSearch: EmptyCorridorSearch(), directions: directions)
        viewModel.roadPickEnabledOverride = true
        viewModel.roadPickToastClock = RoadPickToastTestClock.never
        let start = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let end = RoadPick.offset(start, northMeters: 0, eastMeters: 5_000)
        let press = RoadPick.offset(start, northMeters: 300, eastMeters: 2_500)
        directions.nearRoad = [start, end]
        viewModel.waypoints = [
            Waypoint(name: "Start", coordinate: start),
            Waypoint(name: "End", coordinate: end),
        ]
        viewModel.legs = [RoadPickProbeSupport.route(from: start, to: end, seconds: 600)]
        let legsBefore = viewModel.legs.count

        viewModel.pickRoad(at: press)
        await viewModel.waitForRoadPickGesture()

        XCTAssertEqual(viewModel.roadPickToast?.message, "No road here.")
        XCTAssertEqual(viewModel.roadPickToast?.offersUndo, false)
        XCTAssertEqual(viewModel.waypoints.map(\.name), ["Start", "End"])
        XCTAssertEqual(viewModel.legs.count, legsBefore)
    }

    @MainActor
    func testAHoldOnAnExistingStopSaysSoInsteadOfStayingSilent() async {
        let directions = ScriptedRoadDirections()
        let viewModel = RoutePlannerViewModel(stopSearch: EmptyCorridorSearch(), directions: directions)
        viewModel.roadPickEnabledOverride = true
        viewModel.roadPickToastClock = RoadPickToastTestClock.never
        let start = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let end = RoadPick.offset(start, northMeters: 0, eastMeters: 5_000)
        directions.nearRoad = [start, end]
        viewModel.waypoints = [
            Waypoint(name: "Start", coordinate: start),
            Waypoint(name: "End", coordinate: end),
        ]
        viewModel.legs = [RoadPickProbeSupport.route(from: start, to: end, seconds: 600)]

        viewModel.pickRoad(at: RoadPick.offset(start, northMeters: 5, eastMeters: 10))
        await viewModel.waitForRoadPickGesture()

        XCTAssertEqual(viewModel.roadPickToast?.message, "Already a stop here.")
        XCTAssertEqual(viewModel.waypoints.map(\.name), ["Start", "End"])
    }

    // MARK: - Snap

    func testSnapKeepsAPressWithinFiftyMeters() {
        let road = [east(0), east(1_000)]
        let press = north(of: east(500), 10)
        let snapped = RoadPick.snapped(press, onto: road)
        XCTAssertNotNil(snapped)
        XCTAssertEqual(snapped?.latitude ?? 99, 0, accuracy: 0.0001)
        XCTAssertLessThanOrEqual(RoadPick.meters(press, snapped ?? press), RoadPick.snapRadiusMeters)
    }

    func testSnapRejectsAPressFartherThanFiftyMeters() {
        let road = [east(0), east(1_000)]
        let press = north(of: east(500), 80)
        XCTAssertNil(RoadPick.snapped(press, onto: road))
        XCTAssertGreaterThan(RoadPick.meters(press, east(500)), RoadPick.snapRadiusMeters)
    }

    // MARK: - Order

    func testInsertionIndexUsesDistanceAlongRoute() {
        let line = [east(0), east(10_000)]
        let polylines = [line]
        let firstStop = RouteGeometry.distanceAlongRoute(of: east(2_000), alongPolylines: polylines)
        let secondStop = RouteGeometry.distanceAlongRoute(of: east(7_000), alongPolylines: polylines)
        let via = RouteGeometry.distanceAlongRoute(of: east(4_000), alongPolylines: polylines)
        XCTAssertGreaterThan(via, firstStop)
        XCTAssertLessThan(via, secondStop)
        XCTAssertEqual(
            RoadPick.insertionIndex(viaDistanceAlong: via, middleDistances: [firstStop, secondStop]),
            2
        )
        XCTAssertEqual(
            RoadPick.insertionIndex(viaDistanceAlong: firstStop / 2, middleDistances: [firstStop, secondStop]),
            1
        )
        XCTAssertEqual(
            RoadPick.insertionIndex(viaDistanceAlong: secondStop + 500, middleDistances: [firstStop, secondStop]),
            3
        )
    }

    func testANewPressReplacesTheSingleVia() {
        let start = Waypoint(name: "Start", coordinate: east(0))
        let end = Waypoint(name: "End", coordinate: east(5_000))
        let first = Waypoint(name: "Via", coordinate: east(1_000), isRoadPickVia: true)
        let held = RoadPick.placing(first, in: [start, end], at: 1)
        XCTAssertEqual(held.filter(\.isRoadPickVia).count, 1)
        let second = Waypoint(name: "Via", coordinate: east(3_000), isRoadPickVia: true)
        let replaced = RoadPick.placing(second, in: held, at: 1)
        XCTAssertEqual(replaced.map(\.isRoadPickVia), [false, true, false])
        XCTAssertEqual(replaced.filter(\.isRoadPickVia).count, RoadPick.maxVias)
        XCTAssertEqual(replaced[1].coordinate.longitude, second.coordinate.longitude, accuracy: 0.00001)
    }

    func testAViaIsNotAFuelFoodOrHighlightStop() {
        let via = Waypoint(name: "Via", coordinate: east(100), isRoadPickVia: true)
        XCTAssertTrue(via.isRoadPickVia)
        XCTAssertFalse(via.isGasFill)
        XCTAssertFalse(via.isOvernight)
        XCTAssertFalse(Waypoint(name: "Café", coordinate: east(200)).isRoadPickVia)
    }

    // MARK: - There and back

    func testAnOutAndBackNearTheViaIsRejected() {
        let previous = [east(0), east(3_000)]
        let updated = [east(0), east(1_500), east(1_100), east(3_000)]
        XCTAssertTrue(RoadPick.rejects(
            previous: previous,
            updated: updated,
            via: east(1_100),
            viaOffRouteMeters: 0
        ))
    }

    func testAParallelRoadThatRejoinsFarAwayIsKept() {
        let previous = [east(0), east(5_000)]
        let updated = [
            east(0),
            north(of: east(0), 200),
            north(of: east(5_000), 200),
            east(5_000),
        ]
        XCTAssertFalse(RoadPick.rejects(
            previous: previous,
            updated: updated,
            via: north(of: east(2_500), 200),
            viaOffRouteMeters: 200
        ))
    }

    func testADoubledStretchUnderOneKilometerIsRejected() {
        // 800 m out and back on the same side road: under the 1 km
        // snap-glitch line, so the via is rejected and the old line stays.
        let leave = east(5_000)
        let via = north(of: leave, 800)
        let previous = [east(0), east(10_000)]
        let updated = [east(0), leave, via, leave, east(10_000)]
        XCTAssertTrue(RoadPick.rejects(
            previous: previous,
            updated: updated,
            via: via,
            viaOffRouteMeters: 800
        ))
    }

    func testAOneAndAHalfKilometerDoubledStretchAndASevenKilometerSpurAreAccepted() {
        // 1.5 km back along the previous road, then a 7 km side spur to
        // the via and back. Both doubled stretches are over 1 km each
        // way, so this is a fair detour, not a snap glitch.
        let turn = east(10_000)
        let back = east(8_500)
        let via = north(of: back, 7_000)
        let previous = [east(0), east(20_000)]
        let updated = [east(0), turn, back, via, back, east(20_000)]
        XCTAssertFalse(RoadPick.rejects(
            previous: previous,
            updated: updated,
            via: via,
            viaOffRouteMeters: 7_000
        ))
    }

    /// The live OKC to Amarillo press: 7.2 km off the old line, reached
    /// out one road and back another, with a 500 m stub up to the pressed
    /// point ridden both ways. The stub is under 1 km, but it is not the
    /// whole excursion, so this is a detour, not a snap glitch.
    func testAShortStubAtTheEndOfALoopFarOffTheRouteIsAccepted() {
        let leave = east(5_000)
        let junction = north(of: east(7_000), 6_700)
        let via = north(of: junction, 500)
        let rejoin = east(15_000)
        let previous = [east(0), east(20_000)]
        let updated = [east(0), leave, junction, via, junction, rejoin, east(20_000)]
        XCTAssertFalse(RoadPick.rejects(
            previous: previous,
            updated: updated,
            via: via,
            viaOffRouteMeters: 7_200
        ))
    }

    /// The same 500 m stub when it starts on the old line is the whole
    /// excursion: out to the via and straight back. Still rejected.
    func testAShortStubThatStartsOnTheRouteIsStillRejected() {
        let leave = east(5_000)
        let via = north(of: leave, 500)
        let previous = [east(0), east(20_000)]
        let updated = [east(0), leave, via, leave, east(20_000)]
        XCTAssertTrue(RoadPick.rejects(
            previous: previous,
            updated: updated,
            via: via,
            viaOffRouteMeters: 500
        ))
    }

    /// A straight line sampled into `segments` equal pieces.
    private func sampledLine(
        from a: CLLocationCoordinate2D,
        to b: CLLocationCoordinate2D,
        segments: Int
    ) -> [CLLocationCoordinate2D] {
        (0...segments).map { step in
            let t = Double(step) / Double(segments)
            return CLLocationCoordinate2D(
                latitude: a.latitude + (b.latitude - a.latitude) * t,
                longitude: a.longitude + (b.longitude - a.longitude) * t
            )
        }
    }

    /// AC 6, amended: a via 2 mi behind the start still makes the ride
    /// run back past the start and then forward again (~2 mi each way,
    /// +408 mi on this 280 mi line). That doubled stretch is over the
    /// 1 km snap-glitch line, so it is a fair detour and is accepted on
    /// a sparse (1- and 24-segment) and a dense (3,000-point) line. The
    /// ≤150 m resampling is what makes the check see the same overlap
    /// at every density.
    func testAViaJustBehindTheStartIsAcceptedOnASparseLine() {
        let miles = AppSettings.metersPerMile
        let end = north(of: origin, 280 * miles)
        let via = north(of: origin, -2 * miles)
        for segments in [1, 24, 3_000] {
            let previous = sampledLine(from: origin, to: end, segments: segments)
            let updated = sampledLine(from: origin, to: via, segments: max(1, segments / 100))
                + sampledLine(from: via, to: end, segments: segments).dropFirst()
            XCTAssertFalse(
                RoadPick.rejects(
                    previous: previous,
                    updated: Array(updated),
                    via: via,
                    viaOffRouteMeters: 2 * miles
                ),
                "segments=\(segments)"
            )
        }
    }

    /// The same behind-the-start press when each leg through the via is
    /// sampled on its own (25 points per leg, as the stub builds it).
    /// One mile each way is still over 1 km, so the via is accepted.
    func testABehindStartViaWithPerLegSamplingIsAccepted() {
        let miles = AppSettings.metersPerMile
        let end = north(of: origin, 280 * miles)
        let via = north(of: origin, -1 * miles)
        let previous = sampledLine(from: origin, to: end, segments: 24)
        let updated = sampledLine(from: origin, to: via, segments: 24)
            + sampledLine(from: via, to: end, segments: 24).dropFirst()
        XCTAssertFalse(RoadPick.rejects(
            previous: previous,
            updated: Array(updated),
            via: via,
            viaOffRouteMeters: 1 * miles
        ))
    }

    /// Densifying must not turn a legitimate side road into a rejection:
    /// a parallel road 200 m off that rejoins at the end stays accepted on
    /// a sparse and a dense line.
    func testAParallelRoadStaysAcceptedWhateverThePointCount() {
        for segments in [1, 24, 3_000] {
            let previous = sampledLine(from: east(0), to: east(200_000), segments: segments)
            let updated = [east(0), north(of: east(0), 200)]
                + sampledLine(from: north(of: east(0), 200), to: north(of: east(200_000), 200), segments: segments).dropFirst()
                + [east(200_000)]
            XCTAssertFalse(
                RoadPick.rejects(
                    previous: previous,
                    updated: Array(updated),
                    via: north(of: east(100_000), 200),
                    viaOffRouteMeters: 200
                ),
                "segments=\(segments)"
            )
        }
    }

    // MARK: - Delta

    func testDeltaUsesMilesAndMinutes() {
        let twelveMiles = 12 * AppSettings.metersPerMile
        XCTAssertEqual(
            RoadPickDelta.format(distanceMeters: twelveMiles, seconds: 18 * 60, usesMetric: false),
            "+12 mi · +18 min"
        )
    }

    func testDeltaUsesKilometersAndASignedDecrease() {
        XCTAssertEqual(
            RoadPickDelta.format(distanceMeters: 5_000, seconds: 90, usesMetric: true),
            "+5 km · +2 min"
        )
        XCTAssertEqual(
            RoadPickDelta.format(distanceMeters: -AppSettings.metersPerMile, seconds: -60, usesMetric: false),
            "-1 mi · -1 min"
        )
    }
}

@MainActor
final class RoadPickUndoTests: XCTestCase {

    func testUndoRestoresThePreviousRouteAndFuelStops() {
        let viewModel = RoutePlannerViewModel()
        let start = Waypoint(name: "Start", coordinate: CLLocationCoordinate2D(latitude: 33, longitude: -82))
        let end = Waypoint(name: "End", coordinate: CLLocationCoordinate2D(latitude: 34, longitude: -81))
        viewModel.waypoints = [start, end]
        let leg = StubRouteBuilder.routes(
            from: start.coordinate,
            to: end.coordinate,
            avoidsHighways: false,
            alternates: false
        )[0]
        viewModel.legs = [leg]
        let pump = SuggestedStop(
            name: "Pilot",
            coordinate: CLLocationCoordinate2D(latitude: 33.5, longitude: -81.5),
            category: .gas,
            distanceAlongRoute: 50_000
        )
        viewModel.fuelStops = [pump]
        let snapshot = viewModel.captureRoadPickSnapshot()

        viewModel.waypoints = [
            start,
            Waypoint(name: "Via", coordinate: CLLocationCoordinate2D(latitude: 33.4, longitude: -81.6), isRoadPickVia: true),
            end,
        ]
        viewModel.fuelStops = []
        viewModel.legs = []

        viewModel.restoreRoadPickSnapshot(snapshot)

        XCTAssertEqual(viewModel.waypoints.map(\.name), ["Start", "End"])
        XCTAssertFalse(viewModel.waypoints.contains(where: \.isRoadPickVia))
        XCTAssertEqual(viewModel.fuelStops.map(\.name), ["Pilot"])
        XCTAssertEqual(viewModel.legs.count, 1)
        XCTAssertEqual(viewModel.legs[0].distance, leg.distance, accuracy: 0.1)
    }

    func testAViaDoesNotCountAsAClockStop() {
        let viewModel = RoutePlannerViewModel()
        let start = Waypoint(name: "Start", coordinate: CLLocationCoordinate2D(latitude: 33, longitude: -82))
        let via = Waypoint(name: "Via", coordinate: CLLocationCoordinate2D(latitude: 33.5, longitude: -81.5), isRoadPickVia: true)
        let end = Waypoint(name: "End", coordinate: CLLocationCoordinate2D(latitude: 34, longitude: -81))
        viewModel.waypoints = [start, via, end]
        viewModel.legs = [
            StubRouteBuilder.routes(from: start.coordinate, to: via.coordinate, avoidsHighways: false, alternates: false)[0],
            StubRouteBuilder.routes(from: via.coordinate, to: end.coordinate, avoidsHighways: false, alternates: false)[0],
        ]
        XCTAssertTrue(viewModel.rideClockStops(includingFuelStops: false).isEmpty)
    }

    func testRestorePutsBackLodgingHighlightsSuggestionsAndTheTwistyNote() {
        let viewModel = RoutePlannerViewModel()
        let origin = CLLocationCoordinate2D(latitude: 33, longitude: -82)
        let inn = SuggestedStop(
            name: "Inn",
            coordinate: origin,
            category: .lodging,
            distanceAlongRoute: 1_000
        )
        viewModel.hotelEvenings = [
            HotelEveningPlan(dayNumber: 1, options: [inn], widened: false, emptyMessage: nil)
        ]
        viewModel.rideHighlights = [
            SuggestedStop(name: "Overlook", coordinate: origin, category: .attraction, distanceAlongRoute: 2_000)
        ]
        viewModel.suggestedStops = [
            SuggestedStop(name: "Diner", coordinate: origin, category: .food, distanceAlongRoute: 3_000)
        ]
        var snapshot = viewModel.captureRoadPickSnapshot()
        snapshot.plannedLodgingEvenings = [
            HotelAlongRoute.Evening(
                dayNumber: 1,
                dayStartDistance: 0,
                targetDistance: 80_000,
                departureMinutes: 8 * 60,
                ridingSeconds: 10 * 3_600
            )
        ]
        snapshot.hotelLoadFailed = true
        snapshot.twistyLimitationNote = RoutePlannerViewModel.twistyLimitationNote(missedLegs: 1, totalLegs: 3)

        viewModel.hotelEvenings = []
        viewModel.rideHighlights = [
            SuggestedStop(name: "Via Sight", coordinate: origin, category: .attraction, distanceAlongRoute: 4_000)
        ]
        viewModel.suggestedStops = []

        viewModel.restoreRoadPickSnapshot(snapshot)

        XCTAssertEqual(viewModel.hotelEvenings.map(\.dayNumber), [1])
        XCTAssertEqual(viewModel.hotelEvenings.first?.options.map(\.name), ["Inn"])
        XCTAssertEqual(viewModel.plannedLodgingEvenings.map(\.dayNumber), [1])
        XCTAssertTrue(viewModel.hotelLoadFailed)
        XCTAssertEqual(viewModel.rideHighlights.map(\.name), ["Overlook"])
        XCTAssertEqual(viewModel.suggestedStops.map(\.name), ["Diner"])
        XCTAssertEqual(viewModel.twistyLimitationNote, snapshot.twistyLimitationNote)
        XCTAssertNotNil(viewModel.twistyLimitationNote)
    }

    func testRidingCaptionSinceLastIncludesTheLegHiddenByTheVia() {
        let viewModel = RoutePlannerViewModel()
        viewModel.roadPickEnabledOverride = true
        let start = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let mile = AppSettings.metersPerMile
        let cafe = RoadPick.offset(start, northMeters: 0, eastMeters: 100 * mile)
        let viaPoint = RoadPick.offset(start, northMeters: 0, eastMeters: 140 * mile)
        let end = RoadPick.offset(start, northMeters: 0, eastMeters: 160 * mile)
        viewModel.waypoints = [
            Waypoint(name: "Start", coordinate: start),
            Waypoint(name: "Cafe", coordinate: cafe),
            Waypoint(name: "Via", coordinate: viaPoint, isRoadPickVia: true),
            Waypoint(name: "End", coordinate: end),
        ]
        viewModel.legs = [
            RoadPickProbeSupport.route(from: start, to: cafe, seconds: 2 * 3_600),
            RoadPickProbeSupport.route(from: cafe, to: viaPoint, seconds: 1 * 3_600),
            RoadPickProbeSupport.route(from: viaPoint, to: end, seconds: 30 * 60),
        ]

        let caption = viewModel.waypointRidingCaption(at: 3)
        XCTAssertEqual(caption?.hasSuffix("(1h 30m since last)"), true, caption ?? "nil")
        XCTAssertEqual(viewModel.waypointRidingCaption(at: 1)?.contains("since last"), false)
    }

    func testSnapProbeSkipsAFarNorthRoadAndKeepsANearOne() async throws {
        let directions = ScriptedRoadDirections()
        let viewModel = RoutePlannerViewModel(stopSearch: EmptyCorridorSearch(), directions: directions)
        viewModel.roadPickEnabledOverride = true
        let start = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let end = RoadPick.offset(start, northMeters: 0, eastMeters: 5_000)
        let mid = RoadPick.offset(start, northMeters: 0, eastMeters: 2_500)
        let press = RoadPick.offset(mid, northMeters: 10, eastMeters: 0)
        directions.farRoad = [
            RoadPick.offset(start, northMeters: 200, eastMeters: 0),
            RoadPick.offset(end, northMeters: 200, eastMeters: 0),
        ]
        directions.nearRoad = [start, end]
        directions.useFarRoadOnFirstShortHop = true
        viewModel.waypoints = [
            Waypoint(name: "Start", coordinate: start),
            Waypoint(name: "End", coordinate: end),
        ]
        viewModel.legs = [RoadPickProbeSupport.route(from: start, to: end, seconds: 600)]

        viewModel.pickRoad(at: press)
        await viewModel.waitForRoadPickGesture()

        let via = try XCTUnwrap(viewModel.waypoints.first(where: \.isRoadPickVia))
        XCTAssertLessThanOrEqual(RoadPick.meters(press, via.coordinate), RoadPick.snapRadiusMeters)
        XCTAssertGreaterThanOrEqual(directions.shortHopCalls, 2)
        XCTAssertNotEqual(viewModel.roadPickToast?.message, RoutePlannerViewModel.roadPickMissCopy)
    }

    func testRemoveRetiresTheInFlightSnapSoItCannotInsertTheViaAgain() async {
        let directions = ScriptedRoadDirections()
        let viewModel = RoutePlannerViewModel(stopSearch: EmptyCorridorSearch(), directions: directions)
        viewModel.roadPickEnabledOverride = true
        let start = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let end = RoadPick.offset(start, northMeters: 0, eastMeters: 5_000)
        let mid = RoadPick.offset(start, northMeters: 0, eastMeters: 2_500)
        let press = RoadPick.offset(mid, northMeters: 10, eastMeters: 0)
        let near = [start, end]
        directions.nearRoad = near
        directions.farRoad = near
        directions.holdFirstShortHop = true
        let via = Waypoint(name: "Via", coordinate: mid, isRoadPickVia: true)
        viewModel.waypoints = [
            Waypoint(name: "Start", coordinate: start),
            via,
            Waypoint(name: "End", coordinate: end),
        ]
        viewModel.legs = [
            RoadPickProbeSupport.route(from: start, to: mid, seconds: 300),
            RoadPickProbeSupport.route(from: mid, to: end, seconds: 300),
        ]

        viewModel.pickRoad(at: press)
        let token = viewModel.roadPickSearch
        let held = await Self.probeHeld(directions, within: .seconds(2))
        defer { directions.releaseProbe() }
        XCTAssertTrue(held)
        guard held else { return }
        viewModel.removeRoadPickVia(via.id)
        XCTAssertNotEqual(viewModel.roadPickSearch, token)
        directions.releaseProbe()
        await viewModel.waitForRoadPickGesture()

        XCTAssertFalse(viewModel.waypoints.contains(where: \.isRoadPickVia))
        XCTAssertTrue(directions.probeWasCancelled)
    }

    /// Undo is offered on the toast after a via is accepted. If the rider
    /// long-presses again and taps Undo while that snap is still waiting,
    /// the late probe must not put a via back on the restored route.
    func testUndoRetiresTheInFlightSnapSoItCannotInsertTheViaAgain() async {
        let directions = ScriptedRoadDirections()
        let viewModel = RoutePlannerViewModel(stopSearch: EmptyCorridorSearch(), directions: directions)
        viewModel.roadPickEnabledOverride = true
        viewModel.roadPickToastClock = RoadPickToastTestClock.never
        let start = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let end = RoadPick.offset(start, northMeters: 0, eastMeters: 5_000)
        let mid = RoadPick.offset(start, northMeters: 0, eastMeters: 2_500)
        let press = RoadPick.offset(mid, northMeters: 10, eastMeters: 0)
        directions.nearRoad = [start, end]
        directions.farRoad = [start, end]
        viewModel.waypoints = [
            Waypoint(name: "Start", coordinate: start),
            Waypoint(name: "End", coordinate: end),
        ]
        viewModel.legs = [RoadPickProbeSupport.route(from: start, to: end, seconds: 600)]

        // Accept a via on the line so the toast holds an undo snapshot.
        viewModel.commitRoadPickViaForTesting(
            Waypoint(name: "Via", coordinate: mid),
            at: 1,
            offRouteMeters: 0
        )
        await viewModel.waitForRouteCalculationForTesting()
        XCTAssertTrue(viewModel.waypoints.contains(where: \.isRoadPickVia))
        XCTAssertEqual(viewModel.roadPickToast?.offersUndo, true)

        // A new press starts a snap that is held in flight.
        directions.holdFirstShortHop = true
        viewModel.pickRoad(at: press)
        let token = viewModel.roadPickSearch
        let held = await Self.probeHeld(directions, within: .seconds(2))
        defer { directions.releaseProbe() }
        XCTAssertTrue(held)
        guard held else { return }

        viewModel.undoRoadPick()
        XCTAssertNotEqual(viewModel.roadPickSearch, token)
        XCTAssertEqual(viewModel.waypoints.map(\.name), ["Start", "End"])
        directions.releaseProbe()
        await viewModel.waitForRoadPickGesture()

        XCTAssertFalse(viewModel.waypoints.contains(where: \.isRoadPickVia))
        XCTAssertTrue(directions.probeWasCancelled)
    }

    /// The Undo toast sits in its own row under the chips, so it no longer
    /// covers Food, and it still clears itself after 8 s. Its Undo snapshot
    /// goes with it.
    func testUndoToastClearsItselfAfterEightSeconds() async {
        let clock = RoadPickToastTestClock()
        let directions = ScriptedRoadDirections()
        let viewModel = RoutePlannerViewModel(stopSearch: EmptyCorridorSearch(), directions: directions)
        viewModel.roadPickEnabledOverride = true
        viewModel.roadPickToastClock = clock.wait
        let start = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        let end = RoadPick.offset(start, northMeters: 0, eastMeters: 5_000)
        let mid = RoadPick.offset(start, northMeters: 0, eastMeters: 2_500)
        directions.nearRoad = [start, end]
        directions.farRoad = [start, end]
        viewModel.waypoints = [
            Waypoint(name: "Start", coordinate: start),
            Waypoint(name: "End", coordinate: end),
        ]
        viewModel.legs = [RoadPickProbeSupport.route(from: start, to: end, seconds: 600)]

        viewModel.commitRoadPickViaForTesting(Waypoint(name: "Via", coordinate: mid), at: 1, offRouteMeters: 0)
        await viewModel.waitForRouteCalculationForTesting()
        XCTAssertEqual(viewModel.roadPickToast?.offersUndo, true)
        await clock.waitUntilAsked()
        XCTAssertEqual(clock.requested, [RoutePlannerViewModel.roadPickUndoSeconds])
        XCTAssertEqual(RoutePlannerViewModel.roadPickUndoSeconds, 8)

        clock.fire()
        await viewModel.waitForRoadPickToastForTesting()
        XCTAssertNil(viewModel.roadPickToast)
        // The snapshot left with the toast: Undo now does nothing.
        viewModel.undoRoadPick()
        XCTAssertTrue(viewModel.waypoints.contains(where: \.isRoadPickVia))
    }

    private static func probeHeld(_ directions: ScriptedRoadDirections, within timeout: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                await directions.waitUntilProbeHeld()
                return true
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return false
            }
            let won = await group.next() ?? false
            group.cancelAll()
            return won
        }
    }
}

@MainActor
private final class EmptyCorridorSearch: StopSearching {
    func findStops(
        category: StopCategory,
        alongLegs legs: [MKRoute],
        sampleDistances: [CLLocationDistance]?,
        corridorRadiusMeters: CLLocationDistance?,
        generation: Int
    ) async -> CorridorSearchResult {
        CorridorSearchResult(stops: [], status: .completed, succeeded: 0, failed: 0, throttled: 0)
    }

    func findFood(
        near coordinate: CLLocationCoordinate2D,
        alongPolylines legPolylines: [[CLLocationCoordinate2D]]
    ) async -> [SuggestedStop] {
        []
    }
}

enum RoadPickProbeSupport {
    static func route(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        seconds: TimeInterval
    ) -> MKRoute {
        let distance = CLLocation(latitude: origin.latitude, longitude: origin.longitude)
            .distance(from: CLLocation(latitude: destination.latitude, longitude: destination.longitude))
        return StubMKRoute(
            name: "leg",
            coordinates: [origin, destination],
            distance: max(distance, 1),
            expectedTravelTime: seconds,
            hasHighways: false
        )
    }
}

/// Snap probes are the short hops. The first can be a farther road; a later
/// one is the road under the press. A held first hop is the in-flight press.
@MainActor
private final class ScriptedRoadDirections: DirectionsProviding {
    var nearRoad: [CLLocationCoordinate2D] = []
    var farRoad: [CLLocationCoordinate2D] = []
    var useFarRoadOnFirstShortHop = false
    var holdFirstShortHop = false
    private(set) var shortHopCalls = 0
    private(set) var probeWasCancelled = false
    private var probeHeld = false
    private var hold: CheckedContinuation<Void, Never>?
    private var holdWaiters: [CheckedContinuation<Void, Never>] = []

    func waitUntilProbeHeld() async {
        if probeHeld { return }
        await withCheckedContinuation { holdWaiters.append($0) }
    }

    func releaseProbe() {
        hold?.resume()
        hold = nil
    }

    func calculateRoutes(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        avoidsHighways: Bool,
        avoidsTolls: Bool,
        alternates: Bool,
        departure: Date
    ) async throws -> [MKRoute] {
        let hop = CLLocation(latitude: origin.latitude, longitude: origin.longitude)
            .distance(from: CLLocation(latitude: destination.latitude, longitude: destination.longitude))
        let coordinates: [CLLocationCoordinate2D]
        if hop < 1_000 {
            shortHopCalls += 1
            if holdFirstShortHop && shortHopCalls == 1 {
                holdFirstShortHop = false
                probeHeld = true
                let waiters = holdWaiters
                holdWaiters = []
                waiters.forEach { $0.resume() }
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    hold = continuation
                }
                probeWasCancelled = Task.isCancelled
            }
            coordinates = (useFarRoadOnFirstShortHop && shortHopCalls == 1) ? farRoad : nearRoad
        } else {
            coordinates = [origin, destination]
        }
        let distance = max(hop, 1)
        return [
            StubMKRoute(
                name: "scripted",
                coordinates: coordinates,
                distance: distance,
                expectedTravelTime: max(distance / 25, 1),
                hasHighways: false
            )
        ]
    }
}

/// Stands in for the toast's 8 s sleep. `never` holds the toast until the
/// test is done with it; an instance records the wait and ends it on `fire`.
@MainActor
final class RoadPickToastTestClock {
    static let never: @MainActor (Double) async -> Void = { _ in
        try? await Task.sleep(for: .seconds(3_600))
    }

    private(set) var requested: [Double] = []
    private var pending: CheckedContinuation<Void, Never>?
    private var askedWaiters: [CheckedContinuation<Void, Never>] = []

    var wait: @MainActor (Double) async -> Void {
        { [self] seconds in
            requested.append(seconds)
            await withCheckedContinuation { continuation in
                pending = continuation
                askedWaiters.forEach { $0.resume() }
                askedWaiters = []
            }
        }
    }

    func waitUntilAsked() async {
        guard pending == nil else { return }
        await withCheckedContinuation { askedWaiters.append($0) }
    }

    func fire() {
        pending?.resume()
        pending = nil
    }
}
