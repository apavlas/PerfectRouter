import MapKit
import CoreLocation
import XCTest
@testable import PerfectRouter

/// Build 20, Ralph's last-leg rule: the last leg of the Suggested Gas list
/// drops its pumps when the fuel on board at its start covers the leg with
/// the reserve the tight-leg warning uses (`fuelSafetyFactor` × tank).
/// Its header then reads "Last leg · 10 mi to Amarillo · no fuel needed".
@MainActor
final class LastLegNoFuelTests: XCTestCase {

    private let mile = AppSettings.metersPerMile

    /// Straight north line, one point per mile.
    private func line(fromMiles start: Double, toMiles end: Double) -> [CLLocationCoordinate2D] {
        stride(from: start, through: end, by: 1).map { coordinate(atMiles: $0) } + [coordinate(atMiles: end)]
    }

    private func coordinate(atMiles miles: Double) -> CLLocationCoordinate2D {
        let base = CLLocation(latitude: 35.0, longitude: -98.0)
        let oneDegree = base.distance(from: CLLocation(latitude: 36.0, longitude: -98.0))
        return CLLocationCoordinate2D(latitude: 35.0 + miles * mile / oneDegree, longitude: -98.0)
    }

    private func leg(fromMiles start: Double, toMiles end: Double) -> MKRoute {
        StubMKRoute(
            name: "Leg",
            coordinates: line(fromMiles: start, toMiles: end),
            distance: (end - start) * mile,
            expectedTravelTime: ((end - start) / 60) * 3_600,
            hasHighways: true
        )
    }

    private func pump(_ name: String, _ miles: Double) -> SuggestedStop {
        SuggestedStop(
            name: name,
            coordinate: coordinate(atMiles: miles),
            category: .gas,
            distanceAlongRoute: miles * mile
        )
    }

    /// Stops in ride order with the drive leg between each pair, 100 mi tank.
    private func ride(_ stops: [Waypoint], pumps: [SuggestedStop]) -> RoutePlannerViewModel {
        let total = CLLocation(latitude: stops[0].coordinate.latitude, longitude: stops[0].coordinate.longitude)
            .distance(from: CLLocation(latitude: stops.last!.coordinate.latitude, longitude: stops.last!.coordinate.longitude)) / mile
        let viewModel = RoutePlannerViewModel()
        viewModel.fuelRangeMeters = 100 * mile
        viewModel.waypoints = stops
        var legs: [MKRoute] = []
        for index in 1..<stops.count {
            let from = CLLocation(latitude: stops[index - 1].coordinate.latitude, longitude: stops[index - 1].coordinate.longitude)
            let to = CLLocation(latitude: stops[index].coordinate.latitude, longitude: stops[index].coordinate.longitude)
            let miles = from.distance(from: to) / mile
            legs.append(leg(fromMiles: 0, toMiles: miles))
        }
        let corridor = stride(from: 0.0, through: total, by: 1).map { coordinate(atMiles: $0) }
        viewModel.plannedCorridor = [corridor]
        viewModel.legs = legs
        viewModel.gasStations = pumps
        viewModel.selectedCategory = .gas
        return viewModel
    }

    private func stop(_ name: String, _ miles: Double, gas: Bool = false) -> Waypoint {
        Waypoint(name: name, coordinate: coordinate(atMiles: miles), isGasFill: gas)
    }

    private func listedPumps(_ viewModel: RoutePlannerViewModel) -> [String] {
        viewModel.gasListGrouping.days.flatMap(\.legs).flatMap { $0.preview + $0.overflow }.map(\.name)
    }

    private func legTitles(_ viewModel: RoutePlannerViewModel) -> [String] {
        viewModel.gasListGrouping.days.flatMap(\.legs).map(\.title)
    }

    // (a) 10 mi last leg on a 100 mi tank: drops the pumps, shows the copy.
    func testTenMileLastLegDropsThePumpsAndShowsNoFuelNeeded() {
        let viewModel = ride(
            [stop("Start", 0), stop("Love's", 80, gas: true), stop("Amarillo", 90)],
            pumps: [pump("Love's", 80), pump("Pump 85", 85), pump("Pump 88", 88)]
        )
        let lastLeg = viewModel.lastLegFuel
        XCTAssertEqual((lastLeg?.startMeters ?? -1) / mile, 80, accuracy: 0.1)
        XCTAssertEqual((lastLeg?.legMeters ?? -1) / mile, 10, accuracy: 0.1)
        XCTAssertEqual(lastLeg?.needsNoFuel, true)

        XCTAssertFalse(listedPumps(viewModel).contains("Pump 85"))
        XCTAssertFalse(listedPumps(viewModel).contains("Pump 88"))
        XCTAssertEqual(legTitles(viewModel).last, "Last leg · 10 mi to Amarillo · no fuel needed")
        XCTAssertTrue(viewModel.gasListGrouping.showsLegHeaders)
        // The gas list closes once a gas stop is on the route; open it as the rider would.
        if !viewModel.gasListExpanded { viewModel.toggleGasList() }
        XCTAssertTrue(viewModel.gasListRows.contains { row in
            if case .legHeader(let leg) = row { return leg.title == "Last leg · 10 mi to Amarillo · no fuel needed" }
            return false
        })
        XCTAssertFalse(viewModel.gasListRows.contains { row in
            if case .station(let station) = row { return station.name.hasPrefix("Pump") }
            return false
        })
    }

