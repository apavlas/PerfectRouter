import CoreLocation
import MapKit
import XCTest
@testable import PerfectRouter

/// AC 5 / FUEL-8 for the road-pick via: the legs through the via come from
/// the directions provider, a leg that fails to route rejects the via and
/// puts the old route and fuel back, and fuel replans on the routed line.
@MainActor
final class RoadPickRoadLegsTests: XCTestCase {

    // MARK: - Geometry helpers

    private let mile = AppSettings.metersPerMile
    private let start = CLLocationCoordinate2D(latitude: 35.0, longitude: -100.0)

    private func point(northMiles: Double, eastMiles: Double) -> CLLocationCoordinate2D {
        RoadPick.offset(start, northMeters: northMiles * mile, eastMeters: eastMiles * mile)
    }

    /// A road-shaped line from `a` to `b`: straight, sampled every ~1 mile.
    private func roadLine(
        _ a: CLLocationCoordinate2D,
        _ b: CLLocationCoordinate2D
    ) -> [CLLocationCoordinate2D] {
        let length = RoadPick.meters(a, b)
        let steps = max(1, Int((length / mile).rounded(.up)))
        return (0...steps).map { step in
            let t = Double(step) / Double(steps)
            return CLLocationCoordinate2D(
                latitude: a.latitude + (b.latitude - a.latitude) * t,
                longitude: a.longitude + (b.longitude - a.longitude) * t
            )
        }
    }

    private func route(_ coords: [CLLocationCoordinate2D]) -> MKRoute {
        StubMKRoute(
            name: "Test road",
            coordinates: coords,
            distance: TwistyRouting.pathLength(coords),
            expectedTravelTime: TwistyRouting.pathLength(coords) / 25,
            hasHighways: false
        )
    }

    // MARK: - Fakes

    /// Directions that route along a fixed road graph: start → via → end is
    /// an L (east 60 mi, then north 240 mi). Fails every request when asked.
    @MainActor
    final class GraphDirections: DirectionsProviding {
        var fails = false
        private(set) var requests: [(CLLocationCoordinate2D, CLLocationCoordinate2D)] = []

        func calculateRoutes(
            from origin: CLLocationCoordinate2D,
            to destination: CLLocationCoordinate2D,
            avoidsHighways: Bool,
            avoidsTolls: Bool,
            alternates: Bool,
            departure: Date
        ) async throws -> [MKRoute] {
            requests.append((origin, destination))
            if fails { throw NSError(domain: "RoadPickRoadLegsTests", code: 1) }
            let length = RoadPick.meters(origin, destination)
            let steps = max(1, Int((length / 1_609.344).rounded(.up)))
            let coords = (0...steps).map { step -> CLLocationCoordinate2D in
                let t = Double(step) / Double(steps)
                return CLLocationCoordinate2D(
                    latitude: origin.latitude + (destination.latitude - origin.latitude) * t,
                    longitude: origin.longitude + (destination.longitude - origin.longitude) * t
                )
            }
            return [StubMKRoute(
                name: "Graph road",
                coordinates: coords,
                distance: TwistyRouting.pathLength(coords),
                expectedTravelTime: TwistyRouting.pathLength(coords) / 25,
                hasHighways: false
            )]
        }
    }

    /// Directions with one side road off the straight start → end line:
    /// legs to and from `via` ride `toVia` and `fromVia`. Anything else is
    /// a straight line sampled every mile.
    @MainActor
    final class SideRoadDirections: DirectionsProviding {
        var via = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        var toVia: [CLLocationCoordinate2D] = []
        var fromVia: [CLLocationCoordinate2D] = []

