import MapKit
import CoreLocation
import XCTest
@testable import PerfectRouter

/// Build 20, Ralph's AC: one rule for all fuel math. The tank is full only
/// after a named fill-up; otherwise it is the leftover fuel from the last
/// Fill. An Overnight with "Fill up: <station>" resets the tank, one with
/// "No gas near this hotel" does not. 100 mi tank, 85 mi comfort reserve.
@MainActor
final class OvernightFillUpEverywhereTests: XCTestCase {

    private let mile = AppSettings.metersPerMile

    private func coordinate(atMiles miles: Double) -> CLLocationCoordinate2D {
        let base = CLLocation(latitude: 35.0, longitude: -98.0)
        let oneDegree = base.distance(from: CLLocation(latitude: 36.0, longitude: -98.0))
        return CLLocationCoordinate2D(latitude: 35.0 + miles * mile / oneDegree, longitude: -98.0)
    }

    private func pump(_ name: String, _ miles: Double) -> SuggestedStop {
        SuggestedStop(
            name: name,
            coordinate: coordinate(atMiles: miles),
            category: .gas,
            distanceAlongRoute: miles * mile
        )
    }

    private func stop(_ name: String, _ miles: Double, gas: Bool = false) -> Waypoint {
        Waypoint(name: name, coordinate: coordinate(atMiles: miles), isGasFill: gas)
    }

    private func hotel(_ miles: Double) -> Waypoint {
        Waypoint(name: "Days Inn", coordinate: coordinate(atMiles: miles), isOvernight: true)
    }

    /// Stops in ride order with the drive leg between each pair.
    private func ride(_ stops: [Waypoint], pumps: [SuggestedStop]) -> RoutePlannerViewModel {
        let first = stops[0].coordinate
        let last = stops[stops.count - 1].coordinate
        let total = CLLocation(latitude: first.latitude, longitude: first.longitude)
            .distance(from: CLLocation(latitude: last.latitude, longitude: last.longitude)) / mile
        let viewModel = RoutePlannerViewModel()
        viewModel.fuelRangeMeters = 100 * mile
        viewModel.waypoints = stops
        var legs: [MKRoute] = []
        for index in 1..<stops.count {
            let from = CLLocation(latitude: stops[index - 1].coordinate.latitude, longitude: stops[index - 1].coordinate.longitude)
            let to = CLLocation(latitude: stops[index].coordinate.latitude, longitude: stops[index].coordinate.longitude)
            let miles = from.distance(from: to) / mile
            legs.append(StubMKRoute(
                name: "Leg",
                coordinates: stride(from: 0.0, through: miles, by: 1).map { coordinate(atMiles: $0) },
                distance: miles * mile,
                expectedTravelTime: (miles / 60) * 3_600,
                hasHighways: true
            ))
        }
        viewModel.plannedCorridor = [stride(from: 0.0, through: total, by: 1).map { coordinate(atMiles: $0) }]
        viewModel.legs = legs
        viewModel.gasStations = pumps
        viewModel.selectedCategory = .gas
        return viewModel
    }

    // MARK: the shared helper

    func testIsTankFillIsTrueOnlyForAGasStopOrAnOvernightWithANamedFillUp() {
        let noGas = ride([stop("Start", 0), stop("Love's", 10, gas: true), hotel(60), stop("End", 100)], pumps: [pump("Love's", 10)])
        XCTAssertTrue(noGas.isTankFill(at: 1))
        XCTAssertFalse(noGas.isTankFill(at: 2))
        XCTAssertNil(noGas.overnightFillUpNotice(at: 2))

        let named = ride(
            [stop("Start", 0), stop("Love's", 10, gas: true), hotel(60), stop("End", 100)],
            pumps: [pump("Love's", 10), pump("Shell", 62)]
        )
        XCTAssertTrue(named.isTankFill(at: 2))
        XCTAssertEqual(named.overnightFillUpNotice(at: 2), "Fill up: Shell, 2 mi from hotel")
        XCTAssertFalse(named.isTankFill(at: 3))
    }

    // MARK: tight-leg warning on a gas stop (waypointTightLegWarning)