    // (b) 95 mi last leg on a 100 mi tank: keeps the pumps, shows the warning.
    func testNinetyFiveMileLastLegKeepsThePumpsAndTheTightLegWarning() {
        let viewModel = ride(
            [stop("Start", 0), stop("Love's", 80, gas: true), stop("Amarillo", 175)],
            pumps: [pump("Love's", 80), pump("Pump 140", 140), pump("Pump 160", 160)]
        )
        XCTAssertEqual(viewModel.lastLegFuel?.needsNoFuel, false)
        
        XCTAssertTrue(listedPumps(viewModel).contains("Pump 140"))
        XCTAssertTrue(listedPumps(viewModel).contains("Pump 160"))
        XCTAssertFalse(legTitles(viewModel).contains { $0.contains("no fuel needed") })
        XCTAssertEqual(
            viewModel.waypointTightLegWarning(at: 1),
            "Tight leg: 95 mi, fill up here"
        )
    }

    // (c) Last leg starts at a via. Full tank (100) would cover the 40 mi
    // leg with the reserve; the 50 mi left since the fill does not
    // (50 − 40 = 10 < 15 mi reserve), so the pumps stay.
    func testLastLegFromAViaUsesTheFuelLeftSinceTheLastFill() {
        let viewModel = ride(
            [stop("Start", 0), stop("Love's", 80, gas: true), stop("Cadillac Ranch", 130), stop("Amarillo", 170)],
            pumps: [pump("Love's", 80), pump("Pump 150", 150), pump("Pump 165", 165)]
        )
        let lastLeg = viewModel.lastLegFuel
        XCTAssertEqual((lastLeg?.startMeters ?? -1) / mile, 130, accuracy: 0.1)
        XCTAssertEqual((lastLeg?.legMeters ?? -1) / mile, 40, accuracy: 0.1)
        XCTAssertEqual((lastLeg?.fuelAtStartMeters ?? -1) / mile, 50, accuracy: 0.1)
        XCTAssertTrue(
            RoutePlannerViewModel.lastLegNeedsNoFuel(lastLegMeters: 40 * mile, fuelAtStartMeters: 100 * mile, tankMeters: 100 * mile),
            "a full tank would cover 40 mi"
        )
        XCTAssertEqual(lastLeg?.needsNoFuel, false)
        XCTAssertTrue(listedPumps(viewModel).contains("Pump 150"))
        XCTAssertTrue(listedPumps(viewModel).contains("Pump 165"))
        XCTAssertFalse(legTitles(viewModel).contains { $0.contains("no fuel needed") })
    }

    /// Same via, but only 40 mi since the fill: 60 left covers 40 with the
    /// reserve, so the pumps drop. Pumps before the via stay listed.
    func testLastLegFromAViaDropsThePumpsWhenTheLeftoverFuelCoversIt() {
        let viewModel = ride(
            [stop("Start", 0), stop("Love's", 40, gas: true), stop("Cadillac Ranch", 80), stop("Amarillo", 120)],
            pumps: [pump("Love's", 40), pump("Pump 65", 65), pump("Pump 100", 100)]
        )
        XCTAssertEqual(viewModel.lastLegFuel?.needsNoFuel, true)
        
        XCTAssertTrue(listedPumps(viewModel).contains("Pump 65"))
        XCTAssertFalse(listedPumps(viewModel).contains("Pump 100"))
        XCTAssertEqual(legTitles(viewModel).last, "Last leg · 40 mi to Amarillo · no fuel needed")
    }

    /// The UI-test stub ride: 280 mi, no stops, UI-test tank 400 mi.
    func testStubRideOnAFourHundredMileTankShowsTheNoFuelLastLeg() {
        let viewModel = ride(
            [stop("Test Origin", 0), stop("Test Destination", 280)],
            pumps: [pump("Pilot Madison", 80), pump("Shell Knoxville", 230)]
        )
        viewModel.fuelRangeMeters = 400 * mile
        XCTAssertEqual(viewModel.lastLegFuel?.needsNoFuel, true)
        XCTAssertEqual(viewModel.gasListStations.map(\.name).count, 2)
        XCTAssertEqual(legTitles(viewModel), ["Last leg · 280 mi to Test Destination · no fuel needed"])
        XCTAssertTrue(listedPumps(viewModel).isEmpty)
        XCTAssertFalse(viewModel.gasListRows.isEmpty)
    }

