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
}