    /// Ralph's required case. Tank 100: Love's at 10, hotel at 60 with no
    /// pump within 5 mi, destination at 100. Riding Love's to the end is
    /// 90 mi against an 85 mi reserve, and the hotel does not refill it.
    func testTightLegWarningStillFiresAfterANoGasNearThisHotelOvernight() {
        let viewModel = ride(
            [stop("Start", 0), stop("Love's", 10, gas: true), hotel(60), stop("End", 100)],
            pumps: [pump("Love's", 10)]
        )
        XCTAssertEqual(viewModel.overnightNoGasNote(at: 2), "No gas near this hotel")
        XCTAssertEqual(viewModel.waypointTightLegWarning(at: 1), "Tight leg: 90 mi, fill up here")
        XCTAssertTrue(viewModel.waypointRangeNotices(at: 1).contains("Tight leg: 90 mi, fill up here"))
    }

    func testNamedFillUpOvernightResetsTheTankSoThereIsNoFalseTightLegWarning() {
        let viewModel = ride(
            [stop("Start", 0), stop("Love's", 10, gas: true), hotel(60), stop("End", 100)],
            pumps: [pump("Love's", 10), pump("Shell", 62)]
        )
        XCTAssertNotNil(viewModel.overnightFillUpNotice(at: 2))
        XCTAssertNil(viewModel.waypointTightLegWarning(at: 1))
    }

    // MARK: fuel plan placement (replanFuelStops) and Select recommended

    /// Ralph's example, 100 mi tank: hotel at 60 with no pump near it, 50 mi
    /// to the end. Leftover is 40 mi against 50 needed, so the plan still
    /// needs a stop before the hotel instead of treating it as a full tank.
    func testSuggestedStopsCarryFuelThroughAHotelWithoutAFillUp() {
        let viewModel = ride([stop("Start", 0), hotel(60), stop("End", 110)], pumps: [pump("Pump 30", 30)])
        viewModel.applyFuelCandidatePool()
        XCTAssertEqual(viewModel.fuelStops.map(\.name), ["Pump 30"])
    }

    func testSuggestedStopsRestartTheTankAtAHotelWithANamedFillUp() {
        let viewModel = ride(
            [stop("Start", 0), hotel(60), stop("End", 110)],
            pumps: [pump("Pump 30", 30), pump("Shell", 62)]
        )
        viewModel.applyFuelCandidatePool()
        XCTAssertEqual(viewModel.overnightFillUpNotice(at: 1), "Fill up: Shell, 2 mi from hotel")
        XCTAssertTrue(viewModel.fuelStops.isEmpty, "\(viewModel.fuelStops.map(\.name))")
    }

    func testSelectRecommendedAddsAStopBeforeAHotelWithoutAFillUp() async {
        let viewModel = ride([stop("Start", 0), hotel(60), stop("End", 110)], pumps: [pump("Pump 30", 30)])
        viewModel.applyFuelCandidatePool()
        await viewModel.toggleRecommendedFuelSelection()
        XCTAssertEqual(viewModel.waypoints.map(\.name), ["Start", "Pump 30", "Days Inn", "End"])
    }

    func testSelectRecommendedAddsNothingBeforeAHotelWithANamedFillUp() async {
        let viewModel = ride(
            [stop("Start", 0), hotel(60), stop("End", 110)],
            pumps: [pump("Pump 30", 30), pump("Shell", 62)]
        )
        viewModel.applyFuelCandidatePool()
        await viewModel.toggleRecommendedFuelSelection()
        XCTAssertEqual(viewModel.waypoints.map(\.name), ["Start", "Days Inn", "End"])
    }

    // MARK: fuel rows (tight-leg line and miles)

    /// A suggested stop at mile 10, hotel at 60 with no pump near it, end at
    /// 100: the rider rides 90 mi from the pump, so the row warns.
    func testFuelRowTightLegIgnoresAHotelWithoutAFillUp() {
        let pump10 = pump("Pump 10", 10)
        let viewModel = ride([stop("Start", 0), hotel(60), stop("End", 100)], pumps: [pump10])
        viewModel.fuelStops = [pump10]
        viewModel.fuelPlanEntries = [.recommended(pump10)]
        XCTAssertEqual(viewModel.fuelRowLabel(for: pump10)?.tightLeg, "Tight leg: 90 mi, fill up here")
    }

