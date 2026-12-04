import CoreLocation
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

    func testFlagOffLeavesTheLongPressAsDropStart() {
        XCTAssertFalse(FeatureFlags.roadPickVia)
        XCTAssertEqual(RoadPick.maxVias, 1)
        XCTAssertEqual(MapLongPress.action(roadPickEnabled: false, hasRoute: false), .dropStart)
        XCTAssertEqual(MapLongPress.action(roadPickEnabled: false, hasRoute: true), .dropStart)
        XCTAssertEqual(MapLongPress.action(roadPickEnabled: true, hasRoute: false), .dropStart)
        XCTAssertEqual(MapLongPress.action(roadPickEnabled: true, hasRoute: true), .pickRoad)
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

    /// Vertices every `step` meters from `start` through `end`. `step` is
    /// under the reversal sample spacing, so resampling leaves these
    /// vertices as the pieces.
    private func eastward(from start: Double, through end: Double, step: Double) -> [CLLocationCoordinate2D] {
        var meters = [start]
        let direction = end >= start ? 1.0 : -1.0
        var cursor = start
        while direction * (end - cursor) > step + 1e-6 {
            cursor += direction * step
            meters.append(cursor)
        }
        if abs(meters[meters.count - 1] - end) > 1e-6 {
            meters.append(end)
        }
        return meters.map { east($0) }
    }

    func testAnOffsetOutAndBackOverOneKilometerIsKept() {
        // The way back is sampled 50 m off the way out, so each 100 m
        // piece overlaps two pieces on the other pass. Keeping only the
        // larger overlap measured this 1.5 km out-and-back as about
        // 0.75 km and rejected it.
        let out = eastward(from: 0, through: 1_550, step: 100)
        let back = eastward(from: 1_550, through: 50, step: 100)
        XCTAssertFalse(RoadPick.rejects(
            previous: [east(0), east(3_000)],
            updated: out + back.dropFirst(),
            via: east(1_550),
            viaOffRouteMeters: 0
        ))
    }

    func testAShortOffsetOutAndBackIsRejected() {
        // Same half-piece shift, but the doubled road is 600 m. Splitting
        // the pass across samples must not hide a short out-and-back.
        let out = eastward(from: 0, through: 650, step: 100)
        let back = eastward(from: 650, through: 50, step: 100)
        XCTAssertTrue(RoadPick.rejects(
            previous: [east(0), east(2_000)],
            updated: out + back.dropFirst(),
            via: east(650),
            viaOffRouteMeters: 0
        ))
    }

    func testAShortThereAndBackAndContinueIsRejected() {
        // 900 m ridden out, back, and forward again. Three traversals of
        // that stretch used to add up like 1.35 km, so the via was kept.
        // The doubled road is still 900 m each way.
        let out = eastward(from: 0, through: 2_000, step: 100)
        let back = eastward(from: 2_000, through: 1_100, step: 100)
        let onward = eastward(from: 1_100, through: 3_600, step: 100)
        XCTAssertTrue(RoadPick.rejects(
            previous: [east(0), east(4_000)],
            updated: out + back.dropFirst() + onward.dropFirst(),
            via: east(2_000),
            viaOffRouteMeters: 0
        ))
    }

    func testALongThereAndBackAndContinueIsKept() {
        // Same shape, 1.2 km each way. A third traversal does not shrink
        // a fair detour under the 1 km line.
        let out = eastward(from: 0, through: 2_000, step: 100)
        let back = eastward(from: 2_000, through: 800, step: 100)
        let onward = eastward(from: 800, through: 3_600, step: 100)
        XCTAssertFalse(RoadPick.rejects(
            previous: [east(0), east(4_000)],
            updated: out + back.dropFirst() + onward.dropFirst(),
            via: east(2_000),
            viaOffRouteMeters: 0
        ))
    }

    func testContinuingOverAnExistingReversalAddsNoNewOutAndBack() {
        // The previous ride already doubled 900 m. Updated rides that
        // stretch a third time and continues. That is not a new
        // out-and-back, so the via is kept.
        let out = eastward(from: 1_100, through: 2_000, step: 100)
        let back = eastward(from: 2_000, through: 1_100, step: 100)
        let previous = out + back.dropFirst()
        let onward = eastward(from: 1_100, through: 3_600, step: 100)
        XCTAssertFalse(RoadPick.rejects(
            previous: previous,
            updated: previous + onward.dropFirst(),
            via: east(2_000),
            viaOffRouteMeters: 0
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
}