        func calculateRoutes(
            from origin: CLLocationCoordinate2D,
            to destination: CLLocationCoordinate2D,
            avoidsHighways: Bool,
            avoidsTolls: Bool,
            alternates: Bool,
            departure: Date
        ) async throws -> [MKRoute] {
            let coords: [CLLocationCoordinate2D]
            if RoadPick.meters(destination, via) < 1 {
                coords = toVia
            } else if RoadPick.meters(origin, via) < 1 {
                coords = fromVia
            } else {
                coords = Self.sampled([origin, destination])
            }
            return [StubMKRoute(
                name: "Side road",
                coordinates: coords,
                distance: TwistyRouting.pathLength(coords),
                expectedTravelTime: TwistyRouting.pathLength(coords) / 25,
                hasHighways: false
            )]
        }

        /// `corners` joined by straight runs, a point every ~1 mile.
        static func sampled(_ corners: [CLLocationCoordinate2D]) -> [CLLocationCoordinate2D] {
            var out = [corners[0]]
            for (a, b) in zip(corners, corners.dropFirst()) {
                let steps = max(1, Int((RoadPick.meters(a, b) / 1_609.344).rounded(.up)))
                for step in 1...steps {
                    let t = Double(step) / Double(steps)
                    out.append(CLLocationCoordinate2D(
                        latitude: a.latitude + (b.latitude - a.latitude) * t,
                        longitude: a.longitude + (b.longitude - a.longitude) * t
                    ))
                }
            }
            return out
        }
    }

    /// Gas search that returns pumps every 40 mi along whatever line it is
    /// given, so the fuel plan reflects the geometry the legs carry.
    @MainActor
    final class LineGasSearch: StopSearching {
        private(set) var searchedLegPointCounts: [Int] = []

        func findStops(
            category: StopCategory,
            alongLegs legs: [MKRoute],
            sampleDistances: [CLLocationDistance]?,
            corridorRadiusMeters: CLLocationDistance?,
            generation: Int
        ) async -> CorridorSearchResult {
            guard category == .gas else {
                return CorridorSearchResult(stops: [], status: .completed, succeeded: 1, failed: 0, throttled: 0)
            }
            let polylines = legs.map { RouteGeometry.coordinates(of: $0.polyline) }
            searchedLegPointCounts = polylines.map(\.count)
            let total = polylines.reduce(0.0) { $0 + TwistyRouting.pathLength($1) }
            var stops: [SuggestedStop] = []
            var d = 40 * 1_609.344
            var n = 1
            while d < total - 5 * 1_609.344 {
                if let c = RouteGeometry.coordinate(atDistance: d, alongPolylines: polylines) {
                    stops.append(SuggestedStop(
                        name: "Pump \(n)",
                        coordinate: c,
                        category: .gas,
                        distanceAlongRoute: d
                    ))
                }
                d += 40 * 1_609.344
                n += 1
            }
            return CorridorSearchResult(stops: stops, status: .completed, succeeded: 1, failed: 0, throttled: 0)
        }

        func findFood(
            near coordinate: CLLocationCoordinate2D,
            alongPolylines legPolylines: [[CLLocationCoordinate2D]]
        ) async -> [SuggestedStop] {
            []
        }
    }

    // MARK: - Pure check

    func testLegsWithoutALineOrMissingTheViaAreNotRoadLines() {
        let via = point(northMiles: 60, eastMiles: 60)
        let toVia = roadLine(start, via)
        let fromVia = roadLine(via, point(northMiles: 300, eastMiles: 60))
        XCTAssertTrue(RoadPick.legsAreRoadLines([toVia, fromVia], through: via))
        XCTAssertFalse(RoadPick.legsAreRoadLines([toVia, []], through: via))
        XCTAssertFalse(RoadPick.legsAreRoadLines([], through: via))
        // A straight start → end line that skips the via 60 mi east.
        let straight = roadLine(start, point(northMiles: 300, eastMiles: 0))
        XCTAssertFalse(RoadPick.legsAreRoadLines([straight], through: via))
    }

    // MARK: - View model