    /// A road-pick via only shapes the line; it is not a stop.
    func testRoadPickViaDoesNotStartTheLastLeg() {
        var shape = stop("Via", 85)
        shape.isRoadPickVia = true
        let viewModel = ride(
            [stop("Start", 0), stop("Love's", 80, gas: true), shape, stop("Amarillo", 90)],
            pumps: [pump("Pump 88", 88)]
        )
        XCTAssertEqual((viewModel.lastLegFuel?.startMeters ?? -1) / mile, 80, accuracy: 0.1)
        XCTAssertEqual(viewModel.lastLegFuel?.needsNoFuel, true)
    }

    private func overnight(_ name: String, _ miles: Double) -> Waypoint {
        Waypoint(name: name, coordinate: coordinate(atMiles: miles), isOvernight: true)
    }

    /// Ralph: an Overnight whose row names its nearby station is a full
    /// tank for the last leg. Hotel at 60, Shell 2 mi past it, 40 mi to
    /// Amarillo on a 100 mi tank: 60 mi since the start would leave 40 mi,
    /// but the named fill-up makes it a full tank, so the pumps drop.
    func testOvernightWithNamedFillUpCountsAFullTankForTheLastLeg() {
        let viewModel = ride(
            [stop("Start", 0), overnight("Days Inn", 60), stop("Amarillo", 100)],
            pumps: [pump("Shell", 62), pump("Pump 80", 80)]
        )
        XCTAssertEqual(
            viewModel.overnightFillUpNotice(at: 1),
            "Fill up: Shell, 2 mi from hotel"
        )
        XCTAssertTrue(viewModel.waypointRangeNotices(at: 1).contains("Fill up: Shell, 2 mi from hotel"))
        let lastLeg = viewModel.lastLegFuel
        XCTAssertEqual((lastLeg?.startMeters ?? -1) / mile, 60, accuracy: 0.1)
        XCTAssertEqual((lastLeg?.fuelAtStartMeters ?? -1) / mile, 100, accuracy: 0.1)
        XCTAssertEqual(lastLeg?.needsNoFuel, true)
        XCTAssertEqual(legTitles(viewModel).last, "Last leg · 40 mi to Amarillo · no fuel needed")
        XCTAssertFalse(listedPumps(viewModel).contains("Pump 80"))
    }

    /// Ralph: an Overnight with no gas within 5 mi uses the leftover fuel.
    /// Hotel at 60 with the nearest pump 20 mi on, 40 mi to Amarillo:
    /// 40 mi left, 40 − 40 = 0 < 15 mi reserve, so the pumps stay.
    func testOvernightWithoutNearbyGasUsesLeftoverFuelForTheLastLeg() {
        let viewModel = ride(
            [stop("Start", 0), overnight("Days Inn", 60), stop("Amarillo", 100)],
            pumps: [pump("Pump 80", 80), pump("Pump 90", 90)]
        )
        XCTAssertNil(viewModel.overnightFillUpNotice(at: 1))
        XCTAssertTrue(viewModel.waypointRangeNotices(at: 1).contains("No gas near this hotel"))
        let lastLeg = viewModel.lastLegFuel
        XCTAssertEqual((lastLeg?.fuelAtStartMeters ?? -1) / mile, 40, accuracy: 0.1)
        XCTAssertEqual(lastLeg?.needsNoFuel, false)
        XCTAssertFalse(legTitles(viewModel).contains { $0.contains("no fuel needed") })
        XCTAssertTrue(listedPumps(viewModel).contains("Pump 80"))
    }

    /// Ralph: no "Suggested Gas Stops (0)" header when the no-fuel line is
    /// the only thing in the list.
    func testZeroGasHeaderIsHiddenWhenTheNoFuelLineShows() {
        let viewModel = ride(
            [stop("Start", 0), stop("Amarillo", 90)],
            pumps: [pump("Pump 40", 40), pump("Pump 85", 85)]
        )
        viewModel.fuelRangeMeters = 200 * mile
        XCTAssertEqual(viewModel.gasListStations.count, 2)
        let grouping = viewModel.gasListGrouping
        XCTAssertTrue(grouping.showsNoFuelNeededLine)
        XCTAssertEqual(grouping.stationCount, 0)
    }