    func testFuelRowTightLegEndsAtAHotelWithANamedFillUp() {
        let pump10 = pump("Pump 10", 10)
        let viewModel = ride([stop("Start", 0), hotel(60), stop("End", 100)], pumps: [pump10, pump("Shell", 62)])
        viewModel.fuelStops = [pump10]
        viewModel.fuelPlanEntries = [.recommended(pump10)]
        XCTAssertNil(viewModel.fuelRowLabel(for: pump10)?.tightLeg)
        XCTAssertNotNil(viewModel.fuelRowLabel(for: pump10))
    }

    /// The miles on a fuel row run from the last real fill. A hotel with no
    /// pump near it is not one, so a stop at 80 is 80 mi on, not 20.
    func testFuelRowMilesRunFromTheLastRealFillNotAHotelWithoutOne() {
        let pump80 = pump("Pump 80", 80)
        let viewModel = ride([stop("Start", 0), hotel(60), stop("End", 150)], pumps: [pump80])
        XCTAssertTrue(viewModel.fuelStopRidingCaption(for: pump80).hasPrefix("80 mi · "), viewModel.fuelStopRidingCaption(for: pump80))
    }

    func testFuelRowMilesRestartAtAHotelWithANamedFillUp() {
        let pump80 = pump("Pump 80", 80)
        let viewModel = ride([stop("Start", 0), hotel(60), stop("End", 150)], pumps: [pump80, pump("Shell", 62)])
        XCTAssertTrue(
            viewModel.fuelStopRidingCaption(for: pump80).hasPrefix("20 mi (80 mi from start) · "),
            viewModel.fuelStopRidingCaption(for: pump80)
        )
    }

    func testFuelRowCaptionHopStartsAtTheFillOnlyWhenOneIsGiven() {
        let leg = FuelStopRidingTime.Leg(distanceMeters: 150 * mile, expectedTravelTime: 150 / 60 * 3_600)
        let dayOnly = FuelStopRidingTime.fuelRowCaption(
            distanceMeters: 80 * mile, anchors: [], legs: [leg], dayStartMeters: 60 * mile, usesMetric: false
        )
        let noFill = FuelStopRidingTime.fuelRowCaption(
            distanceMeters: 80 * mile, anchors: [], legs: [leg], dayStartMeters: 60 * mile, fuelResetMeters: 0, usesMetric: false
        )
        XCTAssertTrue(dayOnly.hasPrefix("20 mi (80 mi from start)"), dayOnly)
        XCTAssertTrue(noFill.hasPrefix("80 mi · "), noFill)
    }

    // MARK: last leg

    /// The last-leg line asks the same helper: hotel at 60 with no pump near
    /// it leaves 40 mi, and the 40 mi last leg is not "no fuel needed".
    func testLastLegUsesTheSameRuleForAnOvernight() {
        let noGas = ride([stop("Start", 0), hotel(60), stop("End", 100)], pumps: [pump("Pump 80", 80)])
        XCTAssertEqual(noGas.lastLegFuel?.needsNoFuel, false)
        let named = ride([stop("Start", 0), hotel(60), stop("End", 100)], pumps: [pump("Shell", 62), pump("Pump 80", 80)])
        XCTAssertEqual(named.lastLegFuel?.needsNoFuel, true)
    }

    // MARK: stops before a later applied gas fill (Codex P1 on #112)

    /// Codex's case. 100 mi tank, hotel at 120 with no fill-up, applied gas
    /// fill at 150, destination 200, pumps at 80 and 150. The starting tank
    /// cannot reach 150, so the plan still recommends the pump at 80.
    func testStopsBeforeALaterAppliedFillStayWhenTheHotelDoesNotRefill() {
        let viewModel = ride(
            [stop("Start", 0), hotel(120), stop("Pump 150", 150, gas: true), stop("End", 200)],
            pumps: [pump("Pump 80", 80), pump("Pump 150", 150)]
        )
        XCTAssertNil(viewModel.overnightFillUpNotice(at: 1))
        viewModel.applyFuelCandidatePool()
        XCTAssertEqual(viewModel.fuelStops.map(\.name), ["Pump 80"], "\(viewModel.fuelStops.map(\.name))")
    }