    /// Start → End, 300 mi due north, already planned with fuel stops.
    private func plannedRide(
        directions: GraphDirections,
        gas: LineGasSearch
    ) async -> (RoutePlannerViewModel, [SuggestedStop]) {
        let viewModel = RoutePlannerViewModel(stopSearch: gas, directions: directions)
        // The toast stays up until the test reads it, however slow the run.
        viewModel.roadPickToastClock = RoadPickToastTestClock.never
        viewModel.fuelRangeMeters = 100 * mile
        let end = point(northMiles: 300, eastMiles: 0)
        viewModel.waypoints = [
            Waypoint(name: "Start", coordinate: start),
            Waypoint(name: "End", coordinate: end),
        ]
        viewModel.legs = [route(roadLine(start, end))]
        let oldFuel = [80.0, 160.0, 240.0].enumerated().map { index, miles in
            SuggestedStop(
                name: "Old pump \(index + 1)",
                coordinate: point(northMiles: miles, eastMiles: 0),
                category: .gas,
                distanceAlongRoute: miles * mile
            )
        }
        viewModel.fuelStops = oldFuel
        return (viewModel, oldFuel)
    }

    func testALegThatFailsToRouteRejectsTheViaAndKeepsRouteAndFuel() async {
        let directions = GraphDirections()
        let gas = LineGasSearch()
        let (viewModel, oldFuel) = await plannedRide(directions: directions, gas: gas)
        let oldLegDistance = viewModel.legs[0].distance
        directions.fails = true

        let via = Waypoint(name: "Via", coordinate: point(northMiles: 60, eastMiles: 60))
        viewModel.commitRoadPickViaForTesting(via, at: 1, offRouteMeters: 60 * mile)
        await viewModel.waitForRouteCalculationForTesting()

        XCTAssertEqual(viewModel.waypoints.map(\.name), ["Start", "End"])
        XCTAssertFalse(viewModel.waypoints.contains(where: \.isRoadPickVia))
        XCTAssertEqual(viewModel.legs.count, 1)
        XCTAssertEqual(viewModel.legs[0].distance, oldLegDistance, accuracy: 1)
        XCTAssertEqual(viewModel.fuelStops.map(\.name), oldFuel.map(\.name))
        XCTAssertEqual(viewModel.roadPickToast?.message, RoutePlannerViewModel.roadPickDetourCopy)
        XCTAssertEqual(viewModel.roadPickToast?.offersUndo, false)
    }

    func testFuelReplansOnTheRoutedLegsThroughTheVia() async {
        let directions = GraphDirections()
        let gas = LineGasSearch()
        let (viewModel, oldFuel) = await plannedRide(directions: directions, gas: gas)

        let viaCoordinate = point(northMiles: 60, eastMiles: 60)
        let via = Waypoint(name: "Via", coordinate: viaCoordinate)
        viewModel.commitRoadPickViaForTesting(via, at: 1, offRouteMeters: 60 * mile)
        await viewModel.waitForRouteCalculationForTesting()

        // Accepted: the via stays, and both legs through it are the road
        // lines the directions provider returned (east 60 mi, then north).
        XCTAssertTrue(viewModel.waypoints.contains(where: \.isRoadPickVia))
        XCTAssertEqual(viewModel.legs.count, 2)
        let legLines = viewModel.legs.map { RouteGeometry.coordinates(of: $0.polyline) }
        XCTAssertTrue(RoadPick.legsAreRoadLines(legLines, through: viaCoordinate))
        XCTAssertTrue(viewModel.legs.allSatisfy { $0.name == "Graph road" })
        let routedMiles = viewModel.legs.reduce(0) { $0 + $1.distance } / mile
        let expectedMiles = (
            RoadPick.meters(start, viaCoordinate)
                + RoadPick.meters(viaCoordinate, point(northMiles: 300, eastMiles: 0))
        ) / mile
        XCTAssertEqual(routedMiles, expectedMiles, accuracy: 2)

        // Fuel replanned on that routed line: new pumps, and no hop between
        // fills (start → pumps → end) longer than the 100 mi tank.
        XCTAssertFalse(viewModel.fuelStops.isEmpty)
        XCTAssertNotEqual(viewModel.fuelStops.map(\.name), oldFuel.map(\.name))
        XCTAssertTrue(viewModel.fuelStops.allSatisfy { $0.name.hasPrefix("Pump") })
        let marks = [0.0] + viewModel.fuelStops.map(\.distanceAlongRoute).sorted() + [viewModel.totalDistanceMeters]
        for index in 1..<marks.count {
            XCTAssertLessThanOrEqual((marks[index] - marks[index - 1]) / mile, 100.5, "hop \(index)")
        }
        XCTAssertEqual(viewModel.roadPickToast?.offersUndo, true)
    }