    func testGasHeaderStaysWhenPumpsRemainBeforeTheLastLeg() {
        let viewModel = ride(
            [stop("Start", 0), stop("Love's", 50, gas: true), stop("Cadillac Ranch", 80), stop("Amarillo", 120)],
            pumps: [pump("Love's", 50), pump("Pump 65", 65), pump("Pump 100", 100)]
        )
        let grouping = viewModel.gasListGrouping
        XCTAssertTrue(grouping.showsNoFuelNeededLine)
        XCTAssertGreaterThan(grouping.stationCount, 0)
    }

    func testReserveBoundaryMatchesTheTightLegWarning() {
        let tank = 100 * mile
        XCTAssertTrue(RoutePlannerViewModel.lastLegNeedsNoFuel(lastLegMeters: 85 * mile, fuelAtStartMeters: tank, tankMeters: tank))
        XCTAssertFalse(RoutePlannerViewModel.lastLegNeedsNoFuel(lastLegMeters: 85.5 * mile, fuelAtStartMeters: tank, tankMeters: tank))
        XCTAssertNil(RoutePlannerViewModel.tightLegWarning(nextLegMeters: 85 * mile, tankMeters: tank, usesMetric: false))
        XCTAssertNotNil(RoutePlannerViewModel.tightLegWarning(nextLegMeters: 85.5 * mile, tankMeters: tank, usesMetric: false))
    }

    // MARK: review findings on #110

    private func showsNoFuelRow(_ rows: [GasListGrouping.Row]) -> Bool {
        rows.contains { row in
            if case .legHeader(let leg) = row { return leg.title.contains("no fuel needed") }
            return false
        }
    }

    /// Codex P2: the gas search found no pumps, the ride needs no fuel on
    /// its last leg. The gas section still renders, with the no-fuel line.
    func testNoFuelLineShowsWhenThePumpPoolIsEmpty() {
        let viewModel = ride([stop("Test Origin", 0), stop("Test Destination", 280)], pumps: [])
        viewModel.fuelRangeMeters = 400 * mile
        XCTAssertEqual(viewModel.lastLegFuel?.needsNoFuel, true)
        XCTAssertTrue(viewModel.gasListStations.isEmpty)
        XCTAssertTrue(viewModel.showsNoFuelNeededGasSection)
        XCTAssertTrue(viewModel.hidesGasListHeader)
        XCTAssertTrue(showsNoFuelRow(viewModel.gasSectionRows), "\(viewModel.gasSectionRows)")
    }

    /// An empty pool on a ride that does need fuel does not open the section.
    func testEmptyPumpPoolWithoutTheNoFuelLineDoesNotOpenTheGasSection() {
        let viewModel = ride([stop("Start", 0), stop("End", 280)], pumps: [])
        XCTAssertTrue(viewModel.gasListStations.isEmpty)
        XCTAssertFalse(viewModel.showsNoFuelNeededGasSection)
    }

    /// Bugbot: collapse the Suggested Gas list, then replan into a no-fuel
    /// last leg. The header is hidden then, so the remembered collapse must
    /// not hide the no-fuel line.
    func testNoFuelLineStaysVisibleAfterCollapsingTheListAndReplanning() {
        let viewModel = ride(
            [stop("Start", 0), stop("Amarillo", 90)],
            pumps: [pump("Pump 40", 40), pump("Pump 85", 85)]
        )
        XCTAssertFalse(viewModel.hidesGasListHeader)
        if !viewModel.gasListExpanded { viewModel.toggleGasList() }
        viewModel.toggleGasList()
        XCTAssertFalse(viewModel.gasListExpanded)
        XCTAssertTrue(viewModel.gasListRows.isEmpty, "collapsed list shows no rows")

        viewModel.fuelRangeMeters = 200 * mile
        viewModel.replanFuelStops(pairingFood: false)
        XCTAssertTrue(viewModel.hidesGasListHeader)
        XCTAssertFalse(viewModel.gasListExpanded, "the collapse is remembered")
        XCTAssertTrue(viewModel.gasListRows.isEmpty, "the collapsed rows stay empty")
        XCTAssertTrue(showsNoFuelRow(viewModel.gasSectionRows), "\(viewModel.gasSectionRows)")
    }

    /// A collapsed day is remembered too; it must not hide the line either.
    func testNoFuelLineStaysVisibleWhenItsDayWasCollapsed() {
        let viewModel = ride(
            [stop("Start", 0), stop("Amarillo", 90)],
            pumps: [pump("Pump 40", 40), pump("Pump 85", 85)]
        )
        for day in 1...4 { viewModel.toggleGasDay(day) }
        viewModel.fuelRangeMeters = 200 * mile
        viewModel.replanFuelStops(pairingFood: false)
        XCTAssertTrue(viewModel.hidesGasListHeader)
        XCTAssertTrue(showsNoFuelRow(viewModel.gasSectionRows), "\(viewModel.gasSectionRows)")
    }
}