    /// Several applied fills: each stretch is planned from the previous
    /// fill. 0 to 150 needs the pump at 80; 150 to 300 needs the pump at 230.
    func testEachStretchBetweenAppliedFillsIsPlanned() {
        let viewModel = ride(
            [stop("Start", 0), stop("Pump 150", 150, gas: true), stop("Pump 300", 300, gas: true), stop("End", 380)],
            pumps: [pump("Pump 80", 80), pump("Pump 150", 150), pump("Pump 230", 230), pump("Pump 300", 300)]
        )
        viewModel.applyFuelCandidatePool()
        XCTAssertEqual(viewModel.fuelStops.map(\.name), ["Pump 80", "Pump 230"], "\(viewModel.fuelStops.map(\.name))")
    }

    /// A fill-up Overnight at 60 starts a full tank; the applied fill at
    /// 200 is 140 mi on, so the pump at 140 stays on the plan.
    func testStopBetweenAFillUpOvernightAndALaterAppliedFillStays() {
        let viewModel = ride(
            [stop("Start", 0), hotel(60), stop("Pump 200", 200, gas: true), stop("End", 260)],
            pumps: [pump("Shell", 62), pump("Pump 140", 140), pump("Pump 200", 200)]
        )
        XCTAssertEqual(viewModel.overnightFillUpNotice(at: 1), "Fill up: Shell, 2 mi from hotel")
        viewModel.applyFuelCandidatePool()
        XCTAssertEqual(viewModel.fuelStops.map(\.name), ["Pump 140"], "\(viewModel.fuelStops.map(\.name))")
    }

    /// After the last applied fill the plan carries on to the destination:
    /// fill at 100, pump at 180, destination 260.
    func testStretchAfterTheLastAppliedFillIsPlannedToTheDestination() {
        let viewModel = ride(
            [stop("Start", 0), stop("Pump 100", 100, gas: true), stop("End", 260)],
            pumps: [pump("Pump 100", 100), pump("Pump 180", 180)]
        )
        viewModel.applyFuelCandidatePool()
        XCTAssertEqual(viewModel.fuelStops.map(\.name), ["Pump 180"], "\(viewModel.fuelStops.map(\.name))")
    }

    /// An applied fill inside the starting tank needs no stop before it.
    func testAppliedFillWithinTheStartingTankAddsNoStopBeforeIt() {
        let viewModel = ride(
            [stop("Start", 0), stop("Pump 80", 80, gas: true), stop("End", 160)],
            pumps: [pump("Pump 40", 40), pump("Pump 80", 80)]
        )
        viewModel.applyFuelCandidatePool()
        XCTAssertTrue(viewModel.fuelStops.isEmpty, "\(viewModel.fuelStops.map(\.name))")
    }

    /// Bugbot on #110: after a no-gas Overnight the miles ran from the last
    /// real fill (the start) while the riding time restarted at the hotel.
    /// Both now start at the last real fill: 80 mi and 1h 20m at 60 mph,
    /// not 20 min from the hotel.
    func testFuelRowMilesAndRidingTimeBothStartAtTheLastRealFillAfterANoGasOvernight() {
        let pump80 = pump("Pump 80", 80)
        let viewModel = ride([stop("Start", 0), hotel(60), stop("End", 150)], pumps: [pump80])
        XCTAssertEqual(viewModel.overnightNoGasNote(at: 1), "No gas near this hotel")
        let caption = viewModel.fuelStopRidingCaption(for: pump80)
        XCTAssertTrue(caption.hasPrefix("80 mi · "), caption)
        XCTAssertTrue(caption.contains("1h 21m riding"), caption)
        XCTAssertFalse(caption.contains("20m riding"), caption)
    }

    /// A named fill-up Overnight still restarts both at the hotel.
    func testFuelRowMilesAndRidingTimeRestartAtAFillUpOvernight() {
        let pump80 = pump("Pump 80", 80)
        let viewModel = ride([stop("Start", 0), hotel(60), stop("End", 150)], pumps: [pump80, pump("Shell", 62)])
        let caption = viewModel.fuelStopRidingCaption(for: pump80)
        XCTAssertTrue(caption.hasPrefix("20 mi (80 mi from start) · "), caption)
        XCTAssertTrue(caption.contains("· 21m riding"), caption)
    }
}