    /// Start → End, 300 mi due north, routed by `SideRoadDirections`.
    private func sideRoadRide(_ directions: SideRoadDirections) -> RoutePlannerViewModel {
        let viewModel = RoutePlannerViewModel(stopSearch: LineGasSearch(), directions: directions)
        viewModel.roadPickToastClock = RoadPickToastTestClock.never
        viewModel.fuelRangeMeters = 100 * mile
        let end = point(northMiles: 300, eastMiles: 0)
        viewModel.waypoints = [
            Waypoint(name: "Start", coordinate: start),
            Waypoint(name: "End", coordinate: end),
        ]
        viewModel.legs = [route(SideRoadDirections.sampled([start, end]))]
        return viewModel
    }

    /// The live OKC to Amarillo press, through the view model: the via is
    /// 7.2 km off the line, reached out one road and back another, and only
    /// the last 500 m up to the pressed point is ridden both ways. Kept,
    /// with the delta and Undo, and fuel replans on the longer line.
    func testAViaFarOffTheRouteWithAShortStubIsKeptWithUndo() async {
        let directions = SideRoadDirections()
        let viewModel = sideRoadRide(directions)
        let leave = point(northMiles: 100, eastMiles: 0)
        let junction = RoadPick.offset(leave, northMeters: 2_000, eastMeters: 6_700)
        let via = RoadPick.offset(junction, northMeters: 500, eastMeters: 0)
        let rejoin = point(northMiles: 106, eastMiles: 0)
        let end = point(northMiles: 300, eastMiles: 0)
        directions.via = via
        directions.toVia = SideRoadDirections.sampled([start, leave, junction, via])
        directions.fromVia = SideRoadDirections.sampled([via, junction, rejoin, end])

        viewModel.commitRoadPickViaForTesting(Waypoint(name: "Via", coordinate: via), at: 1, offRouteMeters: 7_200)
        await viewModel.waitForRouteCalculationForTesting()

        XCTAssertTrue(viewModel.waypoints.contains(where: \.isRoadPickVia))
        XCTAssertEqual(viewModel.legs.count, 2)
        XCTAssertEqual(viewModel.roadPickToast?.offersUndo, true)
        XCTAssertNotEqual(viewModel.roadPickToast?.message, RoutePlannerViewModel.roadPickDetourCopy)
        XCTAssertGreaterThan(viewModel.totalDistanceMeters, 300 * mile)
    }

    /// A 500 m stub straight off the line is the whole excursion, the snap
    /// glitch AC 6 catches. Rejected, and the old route stays.
    func testAShortStubStraightOffTheRouteIsRejected() async {
        let directions = SideRoadDirections()
        let viewModel = sideRoadRide(directions)
        let leave = point(northMiles: 100, eastMiles: 0)
        let via = RoadPick.offset(leave, northMeters: 0, eastMeters: 500)
        let end = point(northMiles: 300, eastMiles: 0)
        directions.via = via
        directions.toVia = SideRoadDirections.sampled([start, leave, via])
        directions.fromVia = SideRoadDirections.sampled([via, leave, end])

        viewModel.commitRoadPickViaForTesting(Waypoint(name: "Via", coordinate: via), at: 1, offRouteMeters: 500)
        await viewModel.waitForRouteCalculationForTesting()

        XCTAssertFalse(viewModel.waypoints.contains(where: \.isRoadPickVia))
        XCTAssertEqual(viewModel.legs.count, 1)
        XCTAssertEqual(viewModel.roadPickToast?.message, RoutePlannerViewModel.roadPickDetourCopy)
    }
}
