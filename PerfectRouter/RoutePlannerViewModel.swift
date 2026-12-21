import Contacts
import Foundation
import MapKit
import Observation
import os
import SwiftUI

/// Console log for gas planning. Same subsystem and category as the
/// corridor search so one Xcode filter shows the whole path.
private let gasLog = Logger(subsystem: "com.apavlas.PerfectRouter", category: "gas")
private let hotelLog = Logger(subsystem: "com.apavlas.PerfectRouter", category: "hotels")

/// One scored option inside a Twisty leg: either a single `MKRoute` alternate
/// or several routes stitched through an offset corridor.
private struct TwistyPoolEntry {
    var id: Int
    var routes: [MKRoute]
    var coordinates: [CLLocationCoordinate2D]
    var distance: CLLocationDistance
}

private struct CachedLeg {
    var routes: [MKRoute]
    var usedFastestFallback: Bool
    /// FUEL-10: the fuel cap this leg was chosen under, nil when uncapped.
    var cap: CLLocationDistance? = nil
}

/// One station or waypoint to measure along the route. File-level so the
/// background measurement is not isolated to the main actor.
private struct AlongRouteQuery: Sendable {
    var id: UUID
    var latitude: Double
    var longitude: Double
    /// Mile mark already stored on the stop. Kept when the projection collapses.
    var known: CLLocationDistance
}

/// Cadillac Ranch is about 15 km past downtown Amarillo, outside the 8 km
/// sights corridor. File-level so the nonisolated highlight pick can read it.
private let cadillacRanchApproachMeters: CLLocationDistance = 20_000

private enum FuelPlanRowKind: Sendable {
    case recommended
    case pastRange
    case gap
}

/// One fuel-list row reduced to sendable fields. The visible-plan pass
/// runs off the main actor and never touches `MKMapItem`.
private struct FuelPlanRow: Sendable {
    var entryID: String
    var stopID: UUID
    var key: String
    var distance: CLLocationDistance
    var kind: FuelPlanRowKind
}

private struct FuelPlanInputs: Sendable {
    var rows: [FuelPlanRow]
    var onRouteKeys: Set<String>
    var onRouteGasDistances: [CLLocationDistance]
    var showsGap: Bool
    var tank: CLLocationDistance
}

private struct FuelPlanSnapshot: Sendable {
    var visibleEntryIDs: [String]
    /// Visible rows, plus reachable recommendations that are already on the
    /// route. Those are hidden from the list, but the tap still publishes a
    /// title and caption for them in the same atomic swap.
    var labelEntryIDs: [String]
    var fuelPlanKeys: Set<String>
    var onRouteKeys: Set<String>
    var onRouteGasDistances: [CLLocationDistance]
}

private struct TankCandidate: Sendable {
    var id: UUID
    var distance: CLLocationDistance
}

/// A gas station reduced to the fields the fuel planner reads. `SuggestedStop`
/// holds an `MKMapItem`, so the background selection never sees one.
/// Fileprivate so the fileprivate planner methods can name it.
fileprivate struct FuelCandidate: Sendable {
    var id: UUID
    var distanceAlongRoute: CLLocationDistance
    var detourMeters: CLLocationDistance
    /// FUEL-9: name + coordinate rounded to ~111 m. Stable across searches,
    /// unlike `id`, so it dedupes repeats and breaks ties the same way on
    /// every device and run.
    var key: String = ""
}

fileprivate enum FuelPlanDraftEntry: Sendable {
    case recommended(UUID)
    case pastRange(UUID)
    case gap(fromMeters: CLLocationDistance, toMeters: CLLocationDistance, rangeMeters: CLLocationDistance)
}

/// Fuel plan as ids. The main actor maps these back onto the real stops.
/// Fileprivate so the fileprivate planner methods can name it.
fileprivate struct FuelPlanDraft: Sendable {
    var recommendedIDs: [UUID]
    var entries: [FuelPlanDraftEntry]
    var hasGap: Bool
    /// #69: for each tank picked at meal time, the pumps that competed for
    /// it, best first (the order the planner would take them). The view
    /// model checks a few of these for food, then plans again.
    var mealWindowCandidateIDs: [[UUID]] = []
}

/// One station or buffered stop, already copied off `MKMapItem`.
private struct FuelSelectionStation: Sendable {
    var id: UUID
    var name: String
    var latitude: Double
    var longitude: Double
    var distance: CLLocationDistance
    var detour: CLLocationDistance
    var key: String
    var isGas: Bool
}

private struct FuelSelectionWaypoint: Sendable {
    var id: UUID
    var name: String
    var latitude: Double
    var longitude: Double
    var isGasFill: Bool
    var isOvernight: Bool
    /// An Overnight with gas close by on the route, so a Fill (#61).
    var overnightHasGas: Bool
    var key: String
}

/// Everything Select recommended needs, captured after the spinner yields.
private struct FuelSelectionInput: Sendable {
    var stations: [FuelSelectionStation]
    var existingFuelStops: [FuelSelectionStation]
    var existingRows: [FuelPlanRow]
    var buffered: [FuelSelectionStation]
    var pastRangeIDs: Set<UUID>
    var pastRangeKeys: Set<String>
    var waypoints: [FuelSelectionWaypoint]
    var queries: [AlongRouteQuery]
    var polylines: [[CLLocationCoordinate2D]]
    /// `routeGeometryGeneration` of `polylines`. Distances belong to this
    /// corridor only; a newer route must not keep them.
    var corridorGeneration: Int
    var tank: CLLocationDistance
    var totalDistance: CLLocationDistance
    var totalTravelTime: TimeInterval
    var departure: Date?
    var foodIDs: Set<UUID>
    var unsearched: [CLLocationDistance]
    var drivesOnRight: Bool
    var replan: Bool
    var hasLegs: Bool
    var countsGasFills: Bool
    var showsGap: Bool
    var driveLegs: [FuelStopRidingTime.Leg]
    var usesMetric: Bool
    /// Meal ETAs for the plan: riding time plus stop allowances (#64).
    var clock: RideClock?
}

private enum FuelPlacement: Sendable {
    case keep(UUID)
    case insert(UUID)
}

/// The route list, the fuel rows, and the cached distances, ready to assign.
private struct FuelSelectionOutput: Sendable {
    var didReplan: Bool
    var hasInserts: Bool
    /// Legs are about to be replaced, so the published fuel rows are cleared.
    var clearFuel: Bool
    var poolIDs: [UUID]
    var recommendedIDs: [UUID]
    var draft: FuelPlanDraft
    var placements: [FuelPlacement]
    var keptBufferedIDs: [UUID]
    var distances: [UUID: CLLocationDistance]
    /// Corridor generation `distances` were projected onto.
    var corridorGeneration: Int
    var onRouteKeys: Set<String>
    var fuelPlanKeys: Set<String>
    var onRouteGasDistances: [CLLocationDistance]
    var visibleEntryIDs: [String]
    var planHasGap: Bool
    /// Titles and mile marks for the rows this result shows. Empty when the
    /// published fuel list is cleared with the insert.
    var labels: FuelRowLabelSet
}

/// What a fuel-range commit restarts. File-level so a nonisolated helper can
/// return it; a type nested in the main-actor view model would be isolated too.
enum PlanRestart: Equatable {
    case route
    case gas
}

/// What a settled departure change does. File-level so a nonisolated helper
/// can return it. `.local` re-picks stops and weather without a new search.
enum DepartureRestart: Equatable {
    case route
    case gas
    case local

    var logName: String {
        switch self {
        case .route: return "route"
        case .gas: return "gas"
        case .local: return "local"
        }
    }
}

/// What the sheet is allowed to say about gas. `empty` is the only state
/// that may read "no gas stations". `failed` is a load error with a retry.
enum GasLoadState: Equatable {
    case pending
    case loaded
    case empty
    case failed

    var logName: String {
        switch self {
        case .pending: return "pending"
        case .loaded: return "loaded"
        case .empty: return "empty"
        case .failed: return "failed"
        }
    }
}

/// A dry stretch the planner can name: the last gas still inside the tank,
/// and the next station (or the destination) past it.
struct FuelGap: Equatable {
    var fromMeters: CLLocationDistance
    var toMeters: CLLocationDistance
    var rangeMeters: CLLocationDistance

    var warning: String {
        Self.warning(fromMeters: fromMeters, toMeters: toMeters, rangeMeters: rangeMeters)
    }

    /// "No fuel for 274 mi, fill up here. No gas between mile 2,328 and 2,602, beyond your 170 mi range".
    /// Digits are grouped so the sentence matches the rider-facing copy.
    static func warning(
        fromMeters: CLLocationDistance,
        toMeters: CLLocationDistance,
        rangeMeters: CLLocationDistance,
        usesMetric: Bool = AppSettings.usesMetricUnits
    ) -> String {
        let unitMeters: CLLocationDistance = usesMetric ? 1_000 : AppSettings.metersPerMile
        let unitName = usesMetric ? "kilometer" : "mile"
        let unitAbbrev = usesMetric ? "km" : "mi"
        let from = Int((fromMeters / unitMeters).rounded())
        let to = Int((toMeters / unitMeters).rounded())
        let span = abs(to - from)
        let range = max(Int((rangeMeters / unitMeters).rounded()), 0)
        // FUEL-8: lead with what the rider does about it.
        return "No fuel for \(grouped(span)) \(unitAbbrev), fill up here. No gas between \(unitName) \(grouped(from)) and \(grouped(to)), beyond your \(grouped(range)) \(unitAbbrev) range"
    }

    private static func grouped(_ value: Int) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US")
        formatter.usesGroupingSeparator = true
        return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }
}

/// Accessibility values XCUITest reads on a recommended fuel row.
struct RecommendedFuelAccessibility: Equatable {
    var identifier: String
    /// "Fuel stop N: Name, caption". Contains both "Fuel stop" and the name.
    var label: String
    /// "Fuel stop N: Name", shown on the row and inside `label`.
    var title: String
    /// Riding caption shown under the title. Paired with `title` so a row
    /// never mixes a fuel-stop number with the generic miles line.
    var caption: String
}

/// Title and caption for one fuel row, published together.
struct FuelRowLabel: Equatable, Sendable {
    var title: String
    var caption: String
    var accessibilityLabel: String
    var identifier: String
    var pastFullTank: Bool
    /// FUEL-9: "Tight leg: 86 mi, fill up here" when the leg after this
    /// stop is past the reserve but inside the tank.
    var tightLeg: String? = nil
}

/// Lookup by stop id and by coordinate key. One value is replaced at a time
/// so every row sees the same titles and mile marks.
struct FuelRowLabelSet: Equatable, Sendable {
    var byID: [UUID: FuelRowLabel] = [:]
    var byKey: [String: FuelRowLabel] = [:]

    func label(id: UUID, key: String) -> FuelRowLabel? {
        byID[id] ?? byKey[key]
    }
}

/// Visible fuel rows and the labels those rows draw. One value, so a list
/// update cannot show a fuel-stop number with another row's mile caption.
/// Quiet undo chip after a food stop (fuel-pair row or pin) or a ride
/// highlight (list row or star pin) is added.
struct FoodStopUndo: Equatable {
    let waypointID: UUID
    let name: String
    /// The added stop is a ride highlight (H-3). Same banner, its own ids.
    var isHighlight = false
}

/// The line under the map after a road-pick via: the distance and time
/// delta, or why the press was not kept.
struct RoadPickToast: Equatable {
    var id = UUID()
    var message: String
    var offersUndo: Bool
    var viaID: UUID?
}

/// Route, fuel list, lodging, highlights, suggestions, and the twisty
/// note from before a road-pick via was committed. A replan clears lodging
/// and suggestions before the via is accepted. Undo and a rejected via
/// assign this back; they do not ask MapKit again.
struct RoadPickSnapshot {
    var waypoints: [Waypoint]
    var legs: [MKRoute]
    var corridor: [[CLLocationCoordinate2D]]
    var fuelStops: [SuggestedStop]
    var fuelPlanEntries: [FuelPlanEntry]
    var gasStations: [SuggestedStop]
    var travelSideGasStations: [SuggestedStop]
    var fuelFoodStops: [FuelFoodStop]
    var hasFuelGap: Bool
    var gasLoadState: GasLoadState
    var gasCoverageTrusted: Bool
    var pairedFuelStopIDs: Set<UUID>
    var acrossDividedHighwayGasIDs: Set<UUID>
    var presentation: FuelListPresentation
    var distanceMeters: CLLocationDistance
    var travelSeconds: TimeInterval
    var line: [CLLocationCoordinate2D]
    var hotelEvenings: [HotelEveningPlan]
    var plannedLodgingEvenings: [HotelAlongRoute.Evening]
    var hotelClockStops: [RideClock.Stop]
    var hotelClockZones: RideClock.Zones
    var hotelLoadFailed: Bool
    var rideHighlights: [SuggestedStop]
    var suggestedStops: [SuggestedStop]
    var twistyLimitationNote: String?
}

struct FuelListPresentation {
    var visibleEntries: [FuelPlanEntry] = []
    var labels: FuelRowLabelSet = FuelRowLabelSet()
}

/// One row of the fuel list: an in-range recommendation, the named gap that
/// follows it, or the next station marked past the tank.
enum FuelPlanEntry: Identifiable {
    case recommended(SuggestedStop)
    case gap(FuelGap)
    case pastRange(SuggestedStop)

    var id: String {
        switch self {
        case .recommended(let stop):
            return "rec-\(stop.id.uuidString)"
        case .gap(let gap):
            return "gap-\(Int(gap.fromMeters.rounded()))-\(Int(gap.toMeters.rounded()))"
        case .pastRange(let stop):
            return "past-\(stop.id.uuidString)"
        }
    }
}

/// In-range fuel stops, plus the inline gap and past-range rows around them.
struct FuelPlan {
    var stops: [SuggestedStop]
    var entries: [FuelPlanEntry]
    var hasGap: Bool
    /// See `FuelPlanDraft.mealWindowCandidateIDs`.
    var mealWindowCandidateIDs: [[UUID]] = []
}

@MainActor
@Observable
final class RoutePlannerViewModel: NSObject, CLLocationManagerDelegate {

    // MARK: - Published state

    /// Ordered ride: first = start, last = destination, middle = stops.
    var waypoints: [Waypoint] = [] {
        didSet {
            rebuildDistanceCache()
            syncDisclosureRide()
            lookUpWaypointZones()
        }
    }

    /// Planning list scrolls to this stop after the rider adds one, and when
    /// a sidebar pin or row selects it. Nil until a stop is inserted or chosen.
    var scrollToWaypointID: UUID?

    /// Row the sidebar paints as selected. Nil on iPhone and iPad portrait,
    /// where taps do not call the focus helpers below.
    var highlightedStopID: UUID?

    /// Bumped when a sidebar row should center the map. `mapCenterCoordinate`
    /// is the target. The phone and portrait layouts never read the token.
    private(set) var mapCenterToken = 0
    private(set) var mapCenterCoordinate: CLLocationCoordinate2D?

    /// Intermediate stops only. Start and destination are not stops
    /// (Apple/Google Maps). A ride of start + 5 mids + end is 5 stops.
    /// A road-pick via is not a stop.
    var intermediateStopCount: Int {
        guard roadPickEnabled else { return max(0, waypoints.count - 2) }
        return waypoints.dropFirst().dropLast().filter { !$0.isRoadPickVia }.count
    }

    /// Route-list title. Uses "stops" for the intermediate count only.
    var routeStopsTitle: String {
        switch intermediateStopCount {
        case 0: return "Route"
        case 1: return "Route (1 stop)"
        default: return "Route (\(intermediateStopCount) stops)"
        }
    }

    /// Buffered gas and hotel Apply buttons. One stop is singular.
    static func applyStopsLabel(count: Int) -> String {
        switch count {
        case 1: return "Apply 1 stop"
        default: return "Apply \(count) stops"
        }
    }

    /// Pin tap in the sidebar layout. Scrolls the row into view and paints it.
    /// Does not move the camera — the pin is already on screen.
    func highlightListedStop(id: UUID) {
        highlightedStopID = id
        scrollToWaypointID = id
    }

    /// Sidebar row tap. Highlights the row and asks the map to center on it.
    func focusListedStop(id: UUID, coordinate: CLLocationCoordinate2D) {
        highlightListedStop(id: id)
        guard coordinate.isValidLocation else { return }
        mapCenterCoordinate = coordinate
        mapCenterToken += 1
    }

    /// The rider's most recent known coordinate, used to auto-seed the ride
    /// start. `nil` until a location fix arrives (or if permission is denied).
    private(set) var currentLocation: CLLocationCoordinate2D?

    /// One MKRoute per leg (waypoint i -> waypoint i+1).
    var legs: [MKRoute] = [] {
        didSet {
            noteRouteGeometryChanged()
            rebuildDriveLegCache()
            rebuildDistanceCache()
            refreshPublishedRideDays()
        }
    }

    /// The legs to hand to Apple or Google Maps. Empty while a replan runs,
    /// so edited stops are never shaped along the old line.
    var handoffLegs: [MKRoute] { isCalculating ? [] : legs }

    /// Polyline length and drive time for the current legs. Rebuilt when
    /// `legs` changes. Row captions read this instead of walking the polyline.
    private var cachedDriveLegs: [FuelStopRidingTime.Leg] = []

    /// Recommended stops for the currently selected category.
    var suggestedStops: [SuggestedStop] = [] {
        didSet { rebuildDistanceCache() }
    }

    var selectedCategory: StopCategory = .gas
    var isCalculating = false {
        didSet { publishFuelPlanSnapshot() }
    }
    /// Rider-facing line under the route spinner so a long Twisty plan
    /// doesn't look frozen.
    var calculationStatus: String?
    /// True while the tank-interval gas search is in flight.
    var isSearchingGas = false {
        didSet { publishFuelPlanSnapshot() }
    }
    var isLoadingSuggestions = false
    var errorMessage: String?

    /// Gas stops the rider has checked but not applied. The recommendation
    /// list stays put until `applyBufferedGasStops()`.
    private(set) var bufferedGasStops: [SuggestedStop] = [] {
        didSet { rebuildDistanceCache() }
    }

    /// Which gas, food, and highlights sections are open on this ride.
    /// Replacing the route clears it. A replan of the same ends does not.
    var listDisclosure = ListDisclosureMemory()

    /// Food the rider has already put on the route. The food list starts
    /// collapsed once one of these is still a waypoint.
    var appliedFoodKeys = Set<String>()

    /// Origin and destination of the ride `listDisclosure` belongs to.
    private var disclosureRideKey: String?

    /// Rider's fuel range in meters (default ~100 miles).
    var fuelRangeMeters: CLLocationDistance = 160_900 {
        didSet { publishFuelPlanSnapshot() }
    }

    /// How routes are biased — fastest, avoiding highways, scenic, or twisty.
    var routeStyle: RouteStyle = .fastest

    /// Set when Twisty could not beat Fastest on a leg. Nil for other styles,
    /// and nil when every leg found a curvier corridor. Surfaced in the
    /// summary so a Fastest-shaped line is never silently labeled Twisty.
    private(set) var twistyLimitationNote: String?

    /// Routed legs keyed by endpoints + style, so adding a stop does not
    /// re-probe pairs that did not change.
    private var legCache: [TwistyLegCacheKey: CachedLeg] = [:]

    /// Polyline of the last successful plan. Fuel stops that sit on it are
    /// stitched with one directions request instead of a via cascade.
    /// Suggestion distances project onto this copy, which was read on the
    /// main actor. A later `MKPolyline` read can come back empty and would
    /// otherwise label every stop "~0 ft from start".
    ///
    /// Stored as its own coordinate buffers. The caller's array, and any
    /// `MKPolyline` built from it, must not be able to change these vertices
    /// while a background measurement is reading them.
    var plannedCorridor: [[CLLocationCoordinate2D]] {
        get { corridorStorage }
        set {
            corridorStorage = Self.snapshotPolylines(newValue)
            noteRouteGeometryChanged()
            rebuildDistanceCache()
        }
    }

    private var corridorStorage: [[CLLocationCoordinate2D]] = []

    /// Route geometry for "miles from start". Prefer the corridor captured
    /// when the route was published. Read the live legs only when that
    /// cache has no segment.
    private var suggestionRoutePolylines: [[CLLocationCoordinate2D]] {
        if plannedCorridor.contains(where: { $0.count > 1 }) {
            return plannedCorridor
        }
        return legs.map { RouteGeometry.coordinates(of: $0.polyline) }
    }

    private var suggestionService = StopSuggestionService()

    /// Live MapKit directions, or the canned provider for `-UITestStubServices`.
    private let directionsProvider: any DirectionsProviding

    /// Set only for UI tests. Replaces corridor `MKLocalSearch`.
    private let stopSearchOverride: (any StopSearching)?

    /// Set only for UI tests. Replaces the place-search field's `MKLocalSearch`.
    private let placeSearchOverride: (any PlaceSearching)?

    /// Rides the rider has saved on this device, most recent first.
    private(set) var savedRoutes: [SavedRoute] = []
    private let savedRouteStore = SavedRouteStore()

    /// Named groups of riders this device shares rides with.
    private(set) var riderGroups: [RiderGroup] = []
    private let riderGroupStore = RiderGroupStore()

    /// History of rides the rider has sent to navigation.
    private let rideLogStore = RideLogStore()

    /// Owned by the view model (NOT the view) so it isn't recreated and
    /// deallocated every time SwiftUI rebuilds the view hierarchy.
    private let locationManager = CLLocationManager()

    /// The in-flight route recalculation. Each new plan cancels the previous
    /// one; otherwise two overlapping recalculations (e.g. two stops added
    /// quickly) can interleave, and the slower one — computed from an older
    /// waypoint list — can finish last and overwrite the newer results.
    private var routeTask: Task<Void, Never>?

    /// Gas search started on its own (fuel-range commit after the line is
    /// already drawn). Cancelled together with `routeTask` so a mid-plan
    /// tweak cannot leave two searches writing the station list.
    private var gasTask: Task<Void, Never>?

    /// Category-chip search. Cancelled when the rider switches chips so a
    /// slow empty result cannot land after the next search.
    private var suggestionTask: Task<Void, Never>?
    private var suggestionGeneration = 0

    /// Lodging search for the evening window. Cancelled with the route so a
    /// replaced line cannot publish hotels for the line it replaced.
    private var hotelTask: Task<Void, Never>?
    private var hotelGeneration = 0

    /// Gas stations held across a hotel Apply. A failed or empty follow-up
    /// search puts these back instead of leaving the ride with no pumps.
    private var preservedFuelPool: [SuggestedStop]?

    /// Bumped whenever a route plan is replaced. A superseded calculation
    /// must not clear `isCalculating` or publish legs. Readable so a test
    /// can prove Apply schedules one replan.
    private(set) var calculatingGeneration = 0

    /// Bumped whenever a gas search is replaced. A superseded search must
    /// not publish an empty station list or drop `isSearchingGas`.
    private var gasGeneration = 0

    /// Style of the last line that published, and how many publishes have
    /// landed. A cached leg can finish before the replan banner is readable.
    /// The sheet keeps both on an element that is not inside the lazy list.
    private(set) var lastCompletedReplanStyle: String = ""
    private(set) var lastCompletedReplanGeneration: Int = 0

    /// Ride order, joined by `|`. `none` when there are no waypoints.
    /// Apply replaces `waypoints` before `scheduleRecalculation`, so this
    /// string already contains the new stop while
    /// `lastCompletedReplanGeneration` is still the previous line.
    var committedWaypointMarker: String {
        let names = waypoints.map(\.name).joined(separator: "|")
        return names.isEmpty ? "none" : names
    }

    /// Distinct from "searching". Only `.empty` may say there are no stations.
    /// A cancel leaves this alone (the replacement search owns the screen).
    private(set) var gasLoadState: GasLoadState = .pending {
        didSet { publishFuelPlanSnapshot() }
    }

    /// Shown when MapKit throttles or every sample errors. Not an empty corridor.
    nonisolated static let gasLoadFailedCopy = "Couldn't load gas — tap to retry"

    /// Cancels any in-flight route or gas work and starts one fresh route plan.
    ///
    /// `preservingFuel` is the hotel Apply path. The overnight stop is
    /// inserted into the line, and the pumps already found stay on the list
    /// so the replan can check them per leg instead of flashing an empty
    /// tank and a false "Past your range" on the hotel.
    private func scheduleRecalculation(refreshingSuggestions: Bool = true, preservingFuel: Bool = false) {
        calculatingGeneration += 1
        gasGeneration += 1
        let calcGen = calculatingGeneration
        let gasGen = gasGeneration
        gasTask?.cancel()
        routeTask?.cancel()
        suggestionTask?.cancel()
        hotelTask?.cancel()
        hotelGeneration += 1
        isSearchingHotels = false
        isCalculating = true
        // The cancelled search's defer will not clear this flag (its
        // generation no longer matches), so clear it here. Geometry is
        // running; the empty-state copy keys off `isCalculating`.
        if preservingFuel {
            preservedFuelPool = gasStations
        } else {
            preservedFuelPool = nil
            isSearchingGas = false
            gasLoadState = .pending
            invalidateFuelCoverage()
        }
        weatherTask?.cancel()
        showsReplanProgress = false
        replanStepDetail = nil
        replanProgressTask?.cancel()
        let replanningExistingLine = !legs.isEmpty
        calculationStatus = Self.routeReplanStatus(style: routeStyle)
        // The old pumps belong to the line being replaced. Clear them now
        // so the list cannot keep showing the previous style's stops.
        // Hotel Apply keeps them and re-checks each leg after the new line.
        if replanningExistingLine {
            twistyLimitationNote = nil
            hotelEvenings = []
            hotelLoadFailed = false
            if !preservingFuel {
                fuelFoodStops = []
                pairedFuelStopIDs = []
                mutateFuelList {
                    fuelStops = []
                    fuelPlanEntries = []
                    hasFuelGap = false
                }
            }
            let generation = calculatingGeneration
            replanProgressTask = Task { await self.noteReplanIfStillRunning(generation: generation) }
        }
        routeTask = Task {
            await recalculateRoute(
                refreshingSuggestions: refreshingSuggestions,
                calcGen: calcGen,
                gasGen: gasGen
            )
        }
    }

    /// Cancels in-flight gas (and a route task still in its gas tail) and
    /// starts one search on the line already drawn.
    ///
    /// The previous task is cancelled before the replacement is stored, so
    /// the owner that is allowed to publish is never a task we just cancelled.
    private func scheduleGasSearch() {
        gasGeneration += 1
        let gasGen = gasGeneration
        routeTask?.cancel()
        gasTask?.cancel()
        suggestionTask?.cancel()
        isSearchingGas = true
        gasLoadState = .pending
        invalidateFuelCoverage()
        gasLog.info("gas owner gen=\(gasGen, privacy: .public) start")
        gasTask = Task { await refreshGasStations(generation: gasGen) }
    }

    /// Reruns gas for the line already on screen. Does not redraw the route.
    func retryGasSearch() {
        guard !legs.isEmpty, !isCalculating else { return }
        scheduleGasSearch()
    }

    /// One lodging lookup for the line already drawn. A newer route or a
    /// newer target time bumps `hotelGeneration` and this run publishes nothing.
    /// Build 9 leaves the feature off, so a finished route does not search.
    private func scheduleHotelSearch() {
        guard FeatureFlags.hotelsAlongRoute, proUnlocked else { return }
        hotelGeneration += 1
        let generation = hotelGeneration
        hotelTask?.cancel()
        hotelTask = Task { await refreshHotels(generation: generation) }
    }

    /// Suggests hotels at each evening's clock point. Five miles off the
    /// route first; one widen to fifteen when that window is empty. UI tests
    /// publish nothing so the stub ride does not call MapKit.
    private func refreshHotels(generation: Int) async {
        guard FeatureFlags.hotelsAlongRoute else { return }
        guard generation == hotelGeneration, !Task.isCancelled else { return }
        if UITestStubLaunch.isEnabled {
            plannedLodgingEvenings = UITestFixture.stubPlannedEvenings(overnightDistances: overnightDistancesAlongRoute())
            refreshPublishedRideDays()
            hotelEvenings = UITestFixture.stubHotelEvenings()
            hotelLoadFailed = false
            isSearchingHotels = false
            return
        }
        let driveLegs = cachedDriveLegs
        let polylines = plannedCorridor
        let target = hotelTargetMinutes
        let departureMinutes = HotelAlongRoute.minutes(from: Self.departureOverride ?? effectiveDeparture)
        let clockStops = rideClockStops(includingFuelStops: true)
        hotelClockStops = clockStops
        hotelClockZones = routeZones
        let evenings = HotelAlongRoute.evenings(
            legs: driveLegs,
            overnightDistances: overnightDistancesAlongRoute(),
            departureMinutes: departureMinutes,
            targetMinutes: target,
            stops: clockStops,
            zones: hotelClockZones
        )
        plannedLodgingEvenings = evenings
        refreshPublishedRideDays()
        guard generation == hotelGeneration, !Task.isCancelled else { return }
        guard !evenings.isEmpty, !polylines.isEmpty else {
            hotelEvenings = []
            hotelLoadFailed = false
            isSearchingHotels = false
            return
        }

        isSearchingHotels = true
        hotelLoadFailed = false
        defer {
            if generation == hotelGeneration {
                isSearchingHotels = false
            }
        }

        var published: [HotelEveningPlan] = []
        var anyFailure = false
        for evening in evenings {
            guard generation == hotelGeneration, !Task.isCancelled else { return }
            guard let center = RouteGeometry.coordinate(
                atDistance: evening.targetDistance,
                alongPolylines: polylines
            ) else {
                published.append(emptyHotelPlan(evening, targetMinutes: target))
                continue
            }

            let nearStops = await suggestionService.findLodging(
                near: center,
                radiusMeters: HotelAlongRoute.nearRadiusMeters,
                alongPolylines: polylines
            )
            guard generation == hotelGeneration, !Task.isCancelled else { return }
            let measuredNear = measuredLodging(nearStops ?? [], evening: evening, legs: driveLegs, polylines: polylines)
            let nearCandidates = hotelCandidates(
                from: measuredNear,
                dayStartDistance: evening.dayStartDistance,
                departureMinutes: evening.departureMinutes,
                legs: driveLegs
            )
            var selection = HotelAlongRoute.select(near: nearCandidates, far: [], targetMinutes: target)
            var pool = measuredNear
            var farCandidates: [HotelAlongRoute.Candidate] = []
            var lookedUp = nearStops != nil
            if selection.keys.isEmpty {
                let farStops = await suggestionService.findLodging(
                    near: center,
                    radiusMeters: HotelAlongRoute.farRadiusMeters,
                    alongPolylines: polylines
                )
                guard generation == hotelGeneration, !Task.isCancelled else { return }
                lookedUp = lookedUp || farStops != nil
                let measuredFar = measuredLodging(farStops ?? [], evening: evening, legs: driveLegs, polylines: polylines)
                farCandidates = hotelCandidates(
                    from: measuredFar,
                    dayStartDistance: evening.dayStartDistance,
                    departureMinutes: evening.departureMinutes,
                    legs: driveLegs
                )
                selection = HotelAlongRoute.select(near: [], far: farCandidates, targetMinutes: target)
                pool = measuredFar
            }
            if !lookedUp {
                anyFailure = true
                published.append(emptyHotelPlan(evening, targetMinutes: target))
                continue
            }
            if let plan = hotelPlan(
                dayNumber: evening.dayNumber,
                dayStartDistance: evening.dayStartDistance,
                departureMinutes: evening.departureMinutes,
                pool: pool,
                widened: selection.widened,
                targetMinutes: target,
                legs: driveLegs
            ) {
                published.append(plan)
            } else {
                published.append(emptyHotelPlan(evening, targetMinutes: target))
            }
        }

        guard generation == hotelGeneration, !Task.isCancelled else { return }
        hotelEvenings = published
        hotelLoadFailed = published.isEmpty && anyFailure
    }

    /// Every evening the ride reaches, including one whose lookup failed.
    /// A missing day is how the next night's hotels disappeared after Apply.
    /// Options and captions for one evening from measured places: the ones
    /// inside the hotel window, closest to hotel time first, with arrivals
    /// from the current clock stops. Nil when none is inside the window.
    private func hotelPlan(
        dayNumber: Int,
        dayStartDistance: CLLocationDistance,
        departureMinutes: Int,
        pool: [SuggestedStop],
        widened: Bool,
        targetMinutes: Int,
        legs: [FuelStopRidingTime.Leg]
    ) -> HotelEveningPlan? {
        let candidates = hotelCandidates(
            from: pool,
            dayStartDistance: dayStartDistance,
            departureMinutes: departureMinutes,
            legs: legs
        )
        let selection = widened
            ? HotelAlongRoute.select(near: [], far: candidates, targetMinutes: targetMinutes)
            : HotelAlongRoute.select(near: candidates, far: [], targetMinutes: targetMinutes)
        var byKey: [String: SuggestedStop] = [:]
        for stop in pool {
            let key = HotelAlongRoute.placeKey(name: stop.name, latitude: stop.latitude, longitude: stop.longitude)
            if byKey[key] == nil {
                byKey[key] = stop
            }
        }
        let chosen = describedLodging(selection.keys.compactMap { byKey[$0] })
        guard !chosen.isEmpty else { return nil }
        var captions: [UUID: String] = [:]
        for stop in chosen {
            let key = HotelAlongRoute.placeKey(name: stop.name, latitude: stop.latitude, longitude: stop.longitude)
            guard let candidate = candidates.first(where: { $0.key == key }) else { continue }
            captions[stop.id] = HotelAlongRoute.arrivalCaption(
                arrivalMinutes: candidate.arrivalMinutes,
                detourMeters: candidate.detourMeters,
                fartherOff: selection.widened && candidate.detourMeters > HotelAlongRoute.nearRadiusMeters
            )
        }
        return HotelEveningPlan(
            dayNumber: dayNumber,
            dayStartDistance: dayStartDistance,
            departureMinutes: departureMinutes,
            options: chosen,
            captions: captions,
            widened: selection.widened,
            emptyMessage: nil,
            pool: pool
        )
    }

    private func emptyHotelPlan(
        _ evening: HotelAlongRoute.Evening,
        targetMinutes: Int
    ) -> HotelEveningPlan {
        HotelEveningPlan(
            dayNumber: evening.dayNumber,
            dayStartDistance: evening.dayStartDistance,
            departureMinutes: evening.departureMinutes,
            options: [],
            widened: false,
            emptyMessage: HotelAlongRoute.emptyMessage(targetMinutes: targetMinutes)
        )
    }

    /// Projects each place onto the planned line. Stops that cannot be
    /// measured are dropped rather than shown at 6:00 PM and 0 mi.
    private func measuredLodging(
        _ stops: [SuggestedStop],
        evening: HotelAlongRoute.Evening,
        legs: [FuelStopRidingTime.Leg],
        polylines: [[CLLocationCoordinate2D]]
    ) -> [SuggestedStop] {
        stops.compactMap { stop in
            guard let measurement = HotelAlongRoute.measurement(
                of: stop.coordinate,
                alongPolylines: polylines,
                legs: legs,
                dayStartDistance: evening.dayStartDistance,
                departureMinutes: evening.departureMinutes,
                stops: hotelClockStops,
                hotelMinutes: hotelTargetMinutes,
                zones: hotelClockZones
            ) else { return nil }
            var copy = stop
            copy.distanceAlongRoute = measurement.distanceAlongRoute
            copy.detourMeters = measurement.detourMeters
            return copy
        }
    }

    /// Arrival minutes are riding time from that morning's clock, not a
    /// clock invented for the place.
    private func hotelCandidates(
        from stops: [SuggestedStop],
        dayStartDistance: CLLocationDistance,
        departureMinutes: Int,
        legs: [FuelStopRidingTime.Leg]
    ) -> [HotelAlongRoute.Candidate] {
        stops.compactMap { stop in
            guard stop.distanceAlongRoute.isFinite, stop.detourMeters.isFinite else { return nil }
            let arrival = HotelAlongRoute.arrivalMinutes(
                atDistance: stop.distanceAlongRoute,
                legs: legs,
                dayStartDistance: dayStartDistance,
                departureMinutes: departureMinutes,
                stops: hotelClockStops,
                hotelMinutes: hotelTargetMinutes,
                zones: hotelClockZones
            )
            return HotelAlongRoute.Candidate(
                key: HotelAlongRoute.placeKey(
                    name: stop.name,
                    latitude: stop.latitude,
                    longitude: stop.longitude
                ),
                name: stop.name,
                arrivalMinutes: arrival,
                detourMeters: stop.detourMeters,
                distanceAlongRoute: stop.distanceAlongRoute
            )
        }
    }

    /// Caption for one hotel row. Stored text wins. A missing caption is
    /// recomputed from the place's mile mark, never from the target clock.
    func hotelCaption(for stop: SuggestedStop, in evening: HotelEveningPlan) -> String {
        if let stored = evening.captions[stop.id], !stored.isEmpty {
            return stored
        }
        let arrival = HotelAlongRoute.arrivalMinutes(
            atDistance: stop.distanceAlongRoute,
            legs: cachedDriveLegs,
            dayStartDistance: evening.dayStartDistance,
            departureMinutes: evening.departureMinutes,
            stops: hotelClockStops,
            hotelMinutes: hotelTargetMinutes,
            zones: hotelClockZones
        )
        return HotelAlongRoute.arrivalCaption(
            arrivalMinutes: arrival,
            detourMeters: stop.detourMeters,
            fartherOff: evening.widened && stop.detourMeters > HotelAlongRoute.nearRadiusMeters
        )
    }

    /// Apple Maps prose only. A hotel with no published sentence stays blank.
    private func describedLodging(_ stops: [SuggestedStop]) -> [SuggestedStop] {
        stops.map { stop in
            guard stop.placeDescription == nil else { return stop }
            guard let text = PlaceDescriptionReader.appleMapsText(from: stop.mapItem) else { return stop }
            return stop.withPlaceDescription(text)
        }
    }

    /// Stops on the plan that count toward clock predictions (#64): every
    /// intermediate waypoint except an Overnight (it ends the day), plus the
    /// recommended fuel stops when `includingFuelStops`. A rider-added gas
    /// station is a fuel stop; anything else is a plain waypoint.
    func rideClockStops(includingFuelStops: Bool) -> [RideClock.Stop] {
        var stops: [RideClock.Stop] = []
        if waypoints.count > 2, cachedDriveLegs.count + 1 == waypoints.count {
            for index in 1..<(waypoints.count - 1)
                where !waypoints[index].isOvernight && !waypoints[index].isRoadPickVia {
                let waypoint = waypoints[index]
                let kind: RideClock.StopKind
                if waypoint.isGasFill {
                    kind = .fuel(hasFood: false)
                } else if appliedFoodKeys.contains(Self.coordinateKey(waypoint.coordinate)) {
                    kind = .food
                } else {
                    kind = .waypoint
                }
                stops.append(RideClock.Stop(distance: waypointDistance(at: index), kind: kind))
            }
        }
        guard includingFuelStops else { return stops }
        let withFood = fuelStopIDsWithFood
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        for stop in fuelStops {
            let distance = distanceFromStart(of: stop)
            guard distance.isFinite,
                  !stops.contains(where: { abs($0.distance - distance) <= tolerance }) else { continue }
            stops.append(RideClock.Stop(
                distance: distance,
                kind: .fuel(hasFood: withFood.contains(stop.id))
            ))
        }
        return stops
    }

    /// Recommended fuel stops with food close by: the food-pairing results,
    /// plus any pump the gas search already knew had food.
    private var fuelStopIDsWithFood: Set<UUID> {
        Set(fuelFoodStops.filter { !$0.nearbyFood.isEmpty }.map(\.id)).union(gasStopsWithFood)
    }

    /// The clock fuel planning reads meal ETAs from: the departure clock,
    /// then the Morning start at each later riding day, with the rider's
    /// waypoints as stops. The planner adds its own picks as it goes.
    private func fuelPlanningClock() -> RideClock? {
        guard !cachedDriveLegs.isEmpty else { return nil }
        let departure = HotelAlongRoute.minutes(from: Self.departureOverride ?? effectiveDeparture)
        var dayStarts = [RideClock.DayStart(distance: 0, minutes: departure)]
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        let laterDays = rideDays.dropFirst().map(\.startDistance) + overnightDistancesAlongRoute()
        for distance in laterDays.sorted() where distance > tolerance {
            guard !dayStarts.contains(where: { abs($0.distance - distance) <= tolerance }) else { continue }
            dayStarts.append(RideClock.DayStart(distance: distance, minutes: HotelAlongRoute.morningDepartureMinutes))
        }
        return RideClock(
            legs: cachedDriveLegs,
            dayStarts: dayStarts,
            stops: rideClockStops(includingFuelStops: false),
            hotelMinutes: FeatureFlags.hotelsAlongRoute ? hotelTargetMinutes : nil,
            zones: routeZones
        )
    }

    /// Polyline length from the origin to each overnight stop. Matches the
    /// riding-time legs, so the next morning starts where the caption does.
    ///
    /// `fillUpsOnly` keeps just the Overnights that reset the tank
    /// (`overnightIsFillUp`): the ones fuel math may treat as a fresh start.
    private func overnightDistancesAlongRoute(fillUpsOnly: Bool = false) -> [CLLocationDistance] {
        waypoints.enumerated().compactMap { index, waypoint in
            guard waypoint.isOvernight, !fillUpsOnly || overnightIsFillUp(at: index) else { return nil }
            if cachedDriveLegs.count + 1 == waypoints.count {
                return cachedDriveLegs.prefix(index).reduce(0) { $0 + max(0, $1.distanceMeters) }
            }
            let cache = distanceAlongRouteCache
            if cache.generation == routeGeometryGeneration, let distance = cache.distances[waypoint.id] {
                return distance
            }
            return nil
        }
    }

    /// Fuel-range drag ended. One cancel, one restart: the route if it is
    /// still being drawn, otherwise a single gas search at the new range.
    func commitFuelRange() {
        guard waypoints.count >= 2 else { return }
        switch Self.planRestartForFuelRangeChange(isCalculating: isCalculating) {
        case .route:
            scheduleRecalculation()
        case .gas:
            scheduleGasSearch()
        }
    }

    /// While the line is still calculating, a tank change restarts that plan
    /// once so its gas tail uses the new range. After the line exists, only
    /// the gas search restarts.
    nonisolated static func planRestartForFuelRangeChange(isCalculating: Bool) -> PlanRestart {
        isCalculating ? .route : .gas
    }

    /// "No gas stations" only after a search that actually returned and found
    /// zero. Calculating, searching, cancelled, and failed stay off this copy.
    var showsNoGasStationsMessage: Bool {
        Self.shouldShowNoGasStations(
            loadState: gasLoadState,
            isCalculating: isCalculating,
            isSearchingGas: isSearchingGas,
            gasStationCount: gasStations.count,
            fuelStopCount: fuelStops.count
        )
    }

    var showsGasLoadFailed: Bool {
        Self.shouldShowGasLoadFailed(
            loadState: gasLoadState,
            isCalculating: isCalculating,
            isSearchingGas: isSearchingGas
        )
    }

    nonisolated static func shouldShowNoGasStations(
        loadState: GasLoadState,
        isCalculating: Bool,
        isSearchingGas: Bool,
        gasStationCount: Int,
        fuelStopCount: Int
    ) -> Bool {
        loadState == .empty
            && !isCalculating
            && !isSearchingGas
            && gasStationCount == 0
            && fuelStopCount == 0
    }

    nonisolated static func shouldShowGasLoadFailed(
        loadState: GasLoadState,
        isCalculating: Bool,
        isSearchingGas: Bool
    ) -> Bool {
        loadState == .failed && !isCalculating && !isSearchingGas
    }

    /// Still the generation that is allowed to write. Captured by the caller
    /// before its first await, and checked again immediately before a write.
    func gasSearchStillOwns(_ generation: Int) -> Bool {
        generation == gasGeneration && !Task.isCancelled
    }

    override convenience init() {
        self.init(stopSearch: nil)
    }

    /// `stopSearch` replaces the gas and food lookups in unit tests. UI test
    /// launches still get `UITestStubServices`. `directions` replaces the
    /// directions provider in unit tests (a leg that fails to route, a
    /// known road-shaped line, or a road-pick snap probe).
    init(
        stopSearch: (any StopSearching)?,
        directions: (any DirectionsProviding)? = nil
    ) {
        let stubs = UITestStubLaunch.isEnabled ? UITestStubServices() : nil
        if let directions {
            directionsProvider = directions
            stopSearchOverride = stopSearch
            placeSearchOverride = nil
        } else if let stubs {
            directionsProvider = stubs
            stopSearchOverride = stubs
            placeSearchOverride = stubs
        } else {
            directionsProvider = directions ?? MapKitDirectionsProvider()
            stopSearchOverride = stopSearch
            placeSearchOverride = nil
        }
        if UITestStubLaunch.isEnabled {
            // Before the reads below. Otherwise a previous test's Scenic
            // style or tank value is the plan this launch recommends.
            UITestStubLaunch.resetPersistedRidePreferences()
        }
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        savedRoutes = savedRouteStore.load()
        riderGroups = riderGroupStore.load()
        // Seed session defaults from the rider's saved preferences.
        fuelRangeMeters = Self.tankMetersOverride(arguments: ProcessInfo.processInfo.arguments)
            ?? AppSettings.defaultFuelRangeMeters
        routeStyle = Self.allowedStyle(AppSettings.defaultRouteStyle, proUnlocked: proUnlocked)
        suggestionService.sampleIntervalMeters = AppSettings.searchIntervalMeters
        // If already authorized from a previous launch, begin tracking now.
        // UI tests keep location nil so the two fixed search points are the
        // ride ends, and so the system permission alert never covers the sheet.
        if !UITestStubLaunch.isEnabled {
            startTrackingIfAuthorized()
        }

#if targetEnvironment(simulator)
        // The simulator has no GPS fix unless one is set in Features ▸ Location,
        // leaving the rider unable to auto-route from "here". Seed a sensible
        // default so route planning works out of the box on the simulator. A
        // real (simulated) location update overrides this as soon as it arrives.
        if currentLocation == nil, !UITestStubLaunch.isEnabled {
            currentLocation = Self.simulatorDefaultLocation
        }
#endif
    }

#if targetEnvironment(simulator)
    /// Fallback "current location" used only on the simulator (Augusta, GA),
    /// matching the map's default region, so auto-routing works without a GPS
    /// fix. Never compiled into device or release builds.
    private static let simulatorDefaultLocation = CLLocationCoordinate2D(
        latitude: 33.4735,
        longitude: -82.0105
    )
#endif

    /// Re-reads preferences that can change mid-session (e.g. after the rider
    /// edits Settings). The per-ride fuel slider is left as-is so an in-progress
    /// adjustment isn't overwritten, unless `seedFuelRange` is set (first-run /
    /// post-splash) so the planner picks up `settings.defaultFuelRangeMiles`.
    func applySettings(seedFuelRange: Bool = false) {
        suggestionService.sampleIntervalMeters = AppSettings.searchIntervalMeters
        if seedFuelRange {
            fuelRangeMeters = Self.tankMetersOverride(arguments: ProcessInfo.processInfo.arguments)
                ?? AppSettings.defaultFuelRangeMeters
        }
        // Pick up a route style changed in Settings and re-plan if it differs.
        let newStyle = Self.allowedStyle(AppSettings.defaultRouteStyle, proUnlocked: proUnlocked)
        if newStyle != routeStyle {
            routeStyle = newStyle
            scheduleRecalculation()
        } else if seedFuelRange, !waypoints.isEmpty {
            // Tank miles changed the search grid — one gas search at the new
            // intervals, cancelling anything already in flight.
            commitFuelRange()
        }
    }

    func requestLocationPermission() {
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else {
            startTrackingIfAuthorized()
        }
    }

    private func startTrackingIfAuthorized() {
        // Stub UI tests keep location nil. The authorization callback fires at
        // launch, so once an earlier test granted location the ride would
        // otherwise start at the simulator's position, not "Test Origin".
        guard !UITestStubLaunch.isEnabled else { return }
        switch locationManager.authorizationStatus {
        case .authorizedWhenInUse, .authorizedAlways:
            locationManager.startUpdatingLocation()
        default:
            break
        }
    }

    // MARK: - CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in startTrackingIfAuthorized() }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let coordinate = locations.last?.coordinate else { return }
        // One good fix is all the planner needs (it seeds the ride start and
        // the location-share link). Stop continuous updates to save battery;
        // `refreshLocation()` requests a fresh fix when the app returns to
        // the foreground.
        manager.stopUpdatingLocation()
        Task { @MainActor in currentLocation = coordinate }
    }

    /// Requests a fresh location fix (e.g. when the app returns to the
    /// foreground). Updates stop again once the fix arrives, so this stays
    /// cheap on battery.
    func refreshLocation() {
        startTrackingIfAuthorized()
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Non-fatal: we simply fall back to letting the rider add a start
        // point manually until a fix arrives.
    }

    // MARK: - Derived values

    var totalDistanceMeters: CLLocationDistance {
        Self.rideSummaryTotals(
            distances: legs.map(\.distance),
            times: legs.map(\.expectedTravelTime)
        ).distance
    }

    var totalExpectedTravelTime: TimeInterval {
        Self.rideSummaryTotals(
            distances: legs.map(\.distance),
            times: legs.map(\.expectedTravelTime)
        ).time
    }

    /// Miles and time the summary shows for whatever legs were published.
    /// A superseded style change does not publish, so these stay on the
    /// previous line until the replacement actually lands.
    nonisolated static func rideSummaryTotals(
        distances: [CLLocationDistance],
        times: [TimeInterval]
    ) -> (distance: CLLocationDistance, time: TimeInterval) {
        (
            distance: distances.reduce(0, +),
            time: times.reduce(0, +)
        )
    }

    /// Every gas station found along the route, so the rider can pick any of
    /// them regardless of the selected category. Computed after each route
    /// change by `refreshGasStations()`.
    var gasStations: [SuggestedStop] = [] {
        didSet { rebuildDistanceCache() }
    }

    /// Whether the planning sheet's "All gas on route" disclosure is open.
    /// Gray map pins for non-recommended stations follow this so the map
    /// stays quiet until the rider asks for the full list.
    var isShowingAllGasOnRoute = false

    /// Extra gray gas pins: only while browsing a non-gas category *and* the
    /// full station list is expanded. Recommended pumps and category pins stay.
    var showsAllGasPins: Bool {
        selectedCategory != .gas && isShowingAllGasOnRoute
    }

    /// The subset of `gasStations` automatically recommended as fuel stops —
    /// one per tank along the whole ride (`fuelRangeMeters`). Food is
    /// optional; preferred in-window when the tank-interval ETA is a meal.
    /// Travel-side only. Out-of-range stations are not included; they live
    /// on `fuelPlanEntries` as past-range rows.
    var fuelStops: [SuggestedStop] = [] {
        didSet { rebuildDistanceCache() }
    }

    /// Lodging for each evening that reaches the hotel window. Empty when
    /// the ride ends before that clock — that is not the "none found" copy.
    var hotelEvenings: [HotelEveningPlan] = []

    /// Evenings that still need a hotel. Each Overnight already ended the
    /// riding day it is reached on (#65), so day boundaries are these plus
    /// the Overnights.
    private(set) var plannedLodgingEvenings: [HotelAlongRoute.Evening] = []

    /// Stops the current Evenings and hotel arrivals were computed with.
    /// When the fuel plan moves them far enough to move an Evening, the
    /// hotel search runs again.
    private var hotelClockStops: [RideClock.Stop] = []
    /// The time zones the hotel clocks were computed with (#67).
    private var hotelClockZones: RideClock.Zones = .phone

    /// Bumped when Choose should scroll the hotel picker for one evening.
    private(set) var scrollToHotelToken = 0
    private(set) var scrollToHotelDay: Int?

    /// Hotels the rider checked. Apply inserts one per evening.
    private(set) var bufferedHotelStops: [SuggestedStop] = []

    /// The one hotel coordinate key checked for each evening.
    private var checkedHotelByDay: [Int: String] = [:]

    /// True while the evening lookup is in flight.
    private(set) var isSearchingHotels = false

    /// The lookup failed. Not the same as an empty window.
    private(set) var hotelLoadFailed = false

    /// Local minutes from midnight for the evening target. 6:00 PM until
    /// the rider changes it. The window stays an hour either side.
    var hotelTargetMinutes = HotelAlongRoute.defaultTargetMinutes

    /// The hotels section is on the sheet when the feature is on and there
    /// is something to show: a search, a result, a checked hotel, or a failed lookup.
    var showsHotelSection: Bool {
        guard FeatureFlags.hotelsAlongRoute, proUnlocked else { return false }
        return isSearchingHotels || hotelLoadFailed || !hotelEvenings.isEmpty || !bufferedHotelStops.isEmpty
    }

    /// Recommended stops, inline gap warnings, and past-range stations, in
    /// ride order. The sheet shows gap and past-range rows only when the
    /// coverage that produced them is trusted.
    var fuelPlanEntries: [FuelPlanEntry] = [] {
        didSet { rebuildDistanceCache() }
    }

    /// Fuel rows and their labels, replaced in one assignment. A view that
    /// reads the array and the label sees the same generation.
    private var fuelListPresentation = FuelListPresentation()

    /// Fuel rows the sheet should draw. A cancelled or throttled search
    /// keeps in-range recommendations and hides the named gap. A stop
    /// already on the route is omitted so Apply cannot add it twice.
    ///
    /// Stored on `fuelListPresentation`. Rebuilt off the main thread when
    /// the route, the stations, the selection, or the tank change. A view
    /// body only reads the array.
    var visibleFuelPlanEntries: [FuelPlanEntry] {
        fuelListPresentation.visibleEntries
    }

    /// Waypoint coordinates rounded to three decimals. `isStopOnRoute` is
    /// one set lookup, not a scan of the route list.
    private var onRouteCoordinateKeys: Set<String> = []

    /// Coordinates of the fuel rows currently on screen. Suggestions use
    /// this so they are not listed again under the fuel plan.
    private var fuelPlanCoordinateKeys: Set<String> = []

    /// Mile marks of gas already on the route. Rebuilt with the fuel plan.
    private var onRouteGasDistances: [CLLocationDistance] = []

    /// Test identity for one in-range recommendation. Summary rows and the
    /// plain station rows share it, so a list cell that only shows the
    /// station name still exposes `fuelStop.<name>.checked` and a
    /// "Fuel stop N:" label. Past-range rows are not fuel stops.
    func recommendedFuelAccessibility(for stop: SuggestedStop) -> RecommendedFuelAccessibility? {
        guard let label = fuelRowLabel(for: stop) else { return nil }
        return RecommendedFuelAccessibility(
            identifier: label.identifier,
            label: label.accessibilityLabel,
            title: label.title,
            caption: label.caption
        )
    }

    /// Title and caption published for this place. Nil when the stop is not
    /// one of the current fuel rows. Both strings come from the same value.
    func fuelRowLabel(for stop: SuggestedStop) -> FuelRowLabel? {
        fuelListPresentation.labels.label(
            id: stop.id,
            key: Self.coordinateKey(stop.coordinate)
        )
    }

    /// Summary, suggestion, and gas-list rows are separate searches, so they
    /// do not share a UUID. The name is what the ride list shows.
    nonisolated static func sameFuelPlace(_ fuel: SuggestedStop, _ stop: SuggestedStop) -> Bool {
        fuel.id == stop.id
            || fuel.name == stop.name
            || sameCoordinate(fuel.coordinate, stop.coordinate)
    }

    /// Distance, then riding time, for one fuel-stop row.
    ///
    /// "344 mi · 5h 04m riding (2h 29m since last)". The first stop keeps the
    /// miles and the total riding time and drops the since-last part:
    /// "170 mi · 2h 35m riding". Time is each current leg's drive
    /// time spread along that leg's polyline, so a style change, tank-range
    /// search, applied stop, or leave-time replan updates it with the new
    /// line. Applied gas fills count as the previous stop; time sitting at
    /// a stop is not added.
    func fuelStopRidingCaption(for stop: SuggestedStop) -> String {
        let distance = distanceFromStart(of: stop)
        return FuelStopRidingTime.fuelRowCaption(
            distanceMeters: distance,
            anchors: fuelRidingAnchorDistances(including: distance),
            legs: driveLegTimings(),
            dayStartMeters: dayStartMeters(for: distance),
            fuelResetMeters: HotelAlongRoute.dayStartDistance(
                for: distance,
                overnightDistances: overnightDistancesAlongRoute(fillUpsOnly: true)
            )
        )
    }

    /// Gas row with no stored label: "3 mi (83 mi from start)", the hop
    /// from the fill behind it, then the mile mark. Before any fill it is
    /// "83 mi from start". Measured, never "~".
    func fuelListDistanceCaption(for stop: SuggestedStop) -> String {
        let along = distanceFromStart(of: stop)
        guard let previous = FuelStopRidingTime.previousFill(
            before: along,
            anchors: fuelRidingAnchorDistances(including: along)
        ) else {
            return milesFromStartCaption(along)
        }
        return FuelStopRidingTime.legDistanceText(fromMeters: previous, toMeters: along)
    }

    /// Visible fuel rows plus applied gas fills. The fill is no longer a
    /// row after Apply, but the next recommendation is still "since last"
    /// from that pump.
    private func fuelRidingAnchorDistances(including distance: CLLocationDistance) -> [CLLocationDistance] {
        var anchors = gasFillDistances
        for entry in visibleFuelPlanEntries {
            switch entry {
            case .recommended(let other), .pastRange(let other):
                anchors.append(cachedDistance(for: other))
            case .gap:
                break
            }
        }
        anchors.append(distance)
        return anchors
    }

    /// Subtitle for a row in "Route (N stops)". This is the formatter
    /// `WaypointsSection` reads. The origin has none. The first stop drops
    /// "(since last)". Every later row, including the destination, keeps
    /// it. A replan replaces the line. Nil while the published legs do not
    /// match the list.
    func waypointRidingCaption(at index: Int) -> String? {
        guard legs.count + 1 == waypoints.count else { return nil }
        // Captions are in summary miles, so a day's caption and the ride
        // total agree (see `summaryDistanceScale`).
        let scale = summaryDistanceScale
        let legs = driveLegTimings().map {
            FuelStopRidingTime.Leg(distanceMeters: $0.distanceMeters * scale, expectedTravelTime: $0.expectedTravelTime)
        }
        let dayStart: CLLocationDistance? = rideDays.isEmpty
            ? nil
            : dayStartMeters(for: waypointDistance(at: index)) * scale
        return FuelStopRidingTime.waypointCaption(
            index: index,
            legs: legs,
            dayStartIndex: HotelAlongRoute.dayStartIndex(
                for: index,
                overnightIndices: overnightWaypointIndices
            ),
            dayStartMeters: dayStart,
            previousIndex: previousListedStopIndex(before: index)
        )
    }

    /// Last route-list stop before `index`. A road-pick via stays in
    /// `waypoints` and splits the drive legs, but the list hides its row.
    /// "Since last" is measured from this stop, not from the via.
    private func previousListedStopIndex(before index: Int) -> Int {
        var prior = index - 1
        while prior > 0, roadPickEnabled, waypoints[prior].isRoadPickVia {
            prior -= 1
        }
        return max(prior, 0)
    }

    /// "Day 1" / "Day 2" on the route list. Planned evenings set the
    /// boundaries. With none, an applied hotel still splits the ride, and a
    /// one-day ride has no heading.
    func rideDayTitle(at index: Int) -> String? {
        guard rideDays.count > 1 else {
            return HotelAlongRoute.dayTitle(at: index, overnightIndices: overnightWaypointIndices)
        }
        return routeListEntries.first { $0.waypointIndex == index }?.headingTitle
    }

    private var overnightWaypointIndices: [Int] {
        waypoints.enumerated().compactMap { index, waypoint in
            waypoint.isOvernight ? index : nil
        }
    }

    /// Last day split whose legs matched the waypoint list. A replan inserts
    /// stops before the new line exists; dropping the day rows in that gap
    /// leaves the list's focus containers empty and iPad freezes the
    /// accessibility tree on the idle replan glyph.
    private var publishedRideDays: [HotelAlongRoute.RideDay] = []

    /// Planned evenings, matched to applied hotels. While the published line
    /// still belongs to the previous waypoint list, the last split stays so
    /// the route list does not lose its day rows mid-replan.
    var rideDays: [HotelAlongRoute.RideDay] {
        guard FeatureFlags.hotelsAlongRoute, hasDayBoundaries else { return [] }
        if cachedDriveLegs.count + 1 != waypoints.count {
            return publishedRideDays
        }
        return computedRideDays()
    }

    /// An Evening still needing a hotel, or an Overnight, splits the ride.
    private var hasDayBoundaries: Bool {
        !plannedLodgingEvenings.isEmpty || waypoints.contains(where: \.isOvernight)
    }

    private func computedRideDays() -> [HotelAlongRoute.RideDay] {
        guard FeatureFlags.hotelsAlongRoute, hasDayBoundaries else { return [] }
        let legs = cachedDriveLegs
        guard legs.count + 1 == waypoints.count else { return [] }
        let total = legs.reduce(0.0) { $0 + max(0, $1.distanceMeters) }
        guard total > 1 else { return [] }
        let overnights = overnightDistancesAlongRoute()
        // Stub evenings are fixed, so drop the nights applied stub hotels end.
        let evenings = UITestStubLaunch.isEnabled
            ? UITestFixture.stubPlannedEvenings(overnightDistances: overnights)
            : plannedLodgingEvenings
        return HotelAlongRoute.rideDays(
            evenings: evenings,
            overnightDistances: overnights,
            totalDistance: total,
            legs: legs,
            dailyLimit: HotelAlongRoute.dailyRidingLimit(targetMinutes: hotelTargetMinutes)
        )
    }

    /// Stores the split when the line matches the list. A mismatch keeps the
    /// previous split instead of publishing an empty one.
    private func refreshPublishedRideDays() {
        let fresh = computedRideDays()
        let lineMatchesList = cachedDriveLegs.count + 1 == waypoints.count
        if !fresh.isEmpty || lineMatchesList || !hasDayBoundaries || !FeatureFlags.hotelsAlongRoute {
            publishedRideDays = fresh
        }
    }

    /// Polyline length from the origin through `index` legs. The destination
    /// is the whole line.
    func waypointDistance(at index: Int) -> CLLocationDistance {
        if index <= 0 { return 0 }
        let legs = cachedDriveLegs
        if index >= waypoints.count - 1, legs.count + 1 == waypoints.count {
            return legs.reduce(0.0) { $0 + max(0, $1.distanceMeters) }
        }
        guard index <= legs.count else { return 0 }
        return legs.prefix(index).reduce(0.0) { $0 + max(0, $1.distanceMeters) }
    }

    func dayStartMeters(for distance: CLLocationDistance) -> CLLocationDistance {
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        if let day = rideDays.first(where: {
            distance >= $0.startDistance - tolerance && distance <= $0.endDistance + tolerance
        }) {
            return day.startDistance
        }
        return HotelAlongRoute.dayStartDistance(
            for: distance,
            overnightDistances: overnightDistancesAlongRoute()
        )
    }

    /// The day whose end is this waypoint, when the row shows that day's
    /// full riding time.
    func rideDayEnding(atWaypoint index: Int) -> HotelAlongRoute.RideDay? {
        let days = rideDays
        guard !days.isEmpty, waypoints.indices.contains(index) else { return nil }
        if index == waypoints.count - 1 { return days.last }
        let distance = waypointDistance(at: index)
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        return days.first { abs($0.endDistance - distance) <= tolerance }
    }

    /// Ride total (MapKit's route distance) over the measured polyline
    /// length. Day splits and stop captions are measured on the polyline,
    /// which runs ~0.1% longer than MapKit's figure; on the 1,622 mi build 11
    /// ride the three day captions summed to 1,623.5 mi. Captions multiply by
    /// this so the days add up to the total on the summary. 1 when either
    /// figure is missing or they disagree by more than 2%.
    var summaryDistanceScale: Double {
        let measured = cachedDriveLegs.reduce(0.0) { $0 + max(0, $1.distanceMeters) }
        let total = totalDistanceMeters
        guard measured > 1, total > 1 else { return 1 }
        let ratio = total / measured
        return abs(ratio - 1) <= 0.02 ? ratio : 1
    }

    func rideDayCaption(_ day: HotelAlongRoute.RideDay) -> String {
        let distance = max(0, day.endDistance - day.startDistance) * summaryDistanceScale
        let miles = FuelStopRidingTime.formatDistance(distance, usesMetric: AppSettings.usesMetricUnits)
        let riding = FuelStopRidingTime.formatDuration(day.ridingSeconds)
        return "\(miles) · \(riding) riding"
    }

    /// Scrolls the hotel section to the evening Choose names.
    func focusHotelEvening(_ day: Int) {
        scrollToHotelDay = day
        scrollToHotelToken += 1
    }

    /// One route-list row. A planned evening with no hotel is its own row
    /// between the waypoints, so applying a later hotel does not merge the
    /// days in front of it.
    struct RouteListEntry: Identifiable {
        var id: String
        var waypointIndex: Int?
        var unpickedDay: HotelAlongRoute.RideDay?
        var headingTitle: String?
        /// Accessibility header for the day. Not a waypoint, so the
        /// `waypoint.<name>` id on the stop row stays the stop.
        var dayMarker: HotelAlongRoute.RideDay? = nil
    }

    var routeListEntries: [RouteListEntry] {
        let entries = Self.routeListEntries(
            waypointIDs: waypoints.map(\.id),
            distances: waypoints.indices.map { waypointDistance(at: $0) },
            days: rideDays
        )
        guard roadPickEnabled else { return entries }
        return entries.filter { entry in
            guard let index = entry.waypointIndex, waypoints.indices.contains(index) else { return true }
            return !waypoints[index].isRoadPickVia
        }
    }

    /// Route-list rows for `waypointIDs` in list order. Every id is unique.
    ///
    /// Mid-replan the list already has the new stop while the legs (and so
    /// `distances`) still describe the previous line, so the marks are not
    /// in ride order. A destination read as mile 0 put "Day 1" back after
    /// "Day 2" and gave the `ForEach` two rows with one id. SwiftUI then
    /// dropped a real stop and showed the tail twice (iPad,
    /// testHighlightAddShowsUndoAndKeepsFuelStops). Days only move forward
    /// here, each marker is emitted once, and a repeated id is skipped.
    nonisolated static func routeListEntries(
        waypointIDs: [UUID],
        distances: [CLLocationDistance],
        days: [HotelAlongRoute.RideDay],
        tolerance: CLLocationDistance = FuelStopRidingTime.sameStopToleranceMeters
    ) -> [RouteListEntry] {
        guard days.count > 1 else {
            return waypointIDs.enumerated().map { index, id in
                RouteListEntry(
                    id: id.uuidString,
                    waypointIndex: index,
                    unpickedDay: nil,
                    headingTitle: nil
                )
            }
        }
        let unpicked = days.filter { $0.unpickedEvening != nil }
        var nextUnpicked = 0
        var entries: [RouteListEntry] = []
        var seen = Set<String>()
        func append(_ entry: RouteListEntry) {
            guard seen.insert(entry.id).inserted else { return }
            entries.append(entry)
        }
        var lastDay: Int?
        var floor: CLLocationDistance = 0
        for (index, id) in waypointIDs.enumerated() {
            let raw = distances.indices.contains(index) ? distances[index] : 0
            let measured = raw.isFinite ? raw : 0
            // Ride order: a stale mark never sends a later row back a day.
            let distance = index == 0 ? 0 : max(measured, floor)
            floor = distance
            while nextUnpicked < unpicked.count,
                  unpicked[nextUnpicked].endDistance < distance - tolerance {
                let day = unpicked[nextUnpicked]
                let startsDay = lastDay.map { day.dayNumber > $0 } ?? true
                if startsDay {
                    append(Self.dayMarkerEntry(day))
                }
                append(RouteListEntry(
                    id: "noHotel-\(day.dayNumber)",
                    waypointIndex: nil,
                    unpickedDay: day,
                    headingTitle: startsDay ? "Day \(day.dayNumber)" : nil
                ))
                lastDay = max(lastDay ?? day.dayNumber, day.dayNumber)
                nextUnpicked += 1
            }
            let day = days.first {
                distance >= $0.startDistance - tolerance && distance <= $0.endDistance + tolerance
            }
            let startsDay = day.map { found in lastDay.map { found.dayNumber > $0 } ?? true } ?? false
            if startsDay, let day {
                append(Self.dayMarkerEntry(day))
            }
            append(RouteListEntry(
                id: id.uuidString,
                waypointIndex: index,
                unpickedDay: nil,
                headingTitle: startsDay ? day.map { "Day \($0.dayNumber)" } : nil
            ))
            if let day { lastDay = max(lastDay ?? day.dayNumber, day.dayNumber) }
        }
        return entries
    }

    private nonisolated static func dayMarkerEntry(_ day: HotelAlongRoute.RideDay) -> RouteListEntry {
        RouteListEntry(
            id: "ride-day-\(day.dayNumber)",
            waypointIndex: nil,
            unpickedDay: nil,
            headingTitle: nil,
            dayMarker: day
        )
    }

    func removeListedWaypoints(at offsets: IndexSet) {
        let entries = routeListEntries
        let indexes = offsets.compactMap { offset -> Int? in
            guard entries.indices.contains(offset) else { return nil }
            return entries[offset].waypointIndex
        }
        guard !indexes.isEmpty else { return }
        removeWaypoint(at: IndexSet(indexes))
    }

    func moveListedWaypoints(from source: IndexSet, to destination: Int) {
        let entries = routeListEntries
        let from = IndexSet(source.compactMap { offset -> Int? in
            guard entries.indices.contains(offset) else { return nil }
            return entries[offset].waypointIndex
        })
        guard !from.isEmpty else { return }
        let dest: Int
        if destination >= entries.count {
            dest = waypoints.count
        } else if let index = entries[destination].waypointIndex {
            dest = index
        } else {
            dest = entries[destination...].compactMap(\.waypointIndex).first ?? waypoints.count
        }
        moveWaypoint(from: from, to: dest)
    }

    /// Polyline length and `expectedTravelTime` for each current leg.
    /// The scan ran when `legs` changed. A row caption must not copy the
    /// polyline again.
    private func driveLegTimings() -> [FuelStopRidingTime.Leg] {
        cachedDriveLegs
    }

    /// Measures each leg's polyline length on the caller. This stays
    /// synchronous on purpose: fuel planning, hotels, and the ride clock read
    /// `cachedDriveLegs` right after `legs` changes. The walk is linear and
    /// took about 19 ms on an 80,000-point route. The old
    /// `DispatchQueue.global().sync` hop made it look off-main while the main
    /// thread still waited for it.
    private func rebuildDriveLegCache() {
        cachedDriveLegs = legs.map { route in
            FuelStopRidingTime.leg(
                polyline: RouteGeometry.coordinates(of: route.polyline),
                expectedTravelTime: route.expectedTravelTime
            )
        }
    }

    /// Category suggestions the rider can still add. Places already on the
    /// route, and stops already shown in the fuel plan, are left off so the
    /// sheet does not list the same pump twice (riding time in the summary,
    /// and again as "~80 mi from start").
    var addableSuggestions: [SuggestedStop] {
        // Ride highlights have their own section and star pins (H-3); the
        // generic Sights list does not draw them a second time.
        suggestedStops.filter { stop in
            !isStopOnRoute(stop) && !isShownAsFuelPlanRow(stop) && !isRideHighlight(stop)
        }
    }

    /// Rows under "Suggested … Stops". Gas is the fuel-corridor pool, which
    /// already spans the ride, so the list is not the first 15 stations
    /// nearest the origin. Other categories stay capped.
    var suggestionListStops: [SuggestedStop] {
        if selectedCategory == .gas {
            return addableSuggestions
        }
        return Array(addableSuggestions.prefix(15))
    }

    /// Gas the Suggested Gas list draws, including each applied fill. The
    /// fill stays in its leg as the recommended stop. A search pin for that
    /// same pump is left out, so Apply does not add a second candidate or
    /// raise the header count.
    var gasListStations: [SuggestedStop] {
        let corridor = suggestedStops.contains(where: { $0.category == .gas }) ? suggestedStops : gasStations
        let fills = appliedGasFillStops
        var seen = Set<String>()
        var pool: [SuggestedStop] = []
        let highlights = rideHighlights
        for stop in corridor where stop.category == .gas && !isStopOnRoute(stop) {
            // FUEL-7: a sight is listed under Highlights, not as gas.
            guard FuelPumpCheck.isFuelPump(stop, highlights: highlights) else { continue }
            if fills.contains(where: { appliedFill($0, matches: stop) }) {
                continue
            }
            let key = Self.coordinateKey(stop.coordinate)
            guard seen.insert(key).inserted else { continue }
            pool.append(stop)
        }
        for stop in fills {
            let key = Self.coordinateKey(stop.coordinate)
            guard seen.insert(key).inserted else { continue }
            pool.append(stop)
        }
        return pool.sorted { distanceFromStart(of: $0) < distanceFromStart(of: $1) }
    }

    /// Accessibility id for one Suggested Gas row. An applied fill keeps the
    /// fuel-stop id. Alternates stay `gasCandidate`.
    func gasSuggestionIdentifier(for stop: SuggestedStop) -> String {
        if let label = fuelRowLabel(for: stop), !label.identifier.isEmpty {
            return label.identifier
        }
        if isAppliedGasFill(stop) {
            return AccessibilityID.fuelStop(stop.name, checked: true)
        }
        return AccessibilityID.gasCandidate(stop.name)
    }

    /// Pumps the rider already applied. The waypoint id is stable across
    /// reads, so the leg row resolves to this stop instead of an empty
    /// placeholder. Their mile marks are the fuel-leg edges after a replan
    /// clears `fuelStops`, and each one is the recommended row of the leg
    /// that ends on it.
    private var appliedGasFillStops: [SuggestedStop] {
        waypoints.enumerated().compactMap { index, waypoint in
            guard waypoint.isGasFill else { return nil }
            let along = waypointDistance(at: index)
            return SuggestedStop(
                name: waypoint.name,
                coordinate: waypoint.coordinate,
                category: .gas,
                distanceAlongRoute: along,
                id: waypoint.id
            )
        }
    }

    /// A corridor pin for a pump already on the route. The coordinate key
    /// matches an exact apply. A later search can move that pin by a few
    /// hundred meters and keep the name; within a mile it is still the
    /// applied stop, not another candidate. A same-name station at the next
    /// exit stays an alternate.
    private func appliedFill(_ fill: SuggestedStop, matches stop: SuggestedStop) -> Bool {
        if Self.sameCoordinate(fill.coordinate, stop.coordinate) { return true }
        guard fill.name == stop.name else { return false }
        return Self.metersBetween(fill.coordinate, stop.coordinate) <= Self.appliedFillMatchMeters
    }

    func isAppliedGasFill(_ stop: SuggestedStop) -> Bool {
        waypoints.contains { waypoint in
            waypoint.isGasFill && Self.sameCoordinate(waypoint.coordinate, stop.coordinate)
        }
    }

    /// MapKit can shift a pump's pin after a replan. A mile still separates
    /// that pin from the next exit's station.
    private static let appliedFillMatchMeters: CLLocationDistance = 1_609

    private static func metersBetween(
        _ lhs: CLLocationCoordinate2D,
        _ rhs: CLLocationCoordinate2D
    ) -> CLLocationDistance {
        CLLocation(latitude: lhs.latitude, longitude: lhs.longitude)
            .distance(from: CLLocation(latitude: rhs.latitude, longitude: rhs.longitude))
    }

    /// Day and fuel-leg groups for `gasListStations`. Empty when the corridor
    /// has no pumps left to add.
    var gasListGrouping: GasListGrouping {
        let stations = gasListStations.map { stop -> GasListGrouping.Station in
            let distance = distanceFromStart(of: stop)
            let recommended = isAppliedGasFill(stop) || fuelStops.contains { Self.sameFuelPlace($0, stop) }
            let pastRange = isPastRangeFuelStop(stop) || isBeyondRemainingRange(distanceAlongRoute: distance)
            return GasListGrouping.Station(
                id: stop.id,
                name: stop.name,
                distance: distance,
                isRecommended: recommended,
                pastRange: pastRange,
                acrossDividedHighway: isAcrossDividedHighway(stop)
            )
        }
        let fills = fuelStops.map { distanceFromStart(of: $0) }
            + appliedGasFillStops.map { distanceFromStart(of: $0) }
        let spans = rideDays.map {
            GasListGrouping.DaySpan(
                dayNumber: $0.dayNumber,
                start: $0.startDistance,
                end: $0.endDistance
            )
        }
        let farthest = stations.map(\.distance).max() ?? 0
        let grouping = GasListGrouping.make(
            stations: stations,
            fillDistances: fills,
            daySpans: spans,
            totalDistance: max(totalDistanceMeters, farthest),
            usesMetric: AppSettings.usesMetricUnits,
            rangeMeters: fuelRangeMeters
        )
        guard let lastLeg = lastLegFuel, lastLeg.needsNoFuel else { return grouping }
        return grouping.droppingLastLegPumps(
            lastLegStart: lastLeg.startMeters,
            lastLegMeters: lastLeg.legMeters,
            destinationName: waypoints.last?.name ?? "",
            daySpans: spans,
            usesMetric: AppSettings.usesMetricUnits
        )
    }

    /// The last leg of the ride: from the last stop before the destination
    /// to the destination, and the fuel on board there.
    struct LastLegFuel: Equatable {
        var startMeters: CLLocationDistance
        var legMeters: CLLocationDistance
        var fuelAtStartMeters: CLLocationDistance
        var needsNoFuel: Bool
    }

    /// Nil until the route's legs line up with its waypoints.
    ///
    /// A road-pick via only shapes the line, so it is not a stop. The last
    /// leg starts at the last other stop before the destination, or at the
    /// route start when there is none.
    ///
    /// Fuel on board at that start: a full tank when the start is a Fill
    /// (the route start, an applied gas stop, or an Overnight with a named
    /// fill-up, `isTankFill(at:)`). Otherwise the tank minus the miles
    /// ridden since the last Fill.
    var lastLegFuel: LastLegFuel? {
        guard waypoints.count >= 2, cachedDriveLegs.count + 1 == waypoints.count else { return nil }
        let destination = waypoints.count - 1
        let end = waypointDistance(at: destination)
        var stops: [(distance: CLLocationDistance, isFill: Bool)] = []
        for index in 0..<destination where !waypoints[index].isRoadPickVia {
            let isFill = index == 0 || isTankFill(at: index)
            stops.append((waypointDistance(at: index), isFill))
        }
        guard let start = stops.last else { return nil }
        let lastFill = stops.last(where: \.isFill)?.distance ?? 0
        let tank = fuelRangeMeters
        let fuelAtStart = start.isFill ? tank : tank - (start.distance - lastFill)
        let leg = end - start.distance
        return LastLegFuel(
            startMeters: start.distance,
            legMeters: leg,
            fuelAtStartMeters: fuelAtStart,
            needsNoFuel: Self.lastLegNeedsNoFuel(
                lastLegMeters: leg,
                fuelAtStartMeters: fuelAtStart,
                tankMeters: tank
            )
        )
    }

    /// Drop the last leg's pumps when the fuel on board at its start covers
    /// the leg and still leaves the reserve the tight-leg warning uses:
    /// the tank past `fuelSafetyFactor` × tank (15 mi on a 100 mi tank).
    /// The reserve is a fixed share of the tank, so it is subtracted from
    /// the fuel on board, not scaled to it. With a full tank this is exactly
    /// "the tight-leg warning does not fire" (`tightLegWarning`).
    nonisolated static func lastLegNeedsNoFuel(
        lastLegMeters: CLLocationDistance,
        fuelAtStartMeters: CLLocationDistance,
        tankMeters: CLLocationDistance
    ) -> Bool {
        guard lastLegMeters.isFinite, lastLegMeters >= 0,
              fuelAtStartMeters.isFinite, tankMeters > 0 else { return false }
        let reserve = tankMeters * (1 - fuelSafetyFactor)
        return fuelAtStartMeters - lastLegMeters >= reserve
    }

    var gasListRows: [GasListGrouping.Row] {
        gasListGrouping.visibleRows(
            listExpanded: gasListExpanded,
            collapsedDays: listDisclosure.collapsedDays,
            overflowLegs: listDisclosure.overflowLegs
        )
    }

    /// The no-fuel last-leg line with no pump left in the list. The gas
    /// search can come back empty, and the line must still show (Codex P2
    /// on #110).
    var showsNoFuelNeededGasSection: Bool {
        gasListStations.isEmpty && gasListGrouping.showsNoFuelNeededLine
    }

    /// Ralph (build 20): no "Suggested Gas Stops (0)" beside the no-fuel line.
    var hidesGasListHeader: Bool {
        let grouping = gasListGrouping
        return grouping.showsNoFuelNeededLine && grouping.stationCount == 0
    }

    /// Rows the Suggested Gas section draws. With the header hidden there is
    /// no control to reopen the list, so a remembered collapse (the list or
    /// one of its days) must not hide the no-fuel line (Bugbot on #110).
    var gasSectionRows: [GasListGrouping.Row] {
        guard hidesGasListHeader else { return gasListRows }
        return gasListGrouping.visibleRows(
            listExpanded: true,
            collapsedDays: [],
            overflowLegs: listDisclosure.overflowLegs
        )
    }

    /// Open until a gas stop is on the route, unless the rider has toggled it.
    var gasListExpanded: Bool {
        listDisclosure.gasExpanded(fuelApplied: hasAppliedFuelStop)
    }

    var hasAppliedFuelStop: Bool {
        waypoints.contains(where: \.isGasFill)
    }

    /// Open until a food stop is on the route, unless the rider has toggled it.
    var foodListExpanded: Bool {
        listDisclosure.foodExpanded(foodApplied: hasAppliedFoodStop)
    }

    var hasAppliedFoodStop: Bool {
        waypoints.contains { appliedFoodKeys.contains(Self.coordinateKey($0.coordinate)) }
    }

    /// Highlights start open. A toggle is remembered for this ride.
    var highlightsListExpanded: Bool {
        listDisclosure.highlightsExpanded()
    }

    func toggleGasList() {
        var memory = listDisclosure
        memory.toggleGas(fuelApplied: hasAppliedFuelStop)
        listDisclosure = memory
    }

    func toggleGasDay(_ day: Int) {
        var memory = listDisclosure
        memory.toggleDay(day)
        listDisclosure = memory
    }

    func toggleGasLegOverflow(_ leg: Int) {
        var memory = listDisclosure
        memory.toggleOverflow(leg)
        listDisclosure = memory
    }

    func isGasDayExpanded(_ day: Int) -> Bool {
        listDisclosure.dayExpanded(day)
    }

    func toggleFoodList() {
        var memory = listDisclosure
        memory.toggleFood(foodApplied: hasAppliedFoodStop)
        listDisclosure = memory
    }

    func toggleHighlightsList() {
        var memory = listDisclosure
        memory.toggleHighlights()
        listDisclosure = memory
    }

    /// Drops remembered sections when the origin or destination changes.
    /// Adding a stop in the middle is still the same ride.
    private func syncDisclosureRide() {
        guard let origin = waypoints.first, let destination = waypoints.last, waypoints.count >= 2 else {
            return
        }
        let key = "\(Self.coordinateKey(origin.coordinate))|\(Self.coordinateKey(destination.coordinate))"
        guard key != disclosureRideKey else { return }
        disclosureRideKey = key
        listDisclosure.reset()
        appliedFoodKeys = []
    }

    /// True when the summary already renders this place as a fuel row.
    /// Rounded coordinate, so a re-fetched pin of the same pump matches.
    func isShownAsFuelPlanRow(_ stop: SuggestedStop) -> Bool {
        fuelPlanCoordinateKeys.contains(Self.coordinateKey(stop.coordinate))
    }

    /// Identifier whose suffix is the in-range recommendations, in ride
    /// order. UI tests wait for these names instead of a station that is
    /// only a map pin.
    var recommendedFuelPlanAccessibilityID: String {
        let names = visibleFuelPlanEntries.compactMap { entry -> String? in
            guard case .recommended(let stop) = entry else { return nil }
            return stop.name
        }
        return "recommendedFuelPlan." + names.joined(separator: "|")
    }

    /// Gas stations on the rider's side of travel (no crossing oncoming
    /// traffic). Candidate pool for `fuelStops`; recomputed when the route
    /// or tank-interval search changes.
    private(set) var travelSideGasStations: [SuggestedStop] = [] {
        didSet { rebuildDistanceCache() }
    }

    /// Opposite-side pumps the pool added to fill a travel-side gap.
    private(set) var acrossDividedHighwayGasIDs: Set<UUID> = []

    func isAcrossDividedHighway(_ stop: SuggestedStop) -> Bool {
        stop.category == .gas && acrossDividedHighwayGasIDs.contains(stop.id)
    }

    /// Travel-side gas stations that have food within `fuelFoodRadiusMeters`.
    /// Fed into `planFuelStops` so a pump with food wins over a gas-only
    /// neighbor in the same tank window.
    private var gasStopsWithFood: Set<UUID> = []

    /// #69: the planner's meal-time tanks from the last replan, each the
    /// pumps that competed for it, best first.
    @ObservationIgnored private var mealWindowCandidateIDs: [[UUID]] = []
    /// Pumps already checked for food on this station list, with or without a hit.
    @ObservationIgnored private var foodCheckedPumpIDs: Set<UUID> = []
    /// Meal-window food searches spent on this station list.
    @ObservationIgnored private var mealFoodSearchesUsed = 0

    /// Pumps checked for food in each meal-time tank, best first.
    nonisolated static let mealFoodCandidatesPerTank = 3
    /// Meal-window food searches per station list (one ride's gas search).
    /// Pairing food under recommended stops is separate and not counted.
    nonisolated static let mealFoodSearchesPerRide = 12

    /// True when the ride is longer than one tank but the route has a stretch
    /// longer than the fuel range with no gas station found.
    var hasFuelGap = false {
        didSet { publishFuelPlanSnapshot() }
    }

    /// Each recommended (or applied) fuel stop paired with food found right
    /// next to it, so a rider can refuel and eat in one stop. Recomputed
    /// whenever those stops change by `refreshFoodNearFuelStops()`.
    var fuelFoodStops: [FuelFoodStop] = []

    /// IDs of the fuel stops the food pairing was last computed for. Lets us
    /// skip redundant (networked) food searches when `replanFuelStops()` runs
    /// but the chosen stops haven't actually changed — e.g. small tank-range
    /// tweaks that don't move any stop.
    private var pairedFuelStopIDs: Set<UUID> = []

    /// Quiet banner after a food stop is added (FP-3). Nil when nothing to undo.
    private(set) var foodStopUndo: FoodStopUndo?

    private var foodStopUndoClearTask: Task<Void, Never>?

    /// Brief "+12 mi · +18 min" line, or the miss / detour sentence.
    private(set) var roadPickToast: RoadPickToast?
    private var roadPickToastTask: Task<Void, Never>?
    private var roadPickUndoSnapshot: RoadPickSnapshot?
    private var roadPickCommit: RoadPickCommit?
    /// Bumped when a snap probe starts and when Remove or Undo drops one.
    /// A probe still in flight keeps the token it started with and inserts
    /// nothing once this has moved on.
    private(set) var roadPickSearch = 0
    /// The long-press snap. Remove and a newer press cancel it so a late
    /// probe cannot insert a via after the route has already moved on.
    private var roadPickGestureTask: Task<Void, Never>?
    /// When set, replaces `FeatureFlags.roadPickVia` for this plan. Tests
    /// turn the gesture on while the compile-time flag stays off.
    var roadPickEnabledOverride: Bool?
    private var roadPickEnabled: Bool { roadPickEnabledOverride ?? FeatureFlags.roadPickVia }

    static let roadPickMissCopy = "No road here."
    static let roadPickNoRouteCopy = "Plan a route first to pick a road."
    static let roadPickAlreadyCopy = "Already a stop here."
    static let roadPickDetourCopy = "Can't route through there cleanly"
    static let roadPickUndoSeconds: Double = 8
    static let roadPickNoticeSeconds: Double = 4

    /// Waits out a toast before it clears itself. The app sleeps for real;
    /// unit tests swap in their own clock so a slow run cannot outlive the
    /// toast before its assertions read it.
    var roadPickToastClock: @MainActor (Double) async -> Void = { seconds in
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// A handful of recommended places of interest along the ride — low-detour
    /// sights spread across the route that make good stops. Recomputed after
    /// each route change by `refreshHighlights()`.
    var rideHighlights: [SuggestedStop] = [] {
        didSet { rebuildDistanceCache() }
    }

    /// Distance along one corridor, published together with the generation
    /// those distances were measured against. A route change bumps
    /// `routeGeometryGeneration` and this value no longer matches, so readers
    /// project directly instead of keeping a mile mark from the previous line.
    private struct DistanceAlongRouteCache {
        var generation: Int
        var distances: [UUID: CLLocationDistance]
    }

    private var distanceAlongRouteCache = DistanceAlongRouteCache(generation: -1, distances: [:])

    /// Bumped when the polyline changes. Station edits reuse `cachedMeasuredRoute`
    /// so Select recommended does not rebuild the coast-to-coast line per array.
    /// Starts at 0, so a cache generation of -1 is stale until the first publish.
    private var routeGeometryGeneration = 0
    private var measuredRouteGeneration = -1
    private var cachedMeasuredRoute: RouteGeometry.MeasuredRoute?

    /// Bumped when highlights are cleared or refreshed. A description fetch
    /// from an older pass must not write over the newer list.
    private var highlightGeneration = 0

    /// When the rider plans to leave, or `nil` to assume leaving now. Drives
    /// the weather check so a ride planned for tomorrow morning is checked
    /// against tomorrow morning's forecast, not right now's.
    private(set) var departureDate: Date?

    /// The departure used for time-of-passing estimates. A picked time that
    /// has since passed falls back to "now" rather than a time in the past.
    var effectiveDeparture: Date {
        guard let departureDate, departureDate > Date() else { return Date() }
        return departureDate
    }

    /// Sets when the rider plans to leave (`nil` = now).
    ///
    /// The date picker fires on every wheel tick. Each tick only stores the
    /// date and arms one commit. After the wheel has been quiet, that commit
    /// cancels in-flight route or gas work and restarts it once — the route
    /// if the line is still calculating, gas if a search is running. An idle
    /// plan re-picks fuel stops and refreshes weather without a new search.
    func setDeparture(_ date: Date?) {
        guard date != departureDate else { return }
        departureDate = date
        scheduleDepartureCommit()
    }

    /// Quiet period after the last picker tick. Rapid ticks share one restart.
    nonisolated static let departureSettleDelay: Duration = .milliseconds(400)

    /// While the line is still calculating, a settled departure restarts that
    /// plan once so directions and the gas tail share the new time. While gas
    /// is in flight (or the line is up and gas has not published yet), only
    /// the gas search restarts. A finished plan re-picks stops locally.
    nonisolated static func planRestartForDepartureChange(
        isCalculating: Bool,
        isSearchingGas: Bool,
        hasLegs: Bool,
        loadState: GasLoadState
    ) -> DepartureRestart {
        if isCalculating { return .route }
        if hasLegs, isSearchingGas || loadState == .pending { return .gas }
        return .local
    }

    /// Only the latest picker tick may restart. An earlier tick was cancelled
    /// when the next one was armed.
    nonisolated static func shouldCommitDeparture(
        tick: Int,
        latestTick: Int,
        cancelled: Bool
    ) -> Bool {
        tick == latestTick && !cancelled
    }

    /// The fuel-gap warning is a coverage result. A cancelled, throttled, or
    /// otherwise incomplete search must not raise it, even if the planner
    /// would flag a dry stretch on the stations it happened to hold.
    nonisolated static func gasCoverageIsTrusted(
        status: GasSearchStatus,
        failed: Int,
        throttled: Int
    ) -> Bool {
        status == .completed && failed == 0 && throttled == 0
    }

    nonisolated static func shouldShowFuelGapWarning(
        hasFuelGap: Bool,
        coverageTrusted: Bool,
        loadState: GasLoadState,
        isCalculating: Bool,
        isSearchingGas: Bool
    ) -> Bool {
        hasFuelGap
            && coverageTrusted
            && (loadState == .loaded || loadState == .empty)
            && !isCalculating
            && !isSearchingGas
    }

    /// True only after the current generation published a search in which
    /// every sample returned. The gap warning reads this so a partial or
    /// throttled pool cannot say the tank does not reach.
    private var gasCoverageTrusted = false {
        didSet { publishFuelPlanSnapshot() }
    }

    /// Mile marks whose lookup throttled or failed. The planner must not
    /// treat the road between them as empty.
    private var unsearchedFuelDistances: [CLLocationDistance] = []

    var showsFuelGapWarning: Bool {
        Self.shouldShowFuelGapWarning(
            hasFuelGap: hasFuelGap,
            coverageTrusted: gasCoverageTrusted,
            loadState: gasLoadState,
            isCalculating: isCalculating,
            isSearchingGas: isSearchingGas
        )
    }

    private var departureTick = 0
    private var departureCommitTask: Task<Void, Never>?
    private var weatherGeneration = 0
    private var weatherTask: Task<Void, Never>?

    private func scheduleDepartureCommit() {
        departureTick += 1
        let tick = departureTick
        departureCommitTask?.cancel()
        gasLog.info("departure tick=\(tick, privacy: .public) armed")
        departureCommitTask = Task { await commitDepartureAfterSettle(tick: tick) }
    }

    private func commitDepartureAfterSettle(tick: Int) async {
        let waited = await Self.pauseForDepartureSettle()
        let commit = Self.shouldCommitDeparture(
            tick: tick,
            latestTick: departureTick,
            cancelled: Task.isCancelled || !waited
        )
        guard commit else {
            gasLog.info("departure drop tick=\(tick, privacy: .public) latest=\(self.departureTick, privacy: .public) reason=superseded")
            return
        }
        commitSettledDeparture(tick: tick)
    }

    private func commitSettledDeparture(tick: Int) {
        guard waypoints.count >= 2 else { return }
        let action = Self.planRestartForDepartureChange(
            isCalculating: isCalculating,
            isSearchingGas: isSearchingGas,
            hasLegs: !legs.isEmpty,
            loadState: gasLoadState
        )
        gasLog.info("departure commit tick=\(tick, privacy: .public) action=\(action.logName, privacy: .public) calculating=\(self.isCalculating, privacy: .public) searching=\(self.isSearchingGas, privacy: .public) gas=\(self.gasLoadState.logName, privacy: .public)")
        switch action {
        case .route:
            scheduleRecalculation()
        case .gas:
            scheduleGasSearch()
            scheduleWeatherRefresh()
            scheduleHotelSearch()
        case .local:
            guard !legs.isEmpty else { return }
            replanFuelStops()
            scheduleWeatherRefresh()
            scheduleHotelSearch()
        }
    }

    /// `false` when this settle wait was cancelled by a newer tick.
    private static func pauseForDepartureSettle() async -> Bool {
        do {
            try await Task.sleep(for: departureSettleDelay)
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    private func beginWeatherRefresh() -> Int {
        weatherGeneration += 1
        weatherTask?.cancel()
        return weatherGeneration
    }

    private func scheduleWeatherRefresh() {
        let generation = beginWeatherRefresh()
        weatherTask = Task { await refreshWeather(generation: generation) }
    }

    /// Drops a stale coverage flag so a restart cannot keep showing the
    /// fuel-gap warning from the search it just cancelled.
    private func invalidateFuelCoverage() {
        gasCoverageTrusted = false
        hasFuelGap = false
        unsearchedFuelDistances = []
    }

    /// Rain risk along the route at the rider's expected time of passing, or
    /// `nil` if unknown (weather unavailable) or not yet checked.
    var rainForecast: RouteRainForecast?

    /// True while the route's weather is being fetched.
    var isCheckingWeather = false

    /// Every forecast point on the current route with its hourly forecast.
    /// Kept so the map colours and the departure suggestion can be worked
    /// out for any departure without asking WeatherKit again.
    private(set) var rainProfile: RouteRainProfile?

    /// The route line split into stretches by rain chance at the time the
    /// rider passes. Built for `rainOverlayLegs`; read `visibleRainSegments`.
    private(set) var rainLineSegments: [RainLineSegment] = []

    /// The legs `rainLineSegments` was drawn from.
    private var rainOverlayLegs: [MKRoute] = []

    /// A departure that rides through less rain, or nil.
    private(set) var rainDepartureSuggestion: RainDepartureSuggestion?

    /// Rain stretches to draw, only while they still match the line on the
    /// map. A replan swaps `legs` before weather is checked again, and old
    /// colours must not sit on new geometry.
    var visibleRainSegments: [RainLineSegment] {
        guard !rainLineSegments.isEmpty,
              rainOverlayLegs.count == legs.count,
              zip(rainOverlayLegs, legs).allSatisfy({ $0 === $1 }) else { return [] }
        return rainLineSegments
    }

    /// "Leave at 10:30 AM to stay dry", or nil.
    var rainDepartureSuggestionText: String? {
        rainDepartureSuggestion.map { RouteRainTiming.suggestionText($0) }
    }

    /// Applies the suggested departure. The departure commit refreshes the
    /// fuel plan and weather as for any picked time.
    func acceptRainDepartureSuggestion() {
        guard let suggestion = rainDepartureSuggestion else { return }
        setDeparture(suggestion.departure)
    }

    private func clearRainOverlay() {
        rainProfile = nil
        rainLineSegments = []
        rainOverlayLegs = []
        rainDepartureSuggestion = nil
    }

    /// Publishes the profile for `departure` and arms the mid-ride alert.
    private func applyRainProfile(_ profile: RouteRainProfile?, departure: Date) async {
        rainProfile = profile
        guard let profile else {
            rainForecast = nil
            clearRainOverlay()
            await weatherNotifier.updateRainWarning(nil)
            await weatherNotifier.scheduleRainAhead(nil)
            return
        }
        rainForecast = profile.forecast(departure: departure)
        rainLineSegments = RouteRainTiming.segments(
            path: RouteWeatherService.routePath(alongLegs: legs),
            profile: profile,
            departure: departure
        )
        rainOverlayLegs = legs
        rainDepartureSuggestion = RouteRainTiming.betterDeparture(
            profile: profile,
            departure: departure,
            now: Date()
        )
        // Surface the same warning shown on screen as a local notification so
        // the rider is alerted even if they've stopped looking at the app.
        // The alerts are Pro; free riders see the warning and colours on screen.
        await weatherNotifier.updateRainWarning(proUnlocked ? rainWarning : nil)
        await scheduleRainAheadAlert(departure: departure)
    }

    /// Schedules a notification for shortly before the rider reaches the
    /// first wet stretch. iOS delivers it on time even when the app is
    /// suspended or closed mid-ride, because the system holds the trigger.
    private func scheduleRainAheadAlert(departure: Date) async {
        guard proUnlocked,
              let profile = rainProfile,
              let first = profile.firstRain(departure: departure, threshold: Self.rainChanceThreshold) else {
            await weatherNotifier.scheduleRainAhead(nil)
            return
        }
        let passing = departure.addingTimeInterval(first.sample.offsetFromDeparture)
        let percent = Int((first.chance * 100).rounded())
        await weatherNotifier.scheduleRainAhead(WeatherNotificationService.RainAhead(
            fireDate: passing.addingTimeInterval(-WeatherNotificationService.rainAheadLeadTime),
            message: "\(percent)% chance of rain about \(formattedRideDistance(first.sample.distanceAlongRoute)) into your ride, in roughly 20 minutes."
        ))
    }

    /// Precipitation chance (0...1) at or above which a rain warning is shown.
    static let rainChanceThreshold = 0.3

    private let weatherService = RouteWeatherService()

    /// Posts a local rain warning so the rider is alerted after they've put the
    /// phone away. Mirrors the on-screen `rainWarning`.
    private let weatherNotifier = WeatherNotificationService()

    /// A rider-facing rain warning, or `nil` when rain is unlikely / unknown.
    var rainWarning: String? {
        guard let forecast = rainForecast, forecast.maxChance >= Self.rainChanceThreshold else {
            return nil
        }
        let percent = Int((forecast.maxChance * 100).rounded())
        let formatter = MKDistanceFormatter()
        formatter.unitStyle = .abbreviated
        let whereText = formatter.string(fromDistance: forecast.distanceOfMaxChance)
        return "\(percent)% chance of rain along your route (around \(whereText) from start). Pack rain gear."
    }

    // MARK: - Waypoint management

    func addWaypoint(_ waypoint: Waypoint) {
        // Reject coordinates MapKit can't handle (invalid / NaN), which would
        // otherwise trip an assertion once they reach a route request or the map.
        guard waypoint.coordinate.isValidLocation else { return }
        // When the rider adds their first place, treat it as the destination
        // and seed the start with the current location so the route plots
        // from here immediately — no need to add a start point by hand.
        if waypoints.isEmpty, let here = currentLocation, here.isValidLocation {
            waypoints.append(Waypoint(name: "Current Location", coordinate: here))
        }
        // Later searches and contact addresses insert before the existing
        // destination so they become mid-ride stops, matching `addStop`.
        if waypoints.count >= 2 {
            waypoints.insert(waypoint, at: waypoints.count - 1)
        } else {
            waypoints.append(waypoint)
        }
        scrollToWaypointID = waypoint.id
        scheduleRecalculation()
    }

    /// Sets the ride origin. Replaces the first waypoint when one already
    /// exists (for example the auto-seeded current location) so a long-press
    /// does not insert a second start.
    func addStart(_ waypoint: Waypoint) {
        guard waypoint.coordinate.isValidLocation else { return }
        if waypoints.isEmpty {
            waypoints.append(waypoint)
        } else {
            waypoints[0] = waypoint
        }
        scrollToWaypointID = waypoints.first?.id
        scheduleRecalculation()
    }

    func addStop(from suggestion: SuggestedStop) {
        guard suggestion.coordinate.isValidLocation else { return }
        // A place already on the ride is not added again, even when a new
        // search returns it under a different name.
        guard !isStopOnRoute(suggestion) else { return }
        // Gas is buffered (AC-C5). Checking a pump must not re-route; Apply
        // inserts the set once. Food, sights, and other categories still
        // insert immediately.
        if suggestion.category == .gas {
            toggleBufferedGasStop(suggestion)
            return
        }
        // Lodging is buffered the same way. Checking a hotel must not
        // re-route; Apply inserts the overnight stop once.
        if suggestion.category == .lodging {
            toggleBufferedHotelStop(suggestion)
            return
        }
        // A highlight (list row or star pin) goes in ride order so fuel and
        // food stops already on the ride keep their places, then gets the
        // same quiet Undo banner as food (H-3).
        if isRideHighlight(suggestion) {
            // A second tap on the list row or the pin, even mid-replan
            // before the route keys refresh, never adds a duplicate.
            guard !isHighlightAdded(suggestion) else { return }
            insertHighlightStop(suggestion)
            addedHighlightStops.removeAll { Self.sameCoordinate($0.coordinate, suggestion.coordinate) }
            addedHighlightStops.append(suggestion)
            if let added = waypoints.first(where: { Self.sameCoordinate($0.coordinate, suggestion.coordinate) }) {
                presentFoodStopUndo(waypointID: added.id, name: added.name, isHighlight: true)
            }
            scheduleRecalculation()
            return
        }
        if suggestion.category == .food {
            appliedFoodKeys.insert(Self.coordinateKey(suggestion.coordinate))
        }
        insertStop(suggestion)
        if suggestion.category == .food,
           let added = waypoints.first(where: { Self.sameCoordinate($0.coordinate, suggestion.coordinate) }) {
            presentFoodStopUndo(waypointID: added.id, name: added.name)
        }
        scheduleRecalculation()
    }

    /// Removes the food stop named on the quiet banner and re-routes.
    func undoFoodStop() {
        guard let undo = foodStopUndo else { return }
        clearFoodStopUndo()
        guard let index = waypoints.firstIndex(where: { $0.id == undo.waypointID }) else { return }
        let removed = waypoints.remove(at: index)
        appliedFoodKeys.remove(Self.coordinateKey(removed.coordinate))
        scheduleRecalculation()
    }

    func clearFoodStopUndo() {
        foodStopUndoClearTask?.cancel()
        foodStopUndoClearTask = nil
        foodStopUndo = nil
    }

    /// Food keeps its 5 s banner. A highlight add re-routes the whole ride,
    /// so its banner stays up longer and is still readable at 5 s after
    /// the replan settles.
    nonisolated static let foodUndoSeconds: Double = 5
    nonisolated static let highlightUndoSeconds: Double = 8

    private func presentFoodStopUndo(waypointID: UUID, name: String, isHighlight: Bool = false) {
        foodStopUndoClearTask?.cancel()
        foodStopUndo = FoodStopUndo(waypointID: waypointID, name: name, isHighlight: isHighlight)
        let seconds = isHighlight ? Self.highlightUndoSeconds : Self.foodUndoSeconds
        foodStopUndoClearTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            if foodStopUndo?.waypointID == waypointID {
                foodStopUndo = nil
            }
        }
    }

    /// Checks or unchecks a gas stop. Does not change waypoints or legs.
    /// A pump already on the route is left unchecked.
    func toggleBufferedGasStop(_ stop: SuggestedStop) {
        guard stop.coordinate.isValidLocation, stop.category == .gas else { return }
        guard !isStopOnRoute(stop) else {
            bufferedGasStops.removeAll { Self.sameCoordinate($0.coordinate, stop.coordinate) }
            return
        }
        if let index = bufferedGasStops.firstIndex(where: { Self.sameCoordinate($0.coordinate, stop.coordinate) }) {
            bufferedGasStops.remove(at: index)
        } else {
            bufferedGasStops.append(stop)
        }
    }

    func isGasBuffered(_ stop: SuggestedStop) -> Bool {
        bufferedGasStops.contains { Self.sameCoordinate($0.coordinate, stop.coordinate) }
    }

    /// Recommended fuel stops the rider can still check (AC-C7). Food,
    /// past-range stations, and stops already on the route are left out.
    var selectableRecommendedFuelStops: [SuggestedStop] {
        fuelStops.filter { stop in
            stop.category == .gas
                && !isPastRangeFuelStop(stop)
                && !isStopOnRoute(stop)
        }
    }

    /// Label for the one-tap control above the buffered gas rows.
    var selectRecommendedButtonTitle: String {
        "Select recommended"
    }

    /// The control stays above the gas list while that list is collapsed.
    /// Applying the current recommendations leaves the corridor in
    /// `gasListStations` and would otherwise remove the row.
    var showsSelectRecommendedFuelButton: Bool {
        !selectableRecommendedFuelStops.isEmpty || !gasListStations.isEmpty
    }

    /// Copy next to the small spinner. The flag is set on the tap, before
    /// the scan, so this row can appear within half a second.
    nonisolated static let fuelSelectionStatus = "Finding fuel stops…"

    /// True from the tap until the route list takes the result. Set before
    /// any scan so `fuel.selecting.spinner` is on screen within half a
    /// second, including while a multi-second scan keeps the main actor free.
    private(set) var isSelectingRecommendedFuel = false

    /// The in-flight tap. A second tap waits for this one instead of
    /// inserting the same stops twice.
    private var recommendedFuelSelectionTask: Task<Void, Never>?

    /// Skips the per-assignment distance rebuild while one tap is writing
    /// several arrays. The tap measures once, off the main actor, at the end.
    private var suppressDistanceRebuild = false

    /// Bumped when a newer mile-mark result is published. A long-route rebuild
    /// that started earlier must not overwrite it with a different polyline.
    private var distanceRebuildToken = 0

    /// Greater than zero while stops and entries are changing together.
    /// Snapshots wait until the batch finishes so a row cannot publish
    /// halfway through.
    private var fuelListMutationDepth = 0

    /// Checks every recommended fuel stop from the start to the destination,
    /// in ride order, and adds that whole set in the same tap. The route is
    /// recalculated once. When the current line already has stations, the
    /// tap replans through `replanFuelStops` first so the inserted hops are
    /// the reserve cap (0.85 × tank), or the nearest station still inside
    /// the tank when that window is empty. A pump already on the route is a
    /// fill for that check, including one search added without `isGasFill`,
    /// so the next station is measured from that pump rather than the
    /// origin. A stop on the far side of a dry gap stays on the list and is
    /// not inserted. Past-range stations, other categories, and pumps
    /// already on the route stay out. Afterward none of those
    /// recommendations are still selectable. A pump the rider checked by
    /// hand, and that is not one of these recommendations, stays checked
    /// for Apply and is not routed by this tap.
    ///
    /// The travel-side scan, the fuel plan, and the route insert run off
    /// the main actor. Callers that need the inserted stops await this.
    /// The button does not: `startRecommendedFuelSelection` returns as soon
    /// as the flag is set.
    func toggleRecommendedFuelSelection() async {
        if let recommendedFuelSelectionTask {
            await recommendedFuelSelectionTask.value
            return
        }
        startRecommendedFuelSelection()
        if let recommendedFuelSelectionTask {
            await recommendedFuelSelectionTask.value
        }
    }

    /// Sets the spinner and returns before any scan. The sheet can paint
    /// `fuel.selecting.spinner` within half a second, and the main actor
    /// stays free for the rest of the scan even when that scan takes a few
    /// seconds.
    func startRecommendedFuelSelection() {
        guard recommendedFuelSelectionTask == nil else { return }
        isSelectingRecommendedFuel = true
        let task = Task { @MainActor in
            defer {
                self.isSelectingRecommendedFuel = false
                self.recommendedFuelSelectionTask = nil
            }
            // One turn for SwiftUI to draw the spinner before the snapshot.
            await Task.yield()
            await self.runRecommendedFuelSelection()
        }
        recommendedFuelSelectionTask = task
    }

    /// Snapshots sendable inputs, then awaits the whole selection off the
    /// main actor and assigns the result once.
    private func runRecommendedFuelSelection() async {
        let input = makeFuelSelectionInput()
        if !input.replan, !Self.hasSelectableFuel(input) {
            return
        }
        let output = await Task.detached(priority: .userInitiated) {
            Self.computeFuelSelection(input)
        }.value
        applyFuelSelection(output)
    }

    /// Copies coordinates and ids on the main actor. The scan that follows
    /// does not touch `MKMapItem` or `MKPolyline`.
    private func makeFuelSelectionInput() -> FuelSelectionInput {
        func station(_ stop: SuggestedStop) -> FuelSelectionStation {
            let coordinate = stop.coordinate
        return FuelSelectionStation(
            id: stop.id,
            name: stop.name,
            latitude: coordinate.latitude,
            longitude: coordinate.longitude,
            distance: stop.distanceAlongRoute,
            detour: stop.detourMeters,
            key: Self.coordinateKey(coordinate),
            isGas: stop.category == .gas
        )
        }
        var pastRangeIDs = Set<UUID>()
        var pastRangeKeys = Set<String>()
        for entry in fuelPlanEntries {
            guard case .pastRange(let stop) = entry else { continue }
            pastRangeIDs.insert(stop.id)
            pastRangeKeys.insert(Self.coordinateKey(stop.coordinate))
        }
        let corridorReady = plannedCorridor.contains(where: { $0.count > 1 })
        // FUEL-7: Select recommended scans only real pumps.
        let highlights = rideHighlights
        return FuelSelectionInput(
            stations: gasStations.filter { FuelPumpCheck.isFuelPump($0, highlights: highlights) }.map(station),
            existingFuelStops: fuelStops.map(station),
            existingRows: fuelPlanInputs().rows,
            buffered: bufferedGasStops.map(station),
            pastRangeIDs: pastRangeIDs,
            pastRangeKeys: pastRangeKeys,
            waypoints: waypoints.enumerated().map { index, waypoint in
                FuelSelectionWaypoint(
                    id: waypoint.id,
                    name: waypoint.name,
                    latitude: waypoint.coordinate.latitude,
                    longitude: waypoint.coordinate.longitude,
                    isGasFill: waypoint.isGasFill,
                    isOvernight: waypoint.isOvernight,
                    overnightHasGas: overnightIsFillUp(at: index),
                    key: Self.coordinateKey(waypoint.coordinate)
                )
            },
            queries: distanceQueries(),
            polylines: corridorReady ? Self.snapshotPolylines(plannedCorridor) : [],
            corridorGeneration: routeGeometryGeneration,
            tank: fuelRangeMeters,
            totalDistance: totalDistanceMeters,
            totalTravelTime: totalExpectedTravelTime,
            departure: effectiveDeparture,
            foodIDs: gasStopsWithFood,
            unsearched: unsearchedFuelDistances,
            drivesOnRight: RouteGeometry.drivesOnRight,
            replan: totalDistanceMeters > fuelRangeMeters && !gasStations.isEmpty,
            hasLegs: !legs.isEmpty,
            countsGasFills: !legs.isEmpty || corridorReady,
            showsGap: showsFuelGapWarning,
            driveLegs: cachedDriveLegs,
            usesMetric: AppSettings.usesMetricUnits,
            clock: fuelPlanningClock()
        )
    }

    /// One turn: waypoints, the fuel rows, and the cached sets. Distance
    /// rebuilds stay suppressed so each stored property does not measure
    /// the polyline again.
    private func applyFuelSelection(_ output: FuelSelectionOutput) {
        suppressDistanceRebuild = true
        defer { suppressDistanceRebuild = false }

        var stationsByID: [UUID: SuggestedStop] = [:]
        for stop in gasStations {
            stationsByID[stop.id] = stop
        }
        var fuelStopsByID: [UUID: SuggestedStop] = [:]
        for stop in fuelStops {
            fuelStopsByID[stop.id] = stop
        }
        func stop(for id: UUID) -> SuggestedStop? {
            stationsByID[id] ?? fuelStopsByID[id]
        }

        if output.didReplan {
            travelSideGasStations = output.poolIDs.compactMap { stationsByID[$0] }
            if !output.clearFuel {
                let plan = Self.fuelPlan(from: output.draft, stops: gasStations)
                fuelStops = plan.stops
                fuelPlanEntries = plan.entries
                hasFuelGap = output.planHasGap && gasCoverageTrusted
            }
        }

        if output.hasInserts {
            var waypointsByID: [UUID: Waypoint] = [:]
            for waypoint in waypoints {
                waypointsByID[waypoint.id] = waypoint
            }
            let existingIDs = Set(waypoints.map(\.id))
            var placed: [Waypoint] = []
            placed.reserveCapacity(output.placements.count)
            for placement in output.placements {
                switch placement {
                case .keep(let id):
                    if let waypoint = waypointsByID[id] {
                        placed.append(waypoint)
                    }
                case .insert(let id):
                    guard let stop = stop(for: id) else { continue }
                    placed.append(Self.waypoint(from: stop))
                }
            }
            if placed.count >= 2 {
                waypoints = placed
            }
            var bufferedByID: [UUID: SuggestedStop] = [:]
            for stop in bufferedGasStops {
                bufferedByID[stop.id] = stop
            }
            bufferedGasStops = output.keptBufferedIDs.compactMap { bufferedByID[$0] }
            if let added = waypoints.first(where: { !existingIDs.contains($0.id) }) {
                scrollToWaypointID = added.id
            }
            scheduleRecalculation()
        }

        // Drop in-flight rebuilds. They captured an earlier polyline and
        // would replace this projection before the list reads it.
        // Generation and distances publish together. A corridor that moved
        // while the scan ran does not keep that scan's mile marks.
        distanceRebuildToken &+= 1
        if output.corridorGeneration == routeGeometryGeneration {
            distanceAlongRouteCache = DistanceAlongRouteCache(
                generation: output.corridorGeneration,
                distances: output.distances
            )
        } else {
            distanceAlongRouteCache = DistanceAlongRouteCache(generation: -1, distances: [:])
        }
        onRouteCoordinateKeys = output.onRouteKeys
        fuelPlanCoordinateKeys = output.clearFuel ? [] : output.fuelPlanKeys
        onRouteGasDistances = output.onRouteGasDistances
        // Rows and labels swap together, after every other field is in place.
        var byID: [String: FuelPlanEntry] = [:]
        for entry in fuelPlanEntries {
            byID[entry.id] = entry
        }
        let visible = output.clearFuel
            ? []
            : output.visibleEntryIDs.compactMap { byID[$0] }
        fuelListPresentation = FuelListPresentation(
            visibleEntries: visible,
            labels: output.clearFuel ? FuelRowLabelSet() : output.labels
        )
    }

    /// True when a waypoint already sits on this place. Matching is the
    /// coordinate rounded to three decimals (~111 m), so a re-fetched pin
    /// with a new name still counts as the stop the rider applied.
    func isStopOnRoute(_ stop: SuggestedStop) -> Bool {
        onRouteCoordinateKeys.contains(Self.coordinateKey(stop.coordinate))
    }

    /// A station the fuel list marks past the tank. Never part of the
    /// one-tap recommended selection, even if it also sits in `fuelStops`.
    func isPastRangeFuelStop(_ stop: SuggestedStop) -> Bool {
        fuelPlanEntries.contains { entry in
            guard case .pastRange(let past) = entry else { return false }
            return past.id == stop.id || Self.sameCoordinate(past.coordinate, stop.coordinate)
        }
    }

    /// True when `distance` is farther than the tank from the last fill the
    /// rider can use: the start, an applied gas stop, or an in-range
    /// recommendation. Recommended stops themselves are inside that window.
    /// A planned evening with no hotel is not a fill, so it is not an anchor.
    func isBeyondRemainingRange(distanceAlongRoute distance: CLLocationDistance) -> Bool {
        // While the line or the gas search is still in flight the anchors
        // are partial: `fuelStops` is empty or covers only the first part of
        // the ride, so a long route flagged its destination "Past your
        // range" during loading and dropped the flag once the plan landed
        // (build 11, Atlanta to Denver). Only a finished plan decides range.
        if isFuelCoverageInFlight { return false }
        if isRecommendedFuelDistance(distance) { return false }
        return Self.hopExceedsTank(
            distance: distance,
            anchors: remainingRangeAnchors,
            tank: fuelRangeMeters
        )
    }

    /// True while the route or its gas search has not finished. Range
    /// captions wait for the final fuel plan instead of flashing on the
    /// partial one.
    var isFuelCoverageInFlight: Bool {
        isCalculating || isSearchingGas
    }

    /// The hop from the farthest anchor still before `distance` exceeds the
    /// tank. Anchors are fills and in-range recommendations, not day boundaries.
    nonisolated static func hopExceedsTank(
        distance: CLLocationDistance,
        anchors: [CLLocationDistance],
        tank: CLLocationDistance
    ) -> Bool {
        guard distance.isFinite, distance > 0, tank > 0 else { return false }
        let previous = anchors
            .filter { $0.isFinite && $0 < distance - FuelStopRidingTime.sameStopToleranceMeters }
            .max() ?? 0
        return distance - previous > tank
    }

    /// A waypoint past the tank from the previous fill. Nil legs, or a list
    /// that does not match the published route, are not labeled. The distance
    /// is the polyline length, the same meters as the fuel anchors — not the
    /// day segment drawn in the caption.
    func waypointIsBeyondRemainingRange(at index: Int) -> Bool {
        guard index > 0, legs.count + 1 == waypoints.count else { return false }
        return isBeyondRemainingRange(distanceAlongRoute: waypointDistance(at: index))
    }

    /// Shown on a fuel stop whose hop from the previous fill is longer
    /// than the full tank. A hop inside the tank, even past the 170 mi
    /// reserve, keeps its mileage and has no note.
    /// Nonisolated so the note helper and the nonisolated planner tests can
    /// read it; the class is `@MainActor`.
    nonisolated static let pastRangeNotice = "Past your range"

    /// FUEL-9: the leg that starts at a fuel stop is past the reserve
    /// (`fuelSafetyFactor` × tank) but still inside the tank. Nil at or
    /// under the reserve, and past the tank (that is the dry-gap warning).
    nonisolated static func tightLegWarning(
        nextLegMeters: CLLocationDistance,
        tankMeters: CLLocationDistance,
        usesMetric: Bool = AppSettings.usesMetricUnits
    ) -> String? {
        guard nextLegMeters.isFinite, tankMeters > 0,
              nextLegMeters > tankMeters * fuelSafetyFactor,
              nextLegMeters <= tankMeters else { return nil }
        let unit: CLLocationDistance = usesMetric ? 1_000 : AppSettings.metersPerMile
        let value = Int((nextLegMeters / unit).rounded())
        return "Tight leg: \(value) \(usesMetric ? "km" : "mi"), fill up here"
    }

    /// Along-route length of the leg that starts at `distance`: to the next
    /// fill (stop, rider gas fill, or overnight) or the destination.
    nonisolated static func nextLegMeters(
        from distance: CLLocationDistance,
        marks: [CLLocationDistance],
        totalDistance: CLLocationDistance
    ) -> CLLocationDistance? {
        guard distance.isFinite, totalDistance > distance else { return nil }
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        let next = (marks + [totalDistance])
            .filter { $0.isFinite && $0 > distance + tolerance }
            .min() ?? totalDistance
        return next - distance
    }

    /// Captions the route list draws under the stop name, in order.
    func waypointRangeNotices(at index: Int) -> [String] {
        var notices: [String] = []
        if let tight = waypointTightLegWarning(at: index) {
            notices.append(tight)
        } else if waypointIsBeyondRemainingRange(at: index) {
            notices.append(Self.pastRangeNotice)
        }
        if let note = overnightFillUpNotice(at: index) {
            notices.append(note)
        } else if let note = overnightNoGasNote(at: index) {
            notices.append(note)
        }
        if let note = overnightWindowNote(at: index) {
            notices.append(note)
        }
        return notices
    }

    /// "Arrives after your hotel time" (or before) on an Overnight reached
    /// outside the hotel window (#65). The arrival is that riding day's
    /// clock: riding time plus stop allowances from its start.
    func overnightWindowNote(at index: Int) -> String? {
        guard FeatureFlags.hotelsAlongRoute,
              waypoints.indices.contains(index), index > 0,
              waypoints[index].isOvernight,
              cachedDriveLegs.count + 1 == waypoints.count else { return nil }
        let distance = waypointDistance(at: index)
        let dayStart = dayStartMeters(for: distance - FuelStopRidingTime.sameStopToleranceMeters * 2)
        let startMinutes = dayStart <= FuelStopRidingTime.sameStopToleranceMeters
            ? HotelAlongRoute.firstDayStartMinutes(
                departureMinutes: HotelAlongRoute.minutes(from: Self.departureOverride ?? effectiveDeparture),
                targetMinutes: hotelTargetMinutes
            )
            : HotelAlongRoute.morningDepartureMinutes
        let arrival = HotelAlongRoute.arrivalMinutes(
            atDistance: distance,
            legs: cachedDriveLegs,
            dayStartDistance: dayStart,
            departureMinutes: startMinutes,
            stops: rideClockStops(includingFuelStops: true),
            hotelMinutes: hotelTargetMinutes,
            zones: routeZones
        )
        return HotelAlongRoute.outsideWindowNote(arrivalMinutes: arrival, targetMinutes: hotelTargetMinutes)
    }

    /// FUEL-9: on a gas stop already on the route, the ridden leg to the
    /// next fill (gas, overnight, or the destination) is past the reserve
    /// but inside the tank.
    func waypointTightLegWarning(at index: Int) -> String? {
        guard index > 0, index < waypoints.count - 1,
              cachedDriveLegs.count + 1 == waypoints.count,
              waypoints[index].isGasFill else { return nil }
        var next = waypoints.count - 1
        for later in (index + 1)..<waypoints.count where isTankFill(at: later) {
            next = later
            break
        }
        let leg = waypointDistance(at: next) - waypointDistance(at: index)
        return Self.tightLegWarning(nextLegMeters: leg, tankMeters: fuelRangeMeters)
    }

    /// Nil when `hop` still fits in the tank, including a 193 mi hop on a
    /// 200 mi tank. "Past your range" only when the nearest station is farther
    /// than the tank.
    nonisolated static func pastRangeNote(
        hopMeters: CLLocationDistance,
        tankMeters: CLLocationDistance
    ) -> String? {
        guard hopMeters.isFinite, tankMeters > 0, hopMeters > tankMeters else { return nil }
        return pastRangeNotice
    }

    /// Miles from the previous fill (or the start) to this station, using
    /// the same anchors as the fuel-row caption.
    func fuelHopMeters(for stop: SuggestedStop) -> CLLocationDistance {
        let distance = cachedDistance(for: stop)
        guard distance.isFinite else { return 0 }
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        let previous = fuelRidingAnchorDistances(including: distance)
            .filter { $0.isFinite && $0 < distance - tolerance }
            .max() ?? 0
        return max(0, distance - previous)
    }

    /// The fuel-list note for this station. Recommended stops inside the
    /// tank, including those past the reserve, return nil. A station the
    /// plan marks past the tank always gets the note.
    func fuelListNote(for stop: SuggestedStop) -> String? {
        let pastEntry = fuelPlanEntries.contains { entry in
            guard case .pastRange(let past) = entry else { return false }
            return Self.sameFuelPlace(past, stop)
        }
        if pastEntry { return Self.pastRangeNotice }
        return Self.pastRangeNote(hopMeters: fuelHopMeters(for: stop), tankMeters: fuelRangeMeters)
    }

    private var remainingRangeAnchors: [CLLocationDistance] {
        var anchors: [CLLocationDistance] = [0]
        anchors.append(contentsOf: gasFillDistances)
        anchors.append(contentsOf: fuelStops.map { fuelAnchorDistance($0) })
        return anchors
    }

    /// Mile mark for one recommendation. A projection that collapsed to the
    /// origin keeps the distance already stored on the stop, so a hotel is
    /// not "past your range" just because the cache missed the pump.
    private func fuelAnchorDistance(_ stop: SuggestedStop) -> CLLocationDistance {
        RouteGeometry.preferredDistanceAlongRoute(
            projected: cachedDistance(for: stop),
            known: stop.distanceAlongRoute
        )
    }

    private func isRecommendedFuelDistance(_ distance: CLLocationDistance) -> Bool {
        fuelStops.contains {
            abs(cachedDistance(for: $0) - distance) <= FuelStopRidingTime.sameStopToleranceMeters
        }
    }

    /// Drops the checked set. The planned route is unchanged.
    func clearBufferedGasStops() {
        bufferedGasStops = []
    }

    /// Inserts every checked gas stop in ride order, then routes once.
    /// Stops already on the route, and repeats of the same coordinate in
    /// the checked set, are dropped.
    func applyBufferedGasStops() {
        var seen = Set<String>()
        let stops = bufferedGasStops
            .sorted { $0.distanceAlongRoute < $1.distanceAlongRoute }
            .filter { stop in
                guard !isStopOnRoute(stop) else { return false }
                return seen.insert(Self.coordinateKey(stop.coordinate)).inserted
            }
        bufferedGasStops = []
        guard !stops.isEmpty else { return }
        let polylines = plannedCorridor
        if waypoints.count >= 2, !polylines.isEmpty {
            waypoints = Self.waypoints(
                waypoints,
                inserting: stops,
                along: polylines,
                totalDistance: totalDistanceMeters
            )
        } else {
            for stop in stops {
                insertStop(stop, scrolling: false)
            }
        }
        // The sheet stays where the rider left it. Scrolling to the new
        // waypoint reopened the gas list under their thumb.
        scheduleRecalculation()
        // Applied fills join the food-pairing set (FP-4). The replan also
        // refreshes; this covers the gap before the new line publishes.
        Task { await refreshFoodNearFuelStops() }
    }

    /// Checks or unchecks a hotel. Does not change waypoints or legs.
    /// The evening is the one whose options contain this place, or day 1
    /// when the list has not been published yet.
    func toggleBufferedHotelStop(_ stop: SuggestedStop) {
        let day = hotelEvenings.first { evening in
            evening.options.contains { Self.sameCoordinate($0.coordinate, stop.coordinate) }
        }?.dayNumber ?? 1
        toggleBufferedHotelStop(stop, onEvening: day)
    }

    /// The list row calls this before the toggle, including when the row
    /// bails out. A missing line means the button action never ran.
    func noteHotelRowTap(name: String, day: Int, onRoute: Bool) {
        hotelLog.info("row name=\(name, privacy: .public) day=\(day, privacy: .public) onRoute=\(onRoute, privacy: .public) \(self.hotelLodgingProbe, privacy: .public)")
    }

    /// Radio for one evening: a second hotel replaces the first. Tapping the
    /// hotel already checked for that evening clears it, the same gesture as
    /// a fuel stop. Other evenings stay.
    func toggleBufferedHotelStop(_ stop: SuggestedStop, onEvening dayNumber: Int) {
        let key = Self.coordinateKey(stop.coordinate)
        guard stop.coordinate.isValidLocation, stop.category == .lodging else {
            hotelLog.info("return reason=not-lodging name=\(stop.name, privacy: .public) day=\(dayNumber, privacy: .public)")
            return
        }
        guard dayNumber > 0 else {
            hotelLog.info("return reason=day name=\(stop.name, privacy: .public) day=\(dayNumber, privacy: .public)")
            return
        }
        guard !isStopOnRoute(stop) else {
            hotelLog.info("return reason=onRoute name=\(stop.name, privacy: .public) day=\(dayNumber, privacy: .public) key=\(key, privacy: .public)")
            bufferedHotelStops.removeAll { Self.sameCoordinate($0.coordinate, stop.coordinate) }
            let days = checkedHotelByDay.filter { $0.value == key }.map(\.key)
            for day in days {
                checkedHotelByDay.removeValue(forKey: day)
            }
            return
        }
        let checked = HotelAlongRoute.checkedKeys(
            selecting: key,
            onDay: dayNumber,
            current: checkedHotelByDay
        )
        let allowed = Set(checked.values)
        bufferedHotelStops.removeAll { stop in
            !allowed.contains(Self.coordinateKey(stop.coordinate))
        }
        if checked[dayNumber] == key, !bufferedHotelStops.contains(where: { Self.coordinateKey($0.coordinate) == key }) {
            bufferedHotelStops.append(stop)
        }
        checkedHotelByDay = checked
        hotelLog.info("\(self.hotelLodgingProbe, privacy: .public)")
    }

    /// Evening 1, for the planning list and the test log. Checked key, how
    /// many options are still published, and whether a lookup is in flight.
    /// Launch argument for the long-route smoke UI test. Off in normal
    /// launches, so the probe below is never computed for a rider.
    nonisolated static let rideSummaryProbeArgument = "-RideSummaryProbe"

    /// UI-test-only fixed departure: `-RideDepartureOverride 2026-10-23T08:00`
    /// (local wall-clock time; rolled forward to the next future day so
    /// MapKit never routes for the past). Honored only alongside `-RideSummaryProbe`, so a normal
    /// launch can never pin the clock. Lets iPhone and iPad runs split days
    /// identically regardless of when the suite starts. Only the day-split
    /// (hotel evening) schedule uses it: giving MapKit an explicit departure
    /// changes the route itself (1,550 mi vs 1,622 mi Atlanta-Denver).
    nonisolated static let departureOverrideArgument = "-RideDepartureOverride"

    /// UI-test-only tank: `-RideTankMiles 170`. Honored only with
    /// `-RideSummaryProbe` so a normal launch cannot pin the slider.
    nonisolated static let tankMilesOverrideArgument = "-RideTankMiles"

    nonisolated static func tankMetersOverride(arguments: [String]) -> CLLocationDistance? {
        guard arguments.contains(rideSummaryProbeArgument),
              let i = arguments.firstIndex(of: tankMilesOverrideArgument),
              i + 1 < arguments.count,
              let miles = Double(arguments[i + 1]),
              miles > 0 else { return nil }
        return miles * AppSettings.metersPerMile
    }

    nonisolated static func departureOverride(
        arguments: [String], timeZone: TimeZone = .current, now: Date = Date()
    ) -> Date? {
        guard arguments.contains(rideSummaryProbeArgument),
              let i = arguments.firstIndex(of: departureOverrideArgument),
              i + 1 < arguments.count else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd'T'HH:mm"
        guard var date = f.date(from: arguments[i + 1]) else { return nil }
        // MapKit routes against the departure, and a past one changes the
        // route itself. Keep the wall-clock time, roll to its next future day.
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        while date <= now {
            guard let next = cal.date(byAdding: .day, value: 1, to: date) else { return nil }
            date = next
        }
        return date
    }

    nonisolated static let departureOverride: Date? =
        departureOverride(arguments: ProcessInfo.processInfo.arguments)

    /// One line the long-route smoke test reads: total miles, each riding
    /// day's miles, which days carry "Past your range" on the route list and
    /// in the gas list, hotel counts per evening, and whether a search is
    /// still running.
    var rideSummaryProbe: String {
        let mile = AppSettings.metersPerMile
        func miles(_ meters: CLLocationDistance) -> String {
            String(format: "%.1f", max(0, meters) / mile)
        }
        let days = rideDays
        let scale = summaryDistanceScale
        let dayMiles = days.map { "\($0.dayNumber):\(miles(($0.endDistance - $0.startDistance) * scale))" }
        func day(for distance: CLLocationDistance) -> Int? {
            let tolerance = FuelStopRidingTime.sameStopToleranceMeters
            return days.first { distance > $0.startDistance + tolerance && distance <= $0.endDistance + tolerance }?.dayNumber
                ?? days.last?.dayNumber
        }
        var routeRange = Set<Int>()
        if waypoints.count >= 2 {
            for index in 1..<waypoints.count where waypointIsBeyondRemainingRange(at: index) {
                if let number = day(for: waypointDistance(at: index)) { routeRange.insert(number) }
            }
        }
        let gasRange = gasListStations.isEmpty
            ? []
            : gasListGrouping.days.filter(\.pastRange).map(\.dayNumber)
        let hotels = hotelEvenings.map { "\($0.dayNumber):\($0.options.count)" }
        let empty = hotelEvenings.filter { $0.options.isEmpty }.map { "\($0.dayNumber)" }
        let loading = isCalculating || isSearchingGas || isSearchingHotels
        let fuel = fuelStops.map { miles(cachedDistance(for: $0)) }
        return [
            "total=\(miles(totalDistanceMeters))",
            "days=\(dayMiles.joined(separator: ","))",
            "routePastRange=\(routeRange.sorted().map(String.init).joined(separator: ","))",
            "gasPastRange=\(gasRange.map(String.init).joined(separator: ","))",
            "hotels=\(hotels.joined(separator: ","))",
            "noLodging=\(empty.joined(separator: ","))",
            "tank=\(miles(fuelRangeMeters))",
            "fuel=\(fuel.joined(separator: ","))",
            "loading=\(loading)",
        ].joined(separator: " ")
    }

    var hotelLodgingProbe: String {
        let evening = hotelEvenings.first { $0.dayNumber == 1 } ?? hotelEvenings.first
        let day = evening?.dayNumber ?? 0
        let names = evening?.options.map(\.name).joined(separator: "|") ?? ""
        let checkedName = evening?.options.first { isHotelBuffered($0) }?.name ?? "none"
        let key = checkedHotelByDay[day] ?? "none"
        return "day=\(day) options=\(evening?.options.count ?? 0) names=\(names) checked=\(checkedName) key=\(key) loading=\(isSearchingHotels) failed=\(hotelLoadFailed) buffered=\(bufferedHotelStops.count)"
    }

    func isHotelBuffered(_ stop: SuggestedStop) -> Bool {
        bufferedHotelStops.contains { Self.sameCoordinate($0.coordinate, stop.coordinate) }
    }

    func clearBufferedHotelStops() {
        bufferedHotelStops = []
        checkedHotelByDay = [:]
    }

    /// Inserts one checked hotel per evening, then routes once.
    /// Each inserted stop is an overnight: the next morning's riding clock
    /// and the next tank both start there. Fuel already on the ride is kept
    /// and replanned per leg.
    func applyBufferedHotelStops() {
        let wanted = HotelAlongRoute.keysToApply(checkedHotelByDay)
        var byKey: [String: SuggestedStop] = [:]
        for stop in bufferedHotelStops {
            let key = Self.coordinateKey(stop.coordinate)
            if byKey[key] == nil {
                byKey[key] = stop
            }
        }
        let stops = wanted.compactMap { key -> SuggestedStop? in
            guard let stop = byKey[key], stop.category == .lodging, !isStopOnRoute(stop) else { return nil }
            return stop
        }
        .sorted { $0.distanceAlongRoute < $1.distanceAlongRoute }
        bufferedHotelStops = []
        checkedHotelByDay = [:]
        guard !stops.isEmpty else { return }
        let existingIDs = Set(waypoints.map(\.id))
        let polylines = plannedCorridor
        if waypoints.count >= 2, !polylines.isEmpty {
            waypoints = Self.waypoints(
                waypoints,
                inserting: stops,
                along: polylines,
                totalDistance: totalDistanceMeters
            )
        } else {
            for stop in stops {
                insertStop(stop)
            }
        }
        if let added = waypoints.first(where: { !existingIDs.contains($0.id) }) {
            scrollToWaypointID = added.id
        }
        scheduleRecalculation(preservingFuel: true)
    }

    /// The rider's evening target. Does not redraw the route; the 6 PM
    /// point moves along the line already drawn.
    func setHotelTarget(minutes: Int) {
        let clamped = min(max(minutes, 0), 24 * 60 - 1)
        guard clamped != hotelTargetMinutes else { return }
        hotelTargetMinutes = clamped
        scheduleHotelSearch()
    }

    func retryHotelSearch() {
        guard !legs.isEmpty, !isCalculating else { return }
        scheduleHotelSearch()
    }

    /// Places `stops` among existing waypoints by distance along `polylines`.
    /// The destination stays last.
    nonisolated static func waypoints(
        _ waypoints: [Waypoint],
        inserting stops: [SuggestedStop],
        along polylines: [[CLLocationCoordinate2D]],
        totalDistance: CLLocationDistance
    ) -> [Waypoint] {
        guard waypoints.count >= 2 else {
            var occupied = Set(waypoints.map { coordinateKey($0.coordinate) })
            let added = stops.compactMap { stop -> Waypoint? in
                let key = coordinateKey(stop.coordinate)
                guard occupied.insert(key).inserted else { return nil }
                return waypoint(from: stop)
            }
            return waypoints + added
        }
        // One measurement for every middle stop. A start-and-end ride has
        // nothing to project, and rebuilding the line per stop was the hitch.
        let measured: RouteGeometry.MeasuredRoute? = waypoints.count > 2
            && polylines.contains(where: { $0.count > 1 })
            ? RouteGeometry.MeasuredRoute(polylines: polylines)
            : nil
        var placed: [(distance: CLLocationDistance, waypoint: Waypoint)] = []
        for (index, waypoint) in waypoints.enumerated() {
            let distance: CLLocationDistance
            if index == 0 {
                distance = 0
            } else if index == waypoints.count - 1 {
                distance = .greatestFiniteMagnitude
            } else if let measured {
                distance = RouteGeometry.distanceAlongRoute(of: waypoint.coordinate, on: measured)
            } else if polylines.isEmpty {
                distance = totalDistance * Double(index) / Double(waypoints.count)
            } else {
                distance = 0
            }
            placed.append((distance, waypoint))
        }
        var occupied = Set(waypoints.map { coordinateKey($0.coordinate) })
        for stop in stops.sorted(by: { $0.distanceAlongRoute < $1.distanceAlongRoute }) {
            let key = coordinateKey(stop.coordinate)
            guard occupied.insert(key).inserted else { continue }
            let waypoint = waypoint(from: stop)
            let index = placed.firstIndex { $0.distance > stop.distanceAlongRoute } ?? placed.count
            placed.insert((stop.distanceAlongRoute, waypoint), at: index)
        }
        return placed.map(\.waypoint)
    }

    private func insertStop(_ suggestion: SuggestedStop, scrolling: Bool = true) {
        guard !waypoints.contains(where: { Self.sameCoordinate($0.coordinate, suggestion.coordinate) }) else {
            return
        }
        let waypoint = Self.waypoint(from: suggestion)
        if waypoints.count >= 2 {
            waypoints.insert(waypoint, at: waypoints.count - 1)
        } else {
            waypoints.append(waypoint)
        }
        if scrolling {
            scrollToWaypointID = waypoint.id
        }
    }

    /// Puts a highlight before the first middle stop that sits farther along
    /// the ride. Reads the measurement already taken for this line (built off
    /// the main actor for long rides); with none yet, the stop goes before
    /// the destination like any other added stop. The sheet does not scroll:
    /// the banner confirms the add.
    private func insertHighlightStop(_ stop: SuggestedStop) {
        guard !waypoints.contains(where: { Self.sameCoordinate($0.coordinate, stop.coordinate) }) else { return }
        guard waypoints.count > 2,
              measuredRouteGeneration == routeGeometryGeneration,
              let route = cachedMeasuredRoute else {
            insertStop(stop, scrolling: false)
            return
        }
        let along = cachedDistance(for: stop)
        let middle = waypoints.dropFirst().dropLast().map(\.coordinate)
        let index = Self.rideOrderIndex(
            forStopAt: along,
            middleDistances: middle.map { RouteGeometry.distanceAlongRoute(of: $0, on: route) }
        )
        waypoints.insert(Self.waypoint(from: stop), at: index)
    }

    /// Index in the full waypoint list (start at 0, destination last) for a
    /// stop `along` meters into the ride, given the mile marks of the middle
    /// stops in their current order.
    nonisolated static func rideOrderIndex(
        forStopAt along: CLLocationDistance,
        middleDistances: [CLLocationDistance]
    ) -> Int {
        if let later = middleDistances.firstIndex(where: { $0 > along }) {
            return later + 1
        }
        return middleDistances.count + 1
    }

    private nonisolated static func waypoint(from suggestion: SuggestedStop) -> Waypoint {
        Waypoint(
            name: suggestion.name,
            coordinate: suggestion.coordinate,
            isGasFill: suggestion.category == .gas,
            isOvernight: suggestion.category == .lodging
        )
    }

    /// A gas stop, or an Overnight with a named fill-up (GLOSSARY.md: Fill,
    /// #61, build 20). Without one, fuel carries over from the previous Fill.
    /// `overnightHasGas` is `overnightIsFillUp(at:)`.
    nonisolated static func isTankFill(isGasFill: Bool, isOvernight: Bool, overnightHasGas: Bool) -> Bool {
        isGasFill || (isOvernight && overnightHasGas)
    }

    /// The one rule behind every fuel number (build 20, Ralph): the tank is
    /// full only after a named fill-up, otherwise it is the leftover fuel
    /// from the last Fill. Tight-leg warnings, fuel rows, suggested stops,
    /// Select recommended and the last-leg line all ask this.
    func isTankFill(at index: Int) -> Bool {
        guard waypoints.indices.contains(index) else { return false }
        let waypoint = waypoints[index]
        return Self.isTankFill(
            isGasFill: waypoint.isGasFill,
            isOvernight: waypoint.isOvernight,
            overnightHasGas: overnightIsFillUp(at: index)
        )
    }

    /// An Overnight is a Fill only when a gas station is within this far
    /// along the route, either side of it (#61).
    nonisolated static let overnightGasMeters: CLLocationDistance = 5 * AppSettings.metersPerMile
    /// A station farther than this off the route doesn't count for the
    /// Overnight, even when it's close to the hotel.
    nonisolated static let overnightGasMaxDetourMeters: CLLocationDistance = AppSettings.metersPerMile
    nonisolated static let noGasNearHotelNotice = "No gas near this hotel"

    /// Whether a pump on the route sits within 5 mi along it of the
    /// Overnight at `overnightMeters`. `pumps` are (distance along the
    /// route, distance off it).
    nonisolated static func overnightHasGas(
        overnightMeters: CLLocationDistance,
        pumps: [(distance: CLLocationDistance, detour: CLLocationDistance)]
    ) -> Bool {
        guard overnightMeters.isFinite else { return false }
        return pumps.contains { pump in
            pump.distance.isFinite && pump.detour.isFinite
                && pump.detour <= overnightGasMaxDetourMeters
                && abs(pump.distance - overnightMeters) <= overnightGasMeters
        }
    }

    /// Whether the waypoint at `index` is an Overnight with a named fill-up
    /// station. False for every other waypoint.
    func overnightIsFillUp(at index: Int) -> Bool {
        overnightFillUpPump(at: index) != nil
    }

    /// "No gas near this hotel" on an Overnight once the gas search near it
    /// is done and found no pump on the route within 5 mi (#61).
    func overnightNoGasNote(at index: Int) -> String? {
        guard waypoints.indices.contains(index), index > 0, index < waypoints.count - 1,
              waypoints[index].isOvernight,
              cachedDriveLegs.count + 1 == waypoints.count,
              !isSearchingGas else { return nil }
        let distance = waypointDistance(at: index)
        // A failed search sample near the hotel: unknown, so say nothing.
        if unsearchedFuelDistances.contains(where: { abs($0 - distance) <= Self.fuelSearchCoverStepMeters }) {
            return nil
        }
        return overnightIsFillUp(at: index) ? nil : Self.noGasNearHotelNotice
    }

    /// Ralph (build 20): the station an Overnight's row names as its
    /// fill-up. Same pumps as the #61 Fill check (on the route, within 5 mi
    /// along it); the closest one to the hotel wins. Nil until the gas
    /// search is done, so the row never names a pump half-found.
    func overnightFillUpStation(at index: Int) -> (station: SuggestedStop, metersFromHotel: CLLocationDistance)? {
        guard cachedDriveLegs.count + 1 == waypoints.count, !isSearchingGas else { return nil }
        return overnightFillUpPump(at: index)
    }

    /// The pump behind `overnightIsFillUp` and the row's "Fill up" line.
    /// Search progress does not gate it: the fuel plan runs inside the search
    /// and must see the pumps it has found. A sample near the hotel that
    /// failed is unknown, so nothing is named.
    private func overnightFillUpPump(at index: Int) -> (station: SuggestedStop, metersFromHotel: CLLocationDistance)? {
        guard waypoints.indices.contains(index), index > 0, index < waypoints.count - 1,
              waypoints[index].isOvernight else { return nil }
        let hotel = waypoints[index]
        let overnightMeters = waypointDistance(at: index)
        if unsearchedFuelDistances.contains(where: { abs($0 - overnightMeters) <= Self.fuelSearchCoverStepMeters }) {
            return nil
        }
        let highlights = rideHighlights
        let hotelLocation = CLLocation(latitude: hotel.coordinate.latitude, longitude: hotel.coordinate.longitude)
        let candidates = gasStations
            .filter { FuelPumpCheck.isFuelPump($0, highlights: highlights) }
            .filter { pump in
                Self.overnightHasGas(
                    overnightMeters: overnightMeters,
                    pumps: [(distance: pump.distanceAlongRoute, detour: pump.detourMeters)]
                )
            }
            .map { pump -> (station: SuggestedStop, metersFromHotel: CLLocationDistance) in
                (pump, hotelLocation.distance(from: CLLocation(latitude: pump.coordinate.latitude, longitude: pump.coordinate.longitude)))
            }
        return candidates.min { lhs, rhs in
            if abs(lhs.metersFromHotel - rhs.metersFromHotel) > 1 { return lhs.metersFromHotel < rhs.metersFromHotel }
            return lhs.station.name < rhs.station.name
        }
    }

    /// "Fill up: Alt 180, 2 mi from hotel" on an Overnight whose row names
    /// its nearby station. Nil when there is no such station.
    func overnightFillUpNotice(at index: Int) -> String? {
        guard let found = overnightFillUpStation(at: index) else { return nil }
        return Self.fillUpNotice(
            stationName: found.station.name,
            metersFromHotel: found.metersFromHotel,
            usesMetric: AppSettings.usesMetricUnits
        )
    }

    nonisolated static func fillUpNotice(
        stationName: String,
        metersFromHotel: CLLocationDistance,
        usesMetric: Bool
    ) -> String {
        "Fill up: \(stationName), \(FuelStopRidingTime.formatDistance(metersFromHotel, usesMetric: usesMetric)) from hotel"
    }

    nonisolated static func samePlace(_ lhs: SuggestedStop, _ rhs: SuggestedStop) -> Bool {
        lhs.name == rhs.name && sameCoordinate(lhs.coordinate, rhs.coordinate)
    }

    /// Same place for dedupe: latitude and longitude rounded to three
    /// decimals (~111 m). The name is ignored so a second search result
    /// for the pump already on the route does not insert a copy.
    nonisolated static func sameCoordinate(
        _ lhs: CLLocationCoordinate2D,
        _ rhs: CLLocationCoordinate2D
    ) -> Bool {
        coordinateKey(lhs) == coordinateKey(rhs)
    }

    nonisolated static func coordinateKey(_ coordinate: CLLocationCoordinate2D) -> String {
        "\(roundedThousandths(coordinate.latitude))|\(roundedThousandths(coordinate.longitude))"
    }

    private nonisolated static func roundedThousandths(_ value: Double) -> Int {
        Int((value * 1000).rounded())
    }

    func removeWaypoint(at offsets: IndexSet) {
        let removedIDs = Set(offsets.map { waypoints[$0].id })
        if let undo = foodStopUndo, removedIDs.contains(undo.waypointID) {
            clearFoodStopUndo()
        }
        waypoints.remove(atOffsets: offsets)
        scheduleRecalculation()
    }

    func moveWaypoint(from source: IndexSet, to destination: Int) {
        waypoints.move(fromOffsets: source, toOffset: destination)
        scheduleRecalculation()
    }

    // MARK: - Routing

    /// Routes each consecutive pair of waypoints. Fastest, Avoid Highways,
    /// and Scenic use one request per leg. Twisty may use alternates and an
    /// offset corridor, then keeps that geometry for fuel, food, and highlights.
    func recalculateRoute(
        refreshingSuggestions: Bool = true,
        calcGen: Int,
        gasGen: Int
    ) async {
        guard calcGen == calculatingGeneration else { return }
        // Dropping the old suggestion rows does not need a polyline walk.
        // The synchronous rebuild blocked the main thread for the whole tap.
        suppressDistanceRebuild = true
        suggestedStops = []
        suppressDistanceRebuild = false
        errorMessage = nil
        rainForecast = nil
        clearRainOverlay()

        guard waypoints.count >= 2 else {
            legs = []
            twistyLimitationNote = nil
            clearStopRecommendations()
            if calcGen == calculatingGeneration {
                isCalculating = false
                calculationStatus = nil
            }
            await weatherNotifier.updateRainWarning(nil)
            return
        }

        isCalculating = true
        calculationStatus = Self.routeReplanStatus(style: routeStyle)
        defer {
            if calcGen == calculatingGeneration {
                isCalculating = false
                calculationStatus = nil
                replanStepDetail = nil
                showsReplanProgress = false
                replanProgressTask?.cancel()
            }
        }

        var newLegs: [MKRoute] = []
        var missedTwistyLegs = 0
        let legCount = waypoints.count - 1
        let corridor = plannedCorridor
        // FUEL-10: road meters since the last fill on the line being built,
        // and whether that fill is a fuel stop on the route (not the start).
        let tank = fuelRangeMeters
        var ridden: CLLocationDistance = 0
        var hopStartedAtPlacedFill = false

        for i in 0..<legCount {
            let origin = waypoints[i]
            let destination = waypoints[i + 1]
            // An overnight starts a new day. Whether it has gas is measured
            // on the published legs, which still describe the old waypoint
            // list during this pass, so it neither caps nor anchors a hop.
            if i > 0, origin.isGasFill {
                ridden = 0
                hopStartedAtPlacedFill = true
            } else if i > 0, origin.isOvernight {
                ridden = 0
                hopStartedAtPlacedFill = false
            }
            // A fuel stop Select recommended placed at mile 85 of a 100 mi
            // tank must not become mile 102 because this leg picked a longer
            // curvy alternate (build 15, Asheville to Blowing Rock).
            let legCap = Self.fuelLegDistanceCap(
                ridden: ridden,
                endsAtFill: i + 1 < legCount && destination.isGasFill,
                endsDay: i + 1 < legCount && destination.isOvernight,
                startedAtPlacedFill: hopStartedAtPlacedFill,
                tank: tank
            )
            guard Self.shouldPublishRoute(
                generation: calcGen,
                latestGeneration: calculatingGeneration,
                cancelled: Task.isCancelled
            ) else { return }
            calculationStatus = Self.routeReplanStatus(style: routeStyle)
            replanStepDetail = routeProgress(index: i, count: legCount)
            let key = TwistyRouting.legCacheKey(
                from: origin.coordinate,
                to: destination.coordinate,
                style: routeStyle,
                departure: effectiveDeparture,
                pavedOnly: AppSettings.twistyPavedOnly
            )
            do {
                let outcome: (routes: [MKRoute], usedFastestFallback: Bool)
                if let cached = legCache[key],
                   Self.cachedLegFits(
                       distance: cached.routes.reduce(0) { $0 + $1.distance },
                       usedFastestFallback: cached.usedFastestFallback,
                       cachedCap: cached.cap,
                       cap: legCap
                   ) {
                    outcome = (cached.routes, cached.usedFastestFallback)
                } else if routeStyle == .twisty {
                    let fastestKey = TwistyRouting.legCacheKey(
                        from: origin.coordinate,
                        to: destination.coordinate,
                        style: .fastest,
                        departure: effectiveDeparture
                    )
                    let cachedFastest = legCache[fastestKey]?.routes
                    let straight = CLLocation(
                        latitude: origin.coordinate.latitude,
                        longitude: origin.coordinate.longitude
                    ).distance(from: CLLocation(
                        latitude: destination.coordinate.latitude,
                        longitude: destination.coordinate.longitude
                    ))
                    let onCorridor = TwistyRouting.liesOnPlannedCorridor(
                        from: origin.coordinate,
                        to: destination.coordinate,
                        polylines: corridor
                    )
                    let plan = TwistyRouting.fetchPlan(
                        straightMeters: straight,
                        liesOnPlannedCorridor: onCorridor
                    )
                    if plan.offsetVias {
                        calculationStatus = Self.routeReplanStatus(style: routeStyle)
                        replanStepDetail = "Looking for a curvier road… (\(i + 1) of \(legCount))"
                    }
                    outcome = try await twistyLeg(
                        from: origin,
                        to: destination,
                        avoidHighwayAlternates: plan.avoidHighwayAlternates,
                        probeOffsetVias: plan.offsetVias,
                        cachedFastest: cachedFastest,
                        maximumDistance: legCap
                    )
                } else {
                    let routes = try await calculateRoutes(
                        from: origin.coordinate,
                        to: destination.coordinate,
                        avoidsHighways: routeStyle.avoidsHighways,
                        avoidsTolls: routeStyle.avoidsTolls,
                        alternates: routeStyle.prefersAlternates
                    )
                    guard let route = Self.preferredRoute(
                        from: routes,
                        style: routeStyle,
                        maximumDistance: legCap
                    ) else {
                        guard calcGen == calculatingGeneration, !Task.isCancelled else { return }
                        failRoute(between: origin, and: destination)
                        return
                    }
                    outcome = ([route], false)
                }
                // MKDirections isn't cancellation-aware, so a superseded
                // recalculation still gets its response — drop it here rather
                // than let stale legs overwrite the newer plan's results.
                guard calcGen == calculatingGeneration, !Task.isCancelled else { return }
                guard !outcome.routes.isEmpty else {
                    guard calcGen == calculatingGeneration else { return }
                    failRoute(between: origin, and: destination)
                    return
                }
                legCache[key] = CachedLeg(
                    routes: outcome.routes,
                    usedFastestFallback: outcome.usedFastestFallback,
                    cap: legCap
                )
                if outcome.usedFastestFallback { missedTwistyLegs += 1 }
                newLegs.append(contentsOf: outcome.routes)
                ridden += outcome.routes.reduce(0) { $0 + $1.distance }
            } catch is CancellationError {
                return
            } catch {
                guard calcGen == calculatingGeneration, !Task.isCancelled else { return }
                if abortRoadPick() { return }
                errorMessage = "Routing failed: \(error.localizedDescription)"
                // Hotel Apply already inserted the overnight stop. Dropping
                // the pumps here is the false "Past your range" on that stop.
                if preservedFuelPool == nil {
                    legs = []
                    twistyLimitationNote = nil
                    clearStopRecommendations()
                }
                return
            }
        }

        guard Self.shouldPublishRoute(
            generation: calcGen,
            latestGeneration: calculatingGeneration,
            cancelled: Task.isCancelled
        ) else { return }
        if rejectCommittedRoadPick(newLegs: newLegs, calcGen: calcGen) { return }
        legs = newLegs
        noteCompletedReplan()
        noteRoadPickAccepted(calcGen: calcGen)
        plannedCorridor = newLegs.map { RouteGeometry.coordinates(of: $0.polyline) }
        if preservedFuelPool != nil {
            reprojectPreservedGasStations()
            replanFuelStops(pairingFood: false)
        }
        twistyLimitationNote = routeStyle == .twisty
            ? Self.twistyLimitationNote(missedLegs: missedTwistyLegs, totalLegs: legCount)
            : nil
        // Geometry is committed. Drop the calculating flag before gas so a
        // tank-range tweak restarts the search once instead of the whole line.
        // The banner is `isCalculating` and nothing else: it comes down as
        // soon as the line is ready. UI tests watch it while the stubbed
        // directions request is still in flight.
        if calcGen == calculatingGeneration {
            isCalculating = false
            calculationStatus = nil
        }
        // Remaining evenings are recomputed from the new line even when the
        // gas tail is superseded. Apply must not leave a later day with no
        // hotel row.
        if calcGen == calculatingGeneration, !Task.isCancelled {
            scheduleHotelSearch()
        }
        guard calcGen == calculatingGeneration, gasGen == gasGeneration, !Task.isCancelled else { return }
        // Chip suggestions often find pumps the tank-interval search misses
        // (long interstate). Search gas, then merge those suggestions into
        // the fuel pool so later tanks still get a recommendation.
        await refreshGasStations(generation: gasGen)
        guard gasGen == gasGeneration, !Task.isCancelled else { return }
        if refreshingSuggestions {
            await refreshSuggestions()
        }
        guard gasGen == gasGeneration, !Task.isCancelled else { return }
        applyFuelCandidatePool()
        await refreshHighlights()
        guard gasGen == gasGeneration, !Task.isCancelled else { return }
        let weatherGen = beginWeatherRefresh()
        await refreshWeather(generation: weatherGen)
    }

    private func routeProgress(index: Int, count: Int) -> String {
        let step = "(\(index + 1) of \(count))"
        if routeStyle == .twisty {
            return "Calculating Twisty route… \(step)"
        }
        return "Calculating route… \(step)"
    }

    /// Changes the route style, remembers it as the rider's new default, and
    /// re-plans the current ride once. A second change cancels that plan
    /// and starts another. The leg cache is keyed by style, so the new
    /// pass cannot reuse the previous style's geometry.
    func setRouteStyle(_ style: RouteStyle) {
        guard Self.allowedStyle(style, proUnlocked: proUnlocked) == style else { return }
        guard let restart = Self.styleChangeRestart(from: routeStyle, to: style) else { return }
        routeStyle = style
        UserDefaults.standard.set(style.rawValue, forKey: AppSettings.Keys.routeStyle)
        switch restart {
        case .route:
            scheduleRecalculation()
        case .gas:
            scheduleGasSearch()
        }
    }

    // MARK: - Pro

    /// Whether the plan runs Pro features: hotel search, the rain alert
    /// notification, and Twisty. The on-screen rain warning is free. `ContentView` keeps it in step with `ProStore`.
    /// Unit tests leave it on.
    var proUnlocked = true {
        didSet {
            guard oldValue != proUnlocked else { return }
            proAccessChanged()
        }
    }

    /// Twisty is Pro. Free plans the same ride Fastest; the rider's saved
    /// preference is kept for when Pro is on again.
    nonisolated static func allowedStyle(_ style: RouteStyle, proUnlocked: Bool) -> RouteStyle {
        style == .twisty && !proUnlocked ? .fastest : style
    }

    /// Pro turned on (purchase, trial, restore) or off (expired, refunded):
    /// drop or start the Pro work for the current ride.
    private func proAccessChanged() {
        if !proUnlocked {
            hotelTask?.cancel()
            hotelEvenings = []
            isSearchingHotels = false
            hotelLoadFailed = false
            // Keep the on-screen rain warning and map colours; only the
            // alerts are Pro.
            let notifier = weatherNotifier
            Task {
                await notifier.updateRainWarning(nil)
                await notifier.scheduleRainAhead(nil)
            }
        }
        let style = Self.allowedStyle(AppSettings.defaultRouteStyle, proUnlocked: proUnlocked)
        if style != routeStyle {
            routeStyle = style
            if !waypoints.isEmpty { scheduleRecalculation() }
        } else if proUnlocked, !legs.isEmpty {
            scheduleHotelSearch()
            scheduleWeatherRefresh()
        }
    }

    /// A real style change redraws the line (and the gas search that follows
    /// it). The same style is not a restart.
    nonisolated static func styleChangeRestart(from current: RouteStyle, to next: RouteStyle) -> PlanRestart? {
        current == next ? nil : .route
    }

    /// Only the latest style change may publish. An earlier run was cancelled
    /// when the next one was armed.
    nonisolated static func shouldPublishRoute(
        generation: Int,
        latestGeneration: Int,
        cancelled: Bool
    ) -> Bool {
        generation == latestGeneration && !cancelled
    }

    /// "Replanning for Twisty…" is set synchronously, before any routing
    /// request. The first plan uses the same sentence as a style switch.
    nonisolated static func routeReplanStatus(style: RouteStyle) -> String {
        "Replanning for \(style.rawValue)…"
    }

    /// Records a line that just published. A cancelled or superseded pass
    /// returns before `legs` is replaced, so it does not advance this.
    private func noteCompletedReplan() {
        lastCompletedReplanStyle = routeStyle.rawValue
        lastCompletedReplanGeneration += 1
    }

    /// Map banner: a line is already drawn and a replacement is in flight.
    /// The first plan has no line yet, so the sheet carries the same copy.
    nonisolated static func showsMapReplanBanner(isCalculating: Bool, hasLegs: Bool) -> Bool {
        isCalculating && hasLegs
    }

    /// The previous line stays on the map, dimmed, until the new one lands.
    nonisolated static func shouldDimExistingLine(isCalculating: Bool, hasLegs: Bool) -> Bool {
        isCalculating && hasLegs
    }

    /// Spinner for a replan that is still running after about 10 seconds.
    /// The "Replanning for …" label is already up; this is the extra progress.
    nonisolated static let replanProgressDelay: Duration = .seconds(10)

    nonisolated static func shouldShowReplanProgress(
        elapsed: Duration,
        threshold: Duration = replanProgressDelay
    ) -> Bool {
        elapsed >= threshold
    }

    /// True while a replacement line is in flight and a line is already drawn.
    var dimsRouteLine: Bool {
        Self.shouldDimExistingLine(isCalculating: isCalculating, hasLegs: !legs.isEmpty)
    }

    /// Set after `replanProgressDelay` if that same replan is still running.
    private(set) var showsReplanProgress = false

    /// Step text under the spinner once a replan has run long enough.
    private(set) var replanStepDetail: String?

    private var replanProgressTask: Task<Void, Never>?

    private func noteReplanIfStillRunning(generation: Int) async {
        let waited = await Self.pauseForReplanProgress()
        guard waited,
              Self.shouldShowReplanProgress(elapsed: Self.replanProgressDelay),
              generation == calculatingGeneration,
              isCalculating
        else { return }
        showsReplanProgress = true
    }

    private static func pauseForReplanProgress() async -> Bool {
        do {
            try await Task.sleep(for: replanProgressDelay)
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    /// Picks which of MapKit's returned routes to use for a leg. For scenic
    /// rides we prefer a route that avoids highways, and among those the longest
    /// — back-roads detours tend to be the more scenic option. Otherwise we take
    /// MapKit's top recommendation. Twisty does not use this; it scores
    /// curvature in `twistyLeg`.
    /// `maximumDistance` (FUEL-10) keeps Scenic's longest-alternate pick
    /// inside the reserve on a leg to a fuel stop. When no alternate fits,
    /// MapKit's top route is used.
    nonisolated static func preferredRoute(
        from routes: [MKRoute],
        style: RouteStyle,
        maximumDistance: CLLocationDistance? = nil
    ) -> MKRoute? {
        guard style.prefersAlternates else { return routes.first }
        let fitting = maximumDistance.map { cap in routes.filter { $0.distance <= cap } } ?? routes
        guard !fitting.isEmpty else { return routes.first }
        let withoutHighways = fitting.filter { !$0.hasHighways }
        let candidates = withoutHighways.isEmpty ? fitting : withoutHighways
        return candidates.max(by: { $0.distance < $1.distance }) ?? routes.first
    }

    /// FUEL-10: the longest road distance a leg may take so the fuel plan
    /// still holds on the new line. A leg that ends at a fuel stop keeps the
    /// hop from the previous fill inside the reserve (tank × 0.85), the same
    /// window the planner chose that stop in; when even that is used up the
    /// cap is 0 and the leg rides MapKit's top route. A leg later in a hop
    /// that began at a fuel stop on the route is held to what the reserve
    /// has left, or not capped once the reserve is spent (the fuel list then
    /// plans the next stop on the new line). A leg into an overnight is not
    /// capped: the day ends there. Legs from the ride start that reach no
    /// fuel stop are not capped: no stop on them can move.
    /// `ridden` is road meters since the last fill or overnight.
    nonisolated static func fuelLegDistanceCap(
        ridden: CLLocationDistance,
        endsAtFill: Bool,
        endsDay: Bool = false,
        startedAtPlacedFill: Bool,
        tank: CLLocationDistance,
        safetyFactor: Double = fuelSafetyFactor
    ) -> CLLocationDistance? {
        guard tank > 0, tank.isFinite, ridden.isFinite else { return nil }
        let left = tank * safetyFactor - max(0, ridden)
        if endsAtFill { return max(0, left) }
        if endsDay { return nil }
        if startedAtPlacedFill, left > 0 { return left }
        return nil
    }

    /// A cached leg is reused only when this pass would make the same pick.
    /// It must fit this pass's cap (a Fastest fallback always fits: it is
    /// what an over-cap leg rides anyway). A leg chosen under a cap is
    /// routed again once the cap grows or goes away, so removing a fuel stop
    /// lets the next leg take the curvier line it lost to that cap.
    nonisolated static func cachedLegFits(
        distance: CLLocationDistance,
        usedFastestFallback: Bool,
        cachedCap: CLLocationDistance? = nil,
        cap: CLLocationDistance?
    ) -> Bool {
        if let cachedCap {
            guard let cap, cap <= cachedCap else { return false }
        }
        guard let cap else { return true }
        return usedFastestFallback || distance <= cap
    }

    /// Honest copy when Twisty had to keep Fastest's geometry. `nil` when
    /// every leg found a curvier corridor, or when no leg was missed.
    nonisolated static func twistyLimitationNote(missedLegs: Int, totalLegs: Int) -> String? {
        guard missedLegs > 0, totalLegs > 0 else { return nil }
        if missedLegs >= totalLegs {
            return "No twistier roads found on this route"
        }
        return "Part of this ride stayed on the fastest roads — MapKit didn't offer a curvier corridor there."
    }

    private func failRoute(between origin: Waypoint, and destination: Waypoint) {
        if abortRoadPick() { return }
        errorMessage = "No route found between \(origin.name) and \(destination.name)."
        if preservedFuelPool != nil {
            return
        }
        legs = []
        twistyLimitationNote = nil
        clearStopRecommendations()
    }

    /// One or more `MKRoute`s for a Twisty leg. May be a single MapKit
    /// alternate or a stitch through an offset corridor. Downstream fuel,
    /// food, highlights, and the map all read `legs`, so the chosen geometry
    /// is the plan — the style is not swapped back to Fastest.
    ///
    /// Fastest alternates, avoid-highway alternates, and both offset-via
    /// sides start together. Each via side's segments run together too.
    /// A cached Fastest leg is the baseline so that request is not repeated.
    private func twistyLeg(
        from origin: Waypoint,
        to destination: Waypoint,
        avoidHighwayAlternates: Bool,
        probeOffsetVias: Bool,
        cachedFastest: [MKRoute]?,
        maximumDistance: CLLocationDistance? = nil
    ) async throws -> (routes: [MKRoute], usedFastestFallback: Bool) {
        // Alternates and offset-via probes start together. A cached Fastest
        // leg is the baseline, so the probes do not wait for that request
        // to be made again. A style change cancels this task; the probe
        // task is cancelled with it and its result is not published.
        let viaTask: Task<[[MKRoute]], Never>? = probeOffsetVias
            ? Task { @MainActor in
                await self.viaCorridors(
                    from: origin.coordinate,
                    to: destination.coordinate
                )
            }
            : nil
        defer { viaTask?.cancel() }

        let direct: [MKRoute]
        let avoided: [MKRoute]
        if avoidHighwayAlternates {
            async let directTask = calculateRoutes(
                from: origin.coordinate,
                to: destination.coordinate,
                avoidsHighways: false,
                avoidsTolls: false,
                alternates: true
            )
            async let avoidedTask = calculateRoutes(
                from: origin.coordinate,
                to: destination.coordinate,
                avoidsHighways: true,
                avoidsTolls: false,
                alternates: true
            )
            do {
                direct = try await directTask
            } catch {
                _ = try? await avoidedTask
                throw error
            }
            avoided = (try? await avoidedTask) ?? []
        } else {
            direct = try await calculateRoutes(
                from: origin.coordinate,
                to: destination.coordinate,
                avoidsHighways: false,
                avoidsTolls: false,
                alternates: true
            )
            avoided = []
        }
        guard !Task.isCancelled else { throw CancellationError() }
        let baseline = direct.first ?? cachedFastest?.first
        guard let baseline else { return ([], false) }

        var pool: [TwistyPoolEntry] = []
        func append(_ routes: [MKRoute]) {
            pool.append(TwistyPoolEntry(
                id: pool.count,
                routes: routes,
                coordinates: Self.joinedCoordinates(routes),
                distance: routes.reduce(0) { $0 + $1.distance }
            ))
        }
        if direct.isEmpty, let cachedFastest, !cachedFastest.isEmpty {
            append(cachedFastest)
        }
        for route in direct {
            append([route])
        }
        let fastestID = 0

        // Non-highway alternates are candidates, not the decision. Scenic
        // would keep the longest of these; Twisty only keeps one if it is
        // actually curvier than Fastest.
        for route in avoided {
            append([route])
        }

        if let chosen = Self.chosenTwisty(in: pool, fastestID: fastestID, maximumDistance: maximumDistance) {
            return (chosen, false)
        }
        guard probeOffsetVias, let viaTask else { return ([baseline], true) }
        guard !Task.isCancelled else { throw CancellationError() }

        for stitched in await viaTask.value {
            guard !Task.isCancelled else { throw CancellationError() }
            append(stitched)
            if let chosen = Self.chosenTwisty(in: pool, fastestID: fastestID, maximumDistance: maximumDistance) {
                return (chosen, false)
            }
        }

        return ([baseline], true)
    }

    /// Both offset sides at once. Each side's segments also run together.
    /// Empty when the task was cancelled or MapKit returned nothing.
    private func viaCorridors(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D
    ) async -> [[MKRoute]] {
        let corridors = TwistyRouting.biasCorridors(from: origin, to: destination)
        guard !corridors.isEmpty, !Task.isCancelled else { return [] }
        if corridors.count == 1 {
            guard let stitched = try? await routeThrough(
                vias: corridors[0].vias,
                from: origin,
                to: destination
            ) else { return [] }
            return [stitched]
        }
        async let left = routeThrough(
            vias: corridors[0].vias,
            from: origin,
            to: destination
        )
        async let right = routeThrough(
            vias: corridors[1].vias,
            from: origin,
            to: destination
        )
        let first = try? await left
        let second = try? await right
        return [first, second].compactMap { $0 }
    }

    /// Routes A → vias → B with ordinary driving preference (highways allowed).
    /// The segments are independent requests, so they run together. The vias
    /// are what leave the fast corridor; curvature scoring decides whether
    /// the resulting roads are actually twistier.
    private func routeThrough(
        vias: [CLLocationCoordinate2D],
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D
    ) async throws -> [MKRoute]? {
        let targets = vias + [destination]
        guard !targets.isEmpty else { return nil }
        let anchors = [origin] + targets

        // Runs concurrently under `async let`, so it must be @Sendable.
        @Sendable func piece(_ index: Int) async throws -> MKRoute? {
            guard !Task.isCancelled else { throw CancellationError() }
            let routes = try await calculateRoutes(
                from: anchors[index],
                to: anchors[index + 1],
                avoidsHighways: false,
                avoidsTolls: false,
                alternates: false
            )
            guard !Task.isCancelled else { throw CancellationError() }
            return routes.first
        }

        let segmentCount = anchors.count - 1
        let segments: [MKRoute?]
        switch segmentCount {
        case 1:
            segments = [try await piece(0)]
        case 2:
            async let first = piece(0)
            async let second = piece(1)
            segments = [try await first, try await second]
        case 3:
            async let first = piece(0)
            async let second = piece(1)
            async let third = piece(2)
            segments = [try await first, try await second, try await third]
        default:
            var sequential: [MKRoute?] = []
            for index in 0..<segmentCount {
                sequential.append(try await piece(index))
            }
            segments = sequential
        }
        guard segments.allSatisfy({ $0 != nil }) else { return nil }
        return segments.compactMap { $0 }
    }

    private func calculateRoutes(
        from origin: CLLocationCoordinate2D,
        to destination: CLLocationCoordinate2D,
        avoidsHighways: Bool,
        avoidsTolls: Bool,
        alternates: Bool
    ) async throws -> [MKRoute] {
        guard origin.isValidLocation, destination.isValidLocation else { return [] }
        return try await directionsProvider.calculateRoutes(
            from: origin,
            to: destination,
            avoidsHighways: avoidsHighways,
            avoidsTolls: avoidsTolls,
            alternates: alternates,
            departure: effectiveDeparture
        )
    }

    /// Corridor search. UI tests skip `MKLocalSearch` and project canned
    /// pumps onto the stub polyline. Live planning keeps `StopSuggestionService`.
    private func searchStops(
        category: StopCategory,
        alongLegs legs: [MKRoute],
        sampleDistances: [CLLocationDistance]? = nil,
        corridorRadiusMeters: CLLocationDistance? = nil,
        generation: Int = 0,
        maxSearches: Int? = nil
    ) async -> CorridorSearchResult {
        // Copy the polyline before the search hops off the main actor.
        // `MKPolyline` reads from that hop can be empty, and every stop
        // then stores 0 m ("~0 ft from start").
        let routePolylines = suggestionRoutePolylines
        if let stopSearchOverride {
            return await stopSearchOverride.findStops(
                category: category,
                alongLegs: legs,
                sampleDistances: sampleDistances,
                corridorRadiusMeters: corridorRadiusMeters,
                generation: generation
            )
        }
        var service = suggestionService
        if let maxSearches {
            service.maxSearches = maxSearches
        }
        return await service.findStops(
            category: category,
            alongLegs: legs,
            sampleDistances: sampleDistances,
            corridorRadiusMeters: corridorRadiusMeters,
            generation: generation,
            routePolylines: routePolylines
        )
    }

    private func searchFood(
        near coordinate: CLLocationCoordinate2D,
        alongPolylines legPolylines: [[CLLocationCoordinate2D]]
    ) async -> [SuggestedStop] {
        if let stopSearchOverride {
            return await stopSearchOverride.findFood(
                near: coordinate,
                alongPolylines: legPolylines
            )
        }
        return await suggestionService.findFood(
            near: coordinate,
            alongPolylines: legPolylines
        )
    }

    private static func chosenTwisty(
        in pool: [TwistyPoolEntry],
        fastestID: Int,
        maximumDistance: CLLocationDistance? = nil
    ) -> [MKRoute]? {
        let selection = TwistyRouting.select(
            candidates: pool.map {
                TwistyRouteCandidate(
                    id: $0.id,
                    coordinates: $0.coordinates,
                    distance: $0.distance,
                    mentionsUnpavedRoad: TwistyRouting.mentionsUnpavedRoad(routeNotices($0.routes))
                )
            },
            fastestID: fastestID,
            pavedOnly: AppSettings.twistyPavedOnly,
            maximumDistance: maximumDistance
        )
        guard let selection else { return nil }
        return pool.first { $0.id == selection.candidateID }?.routes
    }

    /// Every advisory and step notice Apple attached to these routes.
    private static func routeNotices(_ routes: [MKRoute]) -> [String] {
        routes.flatMap { route in
            route.advisoryNotices + route.steps.compactMap(\.notice)
        }
    }

    private static func joinedCoordinates(_ routes: [MKRoute]) -> [CLLocationCoordinate2D] {
        var coordinates: [CLLocationCoordinate2D] = []
        for route in routes {
            var leg = RouteGeometry.coordinates(of: route.polyline)
            if let last = coordinates.last, let first = leg.first {
                let gap = CLLocation(latitude: last.latitude, longitude: last.longitude)
                    .distance(from: CLLocation(latitude: first.latitude, longitude: first.longitude))
                if gap < 40 {
                    leg.removeFirst()
                }
            }
            coordinates.append(contentsOf: leg)
        }
        return coordinates
    }

    // MARK: - Weather

    /// Checks the route for rain at the rider's expected time of passing.
    /// Degrades silently (no warning, no spinner) if WeatherKit is unavailable.
    func refreshWeather(generation: Int) async {
        guard !legs.isEmpty else {
            guard generation == weatherGeneration else { return }
            rainForecast = nil
            clearRainOverlay()
            await weatherNotifier.updateRainWarning(nil)
            await weatherNotifier.scheduleRainAhead(nil)
            return
        }
        // The on-screen warning is free. The notification is Pro.
        guard RouteWeatherService.isEnabled else {
            guard generation == weatherGeneration else { return }
            rainForecast = nil
            clearRainOverlay()
            await weatherNotifier.updateRainWarning(nil)
            await weatherNotifier.scheduleRainAhead(nil)
            return
        }
        isCheckingWeather = true
        defer {
            if generation == weatherGeneration {
                isCheckingWeather = false
            }
        }
        let departure = effectiveDeparture
        let profile = await weatherService.rainProfile(alongLegs: legs, departure: departure)
        guard !Task.isCancelled, generation == weatherGeneration else { return }
        await applyRainProfile(profile, departure: departure)
    }

    // MARK: - Gas stations & automatic fuel planning

    /// Clears every route-derived stop recommendation, so a cleared or failed
    /// route doesn't leave stale pins and rows behind.
    private func clearStopRecommendations() {
        gasStations = []
        travelSideGasStations = []
        gasStopsWithFood = []
        resetMealFoodChecks()
        fuelFoodStops = []
        mutateFuelList {
            fuelStops = []
            fuelPlanEntries = []
            hasFuelGap = false
        }
        pairedFuelStopIDs = []
        highlightGeneration += 1
        rideHighlights = []
        hotelEvenings = []
        plannedLodgingEvenings = []
        refreshPublishedRideDays()
        hotelLoadFailed = false
        isSearchingHotels = false
        isShowingAllGasOnRoute = false
        // A cleared route did not finish a gas search. Leaving `.empty` would
        // say "no gas stations" for a route that never got one, and a leftover
        // gap flag would warn about a route that no longer exists.
        gasLoadState = .pending
        invalidateFuelCoverage()
    }

    /// Finds every gas station along the route (independent of the selected
    /// category) so the rider can pick any of them, then plans which ones to
    /// recommend as fuel stops.
    ///
    /// `generation` is captured by the caller before this function's first
    /// await and checked again immediately before any write.
    ///
    /// On 628dbf0 the replacement search (fuel slider released after geometry
    /// had already cleared `isCalculating`) was the current owner and was not
    /// cancelled, so it was allowed to publish. Its `[]` was every corridor
    /// sample failing — MapKit still finishing the cancelled task's queries and
    /// answering the new ones with `loadingThrottled` — and `findStops` used
    /// that same `[]` for a finished search that found nothing. Only a
    /// `.completed` result with zero stops may become `.empty`. A throttled or
    /// otherwise failed run is `.failed` ("Couldn't load gas — tap to retry").
    /// A superseded run writes nothing.
    func refreshGasStations(generation: Int) async {
        guard gasSearchStillOwns(generation) else {
            gasLog.info("drop gen=\(generation, privacy: .public) current=\(self.gasGeneration, privacy: .public) reason=not-owner-before-start")
            return
        }
        guard !legs.isEmpty else {
            gasLog.info("drop gen=\(generation, privacy: .public) reason=no-legs")
            if gasSearchStillOwns(generation) {
                isSearchingGas = false
            }
            return
        }

        // Tank-interval gas search. Do not also sweep food here — that burned
        // the MKLocalSearch budget on a long interstate before later samples
        // ran, leaving fuel stops empty even when pumps exist. Food is paired
        // after a recommendation exists.
        isSearchingGas = true
        gasLoadState = .pending
        defer {
            if generation == gasGeneration {
                isSearchingGas = false
            }
        }

        let legsAtSearch = legs
        // Coarse comfort edges first, then densify only a gap still wider
        // than the reserve. A full 25-mile grid is ~110 lookups and MapKit
        // throttles the middle of the ride.
        let result = await searchFuelAdaptively(generation: generation, legs: legsAtSearch)
        guard let result else {
            // A superseded run already lost ownership inside the search and
            // must not write. Still owning with no result means the retry
            // wait ended the run — retry, not a spinner stuck on `.pending`.
            guard gasSearchStillOwns(generation) else { return }
            gasLoadState = .failed
            invalidateFuelCoverage()
            gasLog.info("publish gen=\(generation, privacy: .public) decision=failed reason=no-result stops=0")
            gasLog.info("fuel gap gen=\(generation, privacy: .public) planGap=false trusted=false show=false reason=search-failed")
            return
        }
        // Re-read the owner immediately before writing. No await between
        // this check and the publishes below.
        let decision = GasPublish.decide(
            generation: generation,
            currentGeneration: gasGeneration,
            taskCancelled: Task.isCancelled,
            status: result.status,
            stopCount: result.stops.count
        )
        gasLog.info("publish gen=\(generation, privacy: .public) decision=\(decision.logName, privacy: .public) stops=\(result.stops.count, privacy: .public) ok=\(result.succeeded, privacy: .public) failed=\(result.failed, privacy: .public) throttled=\(result.throttled, privacy: .public)")
        guard gasSearchStillOwns(generation) else { return }
        switch decision {
        case .drop:
            return
        case .failed:
            if restorePreservedFuelPool() {
                gasLog.info("fuel gap gen=\(generation, privacy: .public) planGap=false trusted=true show=false reason=kept-preserved-pool")
            } else {
                gasLoadState = .failed
                invalidateFuelCoverage()
                gasLog.info("fuel gap gen=\(generation, privacy: .public) planGap=false trusted=false show=false reason=search-failed")
            }
        case .empty:
            if restorePreservedFuelPool() {
                gasLog.info("fuel gap gen=\(generation, privacy: .public) planGap=false trusted=true show=false reason=kept-preserved-pool")
            } else {
                gasCoverageTrusted = Self.gasCoverageIsTrusted(
                    status: result.status,
                    failed: result.failed,
                    throttled: result.throttled
                )
                unsearchedFuelDistances = result.failedSampleDistances
                gasStations = []
                gasStopsWithFood = []
                resetMealFoodChecks()
                applyFuelCandidatePool()
                gasLoadState = gasStations.isEmpty ? .empty : .loaded
                await refreshFoodNearFuelStops()
            }
        case .loaded:
            preservedFuelPool = nil
            gasCoverageTrusted = Self.gasCoverageIsTrusted(
                status: result.status,
                failed: result.failed,
                throttled: result.throttled
            )
            unsearchedFuelDistances = result.failedSampleDistances
            gasStations = result.stops
            gasStopsWithFood = []
            resetMealFoodChecks()
            applyFuelCandidatePool()
            gasLoadState = gasStations.isEmpty ? .empty : .loaded
            await refreshFoodNearFuelStops()
        }
    }

    /// Comfort-edge search, a retry of any sample that never returned, then
    /// at most two densify passes where known stations are still farther
    /// apart than the reserve. A failed sample is left unsearched so the
    /// planner does not hop across it.
    private func searchFuelAdaptively(
        generation: Int,
        legs: [MKRoute]
    ) async -> CorridorSearchResult? {
        let coarse = Self.fuelSearchDistances(
            totalDistance: totalDistanceMeters,
            range: fuelRangeMeters
        )
        guard var result = await runGasCorridorSearch(
            generation: generation,
            sampleDistances: coarse,
            legs: legs
        ) else { return nil }

        if !result.failedSampleDistances.isEmpty {
            let missed = result.failedSampleDistances
            guard let retry = await runGasCorridorSearch(
                generation: generation,
                sampleDistances: missed,
                legs: legs
            ) else { return nil }
            result = Self.mergedCorridorSearch(result, with: retry, retried: missed)
        }

        let limit = fuelRangeMeters * Self.fuelSafetyFactor
        var searched = coarse
        for _ in 0..<2 {
            let dense = Self.fuelDensifySearchDistances(
                totalDistance: totalDistanceMeters,
                limit: limit,
                stationDistances: result.stops.map(\.distanceAlongRoute),
                alreadySearched: searched,
                unsearched: result.failedSampleDistances
            )
            if dense.isEmpty { break }
            guard let more = await runGasCorridorSearch(
                generation: generation,
                sampleDistances: dense,
                legs: legs
            ) else { return nil }
            result = Self.mergedCorridorSearch(result, with: more, retried: [])
            searched.append(contentsOf: dense)
            if !more.failedSampleDistances.isEmpty { break }
        }
        return result
    }

    /// Unions two corridor passes. A retried sample that comes back is no
    /// longer an unsearched mile. Stations from either pass stay.
    nonisolated static func mergedCorridorSearch(
        _ base: CorridorSearchResult,
        with next: CorridorSearchResult,
        retried: [CLLocationDistance]
    ) -> CorridorSearchResult {
        if base.status == .cancelled || next.status == .cancelled {
            return CorridorSearchResult(
                stops: [],
                status: .cancelled,
                succeeded: base.succeeded + next.succeeded,
                failed: base.failed + next.failed,
                throttled: base.throttled + next.throttled,
                failedSampleDistances: []
            )
        }
        let stops = mergedGasCandidates([base.stops, next.stops])
        var unresolved = base.failedSampleDistances.filter { sample in
            let wasRetried = retried.contains { abs($0 - sample) < 1 }
            if !wasRetried { return true }
            return next.failedSampleDistances.contains { abs($0 - sample) < 1 }
        }
        for sample in next.failedSampleDistances where !unresolved.contains(where: { abs($0 - sample) < 1 }) {
            unresolved.append(sample)
        }
        let succeeded = base.succeeded + next.succeeded
        var tally = GasSampleTally(succeeded: succeeded, throttled: unresolved.count)
        // A pass that returned stations is a result even if the counter was
        // zero. A fully searched corridor with no stations is empty, not failed.
        if tally.succeeded == 0, !stops.isEmpty || unresolved.isEmpty {
            tally.succeeded = 1
        }
        let status = GasSearchStatus.resolve(tally, stopCount: stops.count)
        return CorridorSearchResult(
            stops: status == .completed ? stops : [],
            status: status,
            succeeded: succeeded,
            failed: 0,
            throttled: unresolved.count,
            failedSampleDistances: unresolved
        )
    }

    /// Runs the corridor search, and if every sample failed, waits and tries
    /// once more — unless this generation was cancelled in the meantime.
    /// Returns nil when this run must not publish (superseded or cancelled).
    private func runGasCorridorSearch(
        generation: Int,
        sampleDistances: [CLLocationDistance],
        legs: [MKRoute]
    ) async -> CorridorSearchResult? {
        let attempts = 2
        var latest: CorridorSearchResult?
        for attempt in 0..<attempts {
            if attempt > 0 {
                gasLog.info("backoff gen=\(generation, privacy: .public) attempt=\(attempt, privacy: .public)")
                let waited = await Self.pauseForGasRetry()
                if !waited || !gasSearchStillOwns(generation) {
                    gasLog.info("drop gen=\(generation, privacy: .public) reason=backoff-cancelled")
                    return nil
                }
            }
            guard gasSearchStillOwns(generation) else {
                gasLog.info("drop gen=\(generation, privacy: .public) current=\(self.gasGeneration, privacy: .public) reason=not-owner")
                return nil
            }
            gasLog.info("search start gen=\(generation, privacy: .public) attempt=\(attempt, privacy: .public) samples=\(sampleDistances.count, privacy: .public)")
            let result = await searchStops(
                category: .gas,
                alongLegs: legs,
                sampleDistances: sampleDistances,
                corridorRadiusMeters: Self.fuelSearchCorridorMeters,
                generation: generation
            )
            latest = result
            gasLog.info("search end gen=\(generation, privacy: .public) status=\(String(describing: result.status), privacy: .public) stops=\(result.stops.count, privacy: .public) ok=\(result.succeeded, privacy: .public) failed=\(result.failed, privacy: .public) throttled=\(result.throttled, privacy: .public)")
            if result.status != .failed { break }
        }
        guard gasSearchStillOwns(generation) else {
            gasLog.info("drop gen=\(generation, privacy: .public) current=\(self.gasGeneration, privacy: .public) reason=not-owner-after-search")
            return nil
        }
        return latest
    }

    /// Exhaustive catch: `Task.sleep` can throw, and this function does not.
    /// `false` means the retry was cancelled and the caller must publish nothing.
    private static func pauseForGasRetry() async -> Bool {
        do {
            try await Task.sleep(for: .milliseconds(1200))
            return !Task.isCancelled
        } catch {
            return false
        }
    }

    /// Merges every gas list we already have, prefers travel-side pumps, and
    /// falls back to the full list so an interstate filter cannot zero out recs.
    func applyFuelCandidatePool() {
        let extraGas = suggestedStops.filter { $0.category == .gas }
        // FUEL-7: landmarks and sights never enter the fuel pool.
        let highlights = rideHighlights
        gasStations = Self.mergedGasCandidates([gasStations, extraGas])
            .filter { FuelPumpCheck.isFuelPump($0, highlights: highlights) }
        let travelSide = travelSideStations(from: gasStations)
        travelSideGasStations = Self.preferredFuelPool(
            from: gasStations,
            travelSide: travelSide,
            totalDistance: totalDistanceMeters,
            limit: fuelRangeMeters * Self.fuelSafetyFactor
        )
        Self.logFuelPoolHead(all: gasStations, travelSide: travelSide, pool: travelSideGasStations)
        acrossDividedHighwayGasIDs = Self.acrossDividedHighwayIDs(
            pool: travelSideGasStations, travelSide: travelSide
        )
        // A finished empty corridor can gain chip hits afterwards. Those
        // stations are a real list, so the sheet must not keep saying none.
        if gasLoadState == .empty, !gasStations.isEmpty {
            gasLoadState = .loaded
        }
        replanFuelStops()
    }

    /// Station miles in the first 185 mi before and after the travel-side
    /// filter. Evidence for "planner gap while stations exist" reports.
    nonisolated static func logFuelPoolHead(
        all: [SuggestedStop], travelSide: [SuggestedStop], pool: [SuggestedStop]
    ) {
        func head(_ list: [SuggestedStop]) -> String {
            list.map { $0.distanceAlongRoute / 1609.344 }.filter { $0 <= 185 }.sorted()
                .map { String(format: "%.0f", $0) }.joined(separator: ",")
        }
        gasLog.info("pool head all=\(all.count, privacy: .public) travelSide=\(travelSide.count, privacy: .public) pool=\(pool.count, privacy: .public) allMi=[\(head(all), privacy: .public)] travelSideMi=[\(head(travelSide), privacy: .public)] poolMi=[\(head(pool), privacy: .public)]")
    }

    /// De-duplicates gas stops by name + rounded coordinate.
    nonisolated static func mergedGasCandidates(_ lists: [[SuggestedStop]]) -> [SuggestedStop] {
        var seen = Set<String>()
        var merged: [SuggestedStop] = []
        for stop in lists.flatMap({ $0 }) {
            let coord = stop.coordinate
            let key = "\(stop.name)|\(round(coord.latitude * 1000))|\(round(coord.longitude * 1000))"
            guard seen.insert(key).inserted else { continue }
            merged.append(stop)
        }
        // FUEL-8: total order, so search arrival order never changes the plan.
        return merged.sorted(by: Self.fuelOrder)
    }

    /// Ride order with tie-breaks: mile, detour, name, then coordinate.
    nonisolated static func fuelOrder(_ a: SuggestedStop, _ b: SuggestedStop) -> Bool {
        if a.distanceAlongRoute != b.distanceAlongRoute { return a.distanceAlongRoute < b.distanceAlongRoute }
        if a.detourMeters != b.detourMeters { return a.detourMeters < b.detourMeters }
        if a.name != b.name { return a.name < b.name }
        if a.latitude != b.latitude { return a.latitude < b.latitude }
        return a.longitude < b.longitude
    }

    /// Travel-side pumps when any exist; otherwise the unfiltered list so a
    /// long divided-highway ride still gets tank-interval recommendations.
    nonisolated static func preferredFuelPool(
        from stations: [SuggestedStop],
        travelSide: [SuggestedStop]
    ) -> [SuggestedStop] {
        travelSide.isEmpty ? stations : travelSide
    }

    /// Pool pumps that are not on the travel side. Empty when the pool fell
    /// back to every station because the travel side had none.
    nonisolated static func acrossDividedHighwayIDs(
        pool: [SuggestedStop], travelSide: [SuggestedStop]
    ) -> Set<UUID> {
        guard !travelSide.isEmpty else { return [] }
        return Set(pool.map(\.id)).subtracting(travelSide.map(\.id))
    }

    /// Travel-side pumps, plus opposite-side pumps wherever the travel side
    /// alone leaves a hop (start, pump, …, destination) longer than `limit`.
    /// The planner and the gap check both read this pool, so a gap the
    /// planner sees is a gap with no pump on either side.
    nonisolated static func preferredFuelPool(
        from stations: [SuggestedStop],
        travelSide: [SuggestedStop],
        totalDistance: CLLocationDistance,
        limit: CLLocationDistance
    ) -> [SuggestedStop] {
        let ids = preferredFuelPoolIDs(
            marks: stations.map { ($0.id, $0.distanceAlongRoute) },
            travelSide: Set(travelSide.map(\.id)),
            totalDistance: totalDistance,
            limit: limit
        )
        let byID = Dictionary(stations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    /// Ids of `preferredFuelPool(from:travelSide:totalDistance:limit:)` on
    /// plain (id, mile) pairs, so the off-main Select recommended scan plans
    /// from exactly the pool the fuel list shows.
    nonisolated static func preferredFuelPoolIDs(
        marks stations: [(id: UUID, distance: CLLocationDistance)],
        travelSide: Set<UUID>,
        totalDistance: CLLocationDistance,
        limit: CLLocationDistance
    ) -> [UUID] {
        let travel = stations.filter { travelSide.contains($0.id) }
        let base = travel.isEmpty ? stations : travel
        guard base.count < stations.count, limit > 0, totalDistance > 0 else { return base.map(\.id) }
        let ids = Set(base.map(\.id))
        let marks = [0] + base.map(\.distance).sorted() + [totalDistance]
        var gaps: [(CLLocationDistance, CLLocationDistance)] = []
        for i in 1..<marks.count where marks[i] - marks[i - 1] > limit {
            gaps.append((marks[i - 1], marks[i]))
        }
        guard !gaps.isEmpty else { return base.map(\.id) }
        let fill = stations.filter { stop in
            !ids.contains(stop.id) && gaps.contains { stop.distance > $0.0 && stop.distance < $0.1 }
        }
        // Stable: equal miles keep the input order, which is totally ordered.
        return (base + fill).enumerated().sorted { lhs, rhs in
            lhs.element.distance != rhs.element.distance
                ? lhs.element.distance < rhs.element.distance
                : lhs.offset < rhs.offset
        }.map(\.element.id)
    }

    /// True when the published fuel list still has a pump to add and this
    /// tap is not replanning from the station pool.
    private nonisolated static func hasSelectableFuel(_ input: FuelSelectionInput) -> Bool {
        let onRoute = Set(input.waypoints.map(\.key))
        return input.existingFuelStops.contains { stop in
            stop.isGas
                && !input.pastRangeIDs.contains(stop.id)
                && !input.pastRangeKeys.contains(stop.key)
                && !onRoute.contains(stop.key)
        }
    }

    /// Travel side, fuel plan, within-tank filter, distances, and the
    /// waypoint order. The polyline is measured once. Nothing here is
    /// isolated to the main actor.
    private nonisolated static func computeFuelSelection(
        _ input: FuelSelectionInput
    ) -> FuelSelectionOutput {
        let route: RouteGeometry.MeasuredRoute? = input.polylines.contains(where: { $0.count > 1 })
            ? RouteGeometry.MeasuredRoute(polylines: input.polylines)
            : nil
        var distances: [UUID: CLLocationDistance] = [:]
        distances.reserveCapacity(input.queries.count)
        for query in input.queries {
            distances[query.id] = projectedDistance(
                latitude: query.latitude,
                longitude: query.longitude,
                known: query.known,
                on: route
            )
        }

        var stationByID: [UUID: FuelSelectionStation] = [:]
        for station in input.stations {
            stationByID[station.id] = station
        }
        for stop in input.existingFuelStops where stationByID[stop.id] == nil {
            stationByID[stop.id] = stop
        }
        func cached(_ station: FuelSelectionStation) -> CLLocationDistance {
            distances[station.id] ?? station.distance
        }

        let preKeys = Set(input.waypoints.map(\.key))
        var pool = input.stations
        var draft = FuelPlanDraft(recommendedIDs: [], entries: [], hasGap: false)
        var chosen: [FuelSelectionStation] = []

        if input.replan {
            if let route {
                let travelIDs = Set(input.stations.filter { station in
                    let coordinate = CLLocationCoordinate2D(
                        latitude: station.latitude,
                        longitude: station.longitude
                    )
                    return RouteGeometry.isOnTravelSide(
                        coordinate,
                        on: route,
                        drivesOnRight: input.drivesOnRight
                    )
                }.map(\.id))
                // FUEL-8: the same pool the fuel list plans from. Rider's
                // side first; the other side fills any hop the rider's side
                // leaves longer than the reserve. A travel-side-only pool
                // used to stop the plan at the first long hop.
                let poolIDs = Set(preferredFuelPoolIDs(
                    marks: input.stations.map { ($0.id, $0.distance) },
                    travelSide: travelIDs,
                    totalDistance: input.totalDistance,
                    limit: input.tank * fuelSafetyFactor
                ))
                pool = input.stations.filter { poolIDs.contains($0.id) }
            }
            draft = fuelPlanAcrossFills(
                from: pool.map {
                    FuelCandidate(
                        id: $0.id,
                        distanceAlongRoute: $0.distance,
                        detourMeters: $0.detour,
                        key: $0.name + "|" + $0.key
                    )
                },
                totalDistance: input.totalDistance,
                range: input.tank,
                filledAt: plannedFillDistances(input, distances: distances),
                preferringFoodAt: input.foodIDs,
                departure: input.departure,
                totalTravelTime: input.totalTravelTime,
                unsearched: input.unsearched,
                clock: input.clock
            )
            // FUEL-8: every pump the plan names, in ride order. A pump past a
            // dry stretch (a `.pastRange` row right after the gap warning) is
            // where the rider fills next, so it is selected too and the tanks
            // after it are planned instead of the scan stopping at the gap.
            var planned: [UUID] = []
            for entry in draft.entries {
                switch entry {
                case .recommended(let id), .pastRange(let id):
                    planned.append(id)
                case .gap:
                    continue
                }
            }
            var taken = Set<String>()
            for id in planned {
                guard let station = stationByID[id],
                      station.isGas,
                      !preKeys.contains(station.key),
                      taken.insert(station.key).inserted else { continue }
                chosen.append(station)
            }
            chosen.sort { lhs, rhs in
                let a = cached(lhs), b = cached(rhs)
                return a != b ? a < b : lhs.name + "|" + lhs.key < rhs.name + "|" + rhs.key
            }
        } else {
            let selectable = input.existingFuelStops.filter { station in
                station.isGas
                    && !input.pastRangeIDs.contains(station.id)
                    && !input.pastRangeKeys.contains(station.key)
                    && !preKeys.contains(station.key)
            }
            chosen = selectable.sorted { cached($0) < cached($1) }
        }

        let placements = placedSelections(chosen, on: input, route: route)
        let hasInserts = placements.contains { placement in
            if case .insert = placement { return true }
            return false
        }
        let clearFuel = hasInserts && input.hasLegs
        var postKeys = Set<String>()
        if hasInserts {
            for placement in placements {
                switch placement {
                case .keep(let id):
                    if let waypoint = input.waypoints.first(where: { $0.id == id }) {
                        postKeys.insert(waypoint.key)
                    }
                case .insert(let id):
                    if let station = stationByID[id] {
                        postKeys.insert(station.key)
                    }
                }
            }
        } else {
            postKeys = preKeys
        }

        var kept: [UUID] = []
        if hasInserts {
            let insertedKeys = Set(chosen.map(\.key))
            for stop in input.buffered {
                if insertedKeys.contains(stop.key) || postKeys.contains(stop.key) {
                    continue
                }
                kept.append(stop.id)
            }
        }

        let remaining: [FuelSelectionStation]
        if clearFuel {
            remaining = []
        } else if input.replan {
            remaining = draft.recommendedIDs.compactMap { stationByID[$0] }
        } else {
            remaining = input.existingFuelStops
        }
        let rows: [FuelPlanRow]
        if clearFuel {
            rows = []
        } else if input.replan {
            rows = draftRows(draft, stations: stationByID, distances: distances)
        } else {
            rows = input.existingRows.map { row in
                guard row.kind != .gap, let distance = distances[row.stopID] else { return row }
                var copy = row
                copy.distance = distance
                return copy
            }
        }
        let anchors = publishedFillDistances(
            input: input,
            distances: distances,
            postKeys: postKeys,
            chosen: hasInserts ? chosen : [],
            remaining: remaining
        )
        let snapshot = fuelPlanSnapshot(FuelPlanInputs(
            rows: rows,
            onRouteKeys: postKeys,
            onRouteGasDistances: anchors,
            showsGap: hasInserts ? false : input.showsGap,
            tank: input.tank
        ))
        let visibleIDs = clearFuel ? [] : snapshot.visibleEntryIDs
        let labelIDs = clearFuel ? [] : snapshot.labelEntryIDs
        let overnightDistances = input.waypoints.compactMap { waypoint -> CLLocationDistance? in
            guard waypoint.isOvernight else { return nil }
            return distances[waypoint.id] ?? 0
        }
        let fillUpOvernightDistances = input.waypoints.compactMap { waypoint -> CLLocationDistance? in
            guard waypoint.isOvernight, waypoint.overnightHasGas else { return nil }
            return distances[waypoint.id] ?? 0
        }
        let labels = Self.fuelLabels(
            for: labelIDs,
            rows: rows,
            stations: stationByID,
            distances: distances,
            anchors: anchors,
            legs: input.driveLegs,
            checkedIDs: Set(kept),
            usesMetric: input.usesMetric,
            overnightDistances: overnightDistances,
            fillUpOvernightDistances: fillUpOvernightDistances,
            totalDistance: input.totalDistance,
            tank: input.tank
        )
        return FuelSelectionOutput(
            didReplan: input.replan,
            hasInserts: hasInserts,
            clearFuel: clearFuel,
            poolIDs: pool.map(\.id),
            recommendedIDs: draft.recommendedIDs,
            draft: draft,
            placements: hasInserts ? placements : [],
            keptBufferedIDs: kept,
            distances: distances,
            corridorGeneration: input.corridorGeneration,
            onRouteKeys: postKeys,
            fuelPlanKeys: clearFuel ? [] : snapshot.fuelPlanKeys,
            onRouteGasDistances: anchors,
            visibleEntryIDs: visibleIDs,
            planHasGap: draft.hasGap,
            labels: labels
        )
    }

    /// Labels for the visible fuel rows, from the sendable plan. Runs with
    /// the rest of the selection, off the main actor.
    private nonisolated static func fuelLabels(
        for visibleIDs: [String],
        rows: [FuelPlanRow],
        stations: [UUID: FuelSelectionStation],
        distances: [UUID: CLLocationDistance],
        anchors: [CLLocationDistance],
        legs: [FuelStopRidingTime.Leg],
        checkedIDs: Set<UUID>,
        usesMetric: Bool,
        overnightDistances: [CLLocationDistance],
        fillUpOvernightDistances: [CLLocationDistance],
        totalDistance: CLLocationDistance = 0,
        tank: CLLocationDistance = 0
    ) -> FuelRowLabelSet {
        var byEntry: [String: FuelPlanRow] = [:]
        for row in rows {
            byEntry[row.entryID] = row
        }
        var recommended: [(id: UUID, name: String, key: String, distance: CLLocationDistance)] = []
        var pastRange: [(id: UUID, name: String, key: String, distance: CLLocationDistance)] = []
        for entryID in visibleIDs {
            guard let row = byEntry[entryID], let station = stations[row.stopID] else { continue }
            let distance = distances[row.stopID] ?? station.distance
            let item = (id: station.id, name: station.name, key: station.key, distance: distance)
            switch row.kind {
            case .recommended:
                recommended.append(item)
            case .pastRange:
                pastRange.append(item)
            case .gap:
                break
            }
        }
        return fuelRowLabels(
            recommended: recommended,
            pastRange: pastRange,
            anchors: anchors,
            legs: legs,
            checkedIDs: checkedIDs,
            usesMetric: usesMetric,
            overnightDistances: overnightDistances,
            fillUpOvernightDistances: fillUpOvernightDistances,
            totalDistance: totalDistance,
            tank: tank
        )
    }

    private nonisolated static func projectedDistance(
        latitude: Double,
        longitude: Double,
        known: CLLocationDistance,
        on route: RouteGeometry.MeasuredRoute?
    ) -> CLLocationDistance {
        guard let route else { return known }
        let projected = RouteGeometry.distanceAlongRoute(
            of: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            on: route
        )
        return RouteGeometry.preferredDistanceAlongRoute(projected: projected, known: known)
    }

    /// Gas-fill waypoints the planner treats as already filled. Missing
    /// cache entries are 0, matching `gasFillDistances`.
    private nonisolated static func plannedFillDistances(
        _ input: FuelSelectionInput,
        distances: [UUID: CLLocationDistance]
    ) -> [CLLocationDistance] {
        guard input.countsGasFills else { return [] }
        return input.waypoints.compactMap { waypoint in
            guard Self.isTankFill(
                isGasFill: waypoint.isGasFill,
                isOvernight: waypoint.isOvernight,
                overnightHasGas: waypoint.overnightHasGas
            ) else {
                return nil
            }
            return distances[waypoint.id] ?? 0
        }
    }

    /// Mile marks stored with the fuel snapshot after the insert.
    private nonisolated static func publishedFillDistances(
        input: FuelSelectionInput,
        distances: [UUID: CLLocationDistance],
        postKeys: Set<String>,
        chosen: [FuelSelectionStation],
        remaining: [FuelSelectionStation]
    ) -> [CLLocationDistance] {
        var anchors = plannedFillDistances(input, distances: distances)
        if input.countsGasFills {
            for station in chosen {
                anchors.append(distances[station.id] ?? station.distance)
            }
        }
        for station in input.stations where postKeys.contains(station.key) {
            anchors.append(distances[station.id] ?? station.distance)
        }
        for stop in remaining where postKeys.contains(stop.key) {
            anchors.append(distances[stop.id] ?? stop.distance)
        }
        return anchors
    }

    /// Ride order for one assignment. Middle waypoints share one measurement.
    private nonisolated static func placedSelections(
        _ chosen: [FuelSelectionStation],
        on input: FuelSelectionInput,
        route: RouteGeometry.MeasuredRoute?
    ) -> [FuelPlacement] {
        let waypoints = input.waypoints
        guard waypoints.count >= 2 else {
            var occupied = Set(waypoints.map(\.key))
            var placements = waypoints.map { FuelPlacement.keep($0.id) }
            for station in chosen.sorted(by: { $0.distance < $1.distance }) {
                guard occupied.insert(station.key).inserted else { continue }
                placements.append(.insert(station.id))
            }
            return placements
        }
        var placed: [(distance: CLLocationDistance, placement: FuelPlacement)] = []
        for (index, waypoint) in waypoints.enumerated() {
            let distance: CLLocationDistance
            if index == 0 {
                distance = 0
            } else if index == waypoints.count - 1 {
                distance = .greatestFiniteMagnitude
            } else if let route {
                distance = RouteGeometry.distanceAlongRoute(
                    of: CLLocationCoordinate2D(
                        latitude: waypoint.latitude,
                        longitude: waypoint.longitude
                    ),
                    on: route
                )
            } else if input.polylines.isEmpty {
                distance = input.totalDistance * Double(index) / Double(max(waypoints.count, 1))
            } else {
                distance = 0
            }
            placed.append((distance, .keep(waypoint.id)))
        }
        var occupied = Set(waypoints.map(\.key))
        for station in chosen.sorted(by: { $0.distance < $1.distance }) {
            guard occupied.insert(station.key).inserted else { continue }
            let index = placed.firstIndex { $0.distance > station.distance } ?? placed.count
            placed.insert((station.distance, .insert(station.id)), at: index)
        }
        return placed.map(\.placement)
    }

    private nonisolated static func draftRows(
        _ draft: FuelPlanDraft,
        stations: [UUID: FuelSelectionStation],
        distances: [UUID: CLLocationDistance]
    ) -> [FuelPlanRow] {
        draft.entries.compactMap { entry in
            switch entry {
            case .recommended(let id):
                guard let station = stations[id] else { return nil }
                return FuelPlanRow(
                    entryID: "rec-\(id.uuidString)",
                    stopID: id,
                    key: station.key,
                    distance: distances[id] ?? station.distance,
                    kind: .recommended
                )
            case .pastRange(let id):
                guard let station = stations[id] else { return nil }
                return FuelPlanRow(
                    entryID: "past-\(id.uuidString)",
                    stopID: id,
                    key: station.key,
                    distance: distances[id] ?? station.distance,
                    kind: .pastRange
                )
            case .gap(let from, let to, _):
                return FuelPlanRow(
                    entryID: "gap-\(Int(from.rounded()))-\(Int(to.rounded()))",
                    stopID: UUID(),
                    key: "",
                    distance: 0,
                    kind: .gap
                )
            }
        }
    }

    /// Travel-side result for one line and one ordered station list. The
    /// indices point into that list, so a different list or line is a miss.
    private struct TravelSideCache {
        var generation: Int
        var stationIDs: [UUID]
        var keep: Set<Int>
    }

    @ObservationIgnored private var travelSideCache: TravelSideCache?
    @ObservationIgnored private var travelSideToken = 0

    /// Stations on the rider's side of the current line.
    /// A short line is scanned on the caller, so a unit test can read the
    /// pool immediately. A long line is scanned off the main actor: on an
    /// 80,000-point route the scan takes over a second, and the old
    /// `DispatchQueue.sync` held the main thread for all of it. Until that
    /// scan lands, the full list stands in (the same fallback the pool uses
    /// when the filter empties it), then the pool is rebuilt from the result.
    private func travelSideStations(from stations: [SuggestedStop]) -> [SuggestedStop] {
        guard !stations.isEmpty else { return [] }
        let polylines = legs.map { RouteGeometry.coordinates(of: $0.polyline) }
        guard polylines.contains(where: { $0.count > 1 }) else { return stations }
        let generation = routeGeometryGeneration
        let ids = stations.map(\.id)
        if let cache = travelSideCache, cache.generation == generation, cache.stationIDs == ids {
            return Self.keeping(cache.keep, of: stations)
        }
        let queries = stations.enumerated().map { index, stop in
            RouteGeometry.StationProjectionQuery(
                index: index,
                latitude: stop.coordinate.latitude,
                longitude: stop.coordinate.longitude
            )
        }
        let points = polylines.reduce(0) { $0 + $1.count }
        if points <= Self.inlineMeasureMaxPoints {
            travelSideToken &+= 1
            let keep = Set(RouteGeometry.travelSideIndices(queries: queries, polylines: polylines))
            travelSideCache = TravelSideCache(generation: generation, stationIDs: ids, keep: keep)
            return Self.keeping(keep, of: stations)
        }
        travelSideToken &+= 1
        let token = travelSideToken
        Task { @MainActor in
            let indices = await Self.travelSideIndicesOffMain(queries: queries, polylines: polylines)
            guard token == self.travelSideToken,
                  generation == self.routeGeometryGeneration else { return }
            self.travelSideCache = TravelSideCache(
                generation: generation,
                stationIDs: ids,
                keep: Set(indices)
            )
            // Rebuild only if the pool still holds the stations scanned.
            guard self.gasStations.map(\.id) == ids else { return }
            self.applyFuelCandidatePool()
        }
        return stations
    }

    private nonisolated static func keeping(
        _ keep: Set<Int>,
        of stations: [SuggestedStop]
    ) -> [SuggestedStop] {
        stations.enumerated().compactMap { keep.contains($0.offset) ? $0.element : nil }
    }

    /// The scan is nonisolated and only receives sendable values, so it
    /// runs off the main actor without capturing the view model or map items.
    /// The main actor suspends while it runs instead of waiting on it.
    private nonisolated static func travelSideIndicesOffMain(
        queries: [RouteGeometry.StationProjectionQuery],
        polylines: [[CLLocationCoordinate2D]]
    ) async -> [Int] {
        await Task.detached(priority: .userInitiated) {
            RouteGeometry.travelSideIndices(queries: queries, polylines: polylines)
        }.value
    }

    /// Recommended stops the button may insert. Each hop is measured from
    /// the latest fuel the rider can already reach: the start, a pump
    /// already on the route, or a stop this tap is inserting. A search
    /// result is not flagged `isGasFill`, so the pump the rider already
    /// added still has to count — otherwise the next station is measured
    /// from the origin and dropped even when the leg after that pump fits
    /// in the tank. A station past the tank from every reachable fill stays
    /// off the route, including one planned on the far side of a dry gap.
    private func fuelStopsWithinTank(from stops: [SuggestedStop]) -> [SuggestedStop] {
        let candidates = stops.map { stop in
            TankCandidate(id: stop.id, distance: cachedDistance(for: stop))
        }
        let ids = Self.reachableStopIDs(
            candidates: candidates,
            onRoute: onRouteGasDistances,
            tank: fuelRangeMeters
        )
        var chosen: [SuggestedStop] = []
        for stop in stops.sorted(by: { cachedDistance(for: $0) < cachedDistance(for: $1) }) {
            guard ids.contains(stop.id) else { break }
            chosen.append(stop)
        }
        return chosen
    }

    /// Changes stops and entries together, then publishes one fuel list.
    /// Callers that already hold `suppressDistanceRebuild` still get a
    /// single snapshot when the outer batch ends.
    private func mutateFuelList(_ body: () -> Void) {
        fuelListMutationDepth += 1
        let wasSuppressed = suppressDistanceRebuild
        suppressDistanceRebuild = true
        body()
        suppressDistanceRebuild = wasSuppressed
        fuelListMutationDepth -= 1
        if fuelListMutationDepth == 0, !suppressDistanceRebuild {
            publishFuelPlanSnapshot()
        }
    }

    /// Stores the visible rows and their labels in one assignment. The mile
    /// marks were already measured. View bodies read this value and do not
    /// rebuild a caption per row.
    private func publishFuelPlanSnapshot() {
        guard fuelListMutationDepth == 0, !suppressDistanceRebuild else { return }
        let inputs = fuelPlanInputs()
        let snapshot = Self.fuelPlanSnapshot(inputs)
        onRouteCoordinateKeys = snapshot.onRouteKeys
        fuelPlanCoordinateKeys = snapshot.fuelPlanKeys
        onRouteGasDistances = snapshot.onRouteGasDistances
        var byID: [String: FuelPlanEntry] = [:]
        if !snapshot.visibleEntryIDs.isEmpty || !snapshot.labelEntryIDs.isEmpty {
            byID.reserveCapacity(fuelPlanEntries.count)
            for entry in fuelPlanEntries {
                byID[entry.id] = entry
            }
        }
        let visible = snapshot.visibleEntryIDs.compactMap { byID[$0] }
        let labeled = snapshot.labelEntryIDs.compactMap { byID[$0] }
        fuelListPresentation = FuelListPresentation(
            visibleEntries: visible,
            labels: labels(for: labeled)
        )
    }

    /// Riding captions for the rows about to be shown. Formatting only —
    /// the mile marks are already measured.
    private func labels(for entries: [FuelPlanEntry]) -> FuelRowLabelSet {
        var recommended: [(id: UUID, name: String, key: String, distance: CLLocationDistance)] = []
        var pastRange: [(id: UUID, name: String, key: String, distance: CLLocationDistance)] = []
        for entry in entries {
            switch entry {
            case .recommended(let stop):
                recommended.append((
                    stop.id,
                    stop.name,
                    Self.coordinateKey(stop.coordinate),
                    cachedDistance(for: stop)
                ))
            case .pastRange(let stop):
                pastRange.append((
                    stop.id,
                    stop.name,
                    Self.coordinateKey(stop.coordinate),
                    cachedDistance(for: stop)
                ))
            case .gap:
                break
            }
        }
        let checked = Set(bufferedGasStops.map(\.id))
        var anchors = gasFillDistances
        anchors.append(contentsOf: recommended.map(\.distance))
        anchors.append(contentsOf: pastRange.map(\.distance))
        return Self.fuelRowLabels(
            recommended: recommended,
            pastRange: pastRange,
            anchors: anchors,
            legs: cachedDriveLegs,
            checkedIDs: checked,
            usesMetric: AppSettings.usesMetricUnits,
            overnightDistances: overnightDistancesAlongRoute(),
            fillUpOvernightDistances: overnightDistancesAlongRoute(fillUpsOnly: true),
            totalDistance: totalDistanceMeters,
            tank: fuelRangeMeters
        )
    }

    /// Formats each fuel row's title and mile caption. The two strings are
    /// one value, so the list cannot show "Fuel stop 12" with another
    /// station's "~164 mi from start" line.
    private nonisolated static func fuelRowLabels(
        recommended: [(id: UUID, name: String, key: String, distance: CLLocationDistance)],
        pastRange: [(id: UUID, name: String, key: String, distance: CLLocationDistance)],
        anchors: [CLLocationDistance],
        legs: [FuelStopRidingTime.Leg],
        checkedIDs: Set<UUID>,
        usesMetric: Bool,
        overnightDistances: [CLLocationDistance] = [],
        fillUpOvernightDistances: [CLLocationDistance] = [],
        totalDistance: CLLocationDistance = 0,
        tank: CLLocationDistance = 0
    ) -> FuelRowLabelSet {
        var set = FuelRowLabelSet()
        // `overnightDistances` set the riding clock's day start. Only an
        // Overnight with a named fill-up ends a fuel leg or restarts its miles.
        let legMarks = anchors + fillUpOvernightDistances
        func store(_ label: FuelRowLabel, id: UUID, key: String) {
            set.byID[id] = label
            if !key.isEmpty {
                set.byKey[key] = label
            }
        }
        for (number, stop) in recommended.enumerated() {
            let title = "Fuel stop \(number + 1): \(stop.name)"
            let caption = FuelStopRidingTime.fuelRowCaption(
                distanceMeters: stop.distance,
                anchors: anchors,
                legs: legs,
                dayStartMeters: HotelAlongRoute.dayStartDistance(
                    for: stop.distance,
                    overnightDistances: overnightDistances
                ),
                fuelResetMeters: HotelAlongRoute.dayStartDistance(
                    for: stop.distance,
                    overnightDistances: fillUpOvernightDistances
                ),
                usesMetric: usesMetric
            )
            let checked = checkedIDs.contains(stop.id)
            let tight = nextLegMeters(from: stop.distance, marks: legMarks, totalDistance: totalDistance)
                .flatMap { tightLegWarning(nextLegMeters: $0, tankMeters: tank, usesMetric: usesMetric) }
            store(
                FuelRowLabel(
                    title: title,
                    caption: caption,
                    accessibilityLabel: tight.map { "\(title), \(caption), \($0)" } ?? "\(title), \(caption)",
                    identifier: AccessibilityID.fuelStop(stop.name, checked: checked),
                    pastFullTank: false,
                    tightLeg: tight
                ),
                id: stop.id,
                key: stop.key
            )
        }
        for stop in pastRange {
            let caption = FuelStopRidingTime.fuelRowCaption(
                distanceMeters: stop.distance,
                anchors: anchors,
                legs: legs,
                dayStartMeters: HotelAlongRoute.dayStartDistance(
                    for: stop.distance,
                    overnightDistances: overnightDistances
                ),
                fuelResetMeters: HotelAlongRoute.dayStartDistance(
                    for: stop.distance,
                    overnightDistances: fillUpOvernightDistances
                ),
                usesMetric: usesMetric
            )
            let checked = checkedIDs.contains(stop.id)
            let note = pastRangeNotice
            store(
                FuelRowLabel(
                    title: stop.name,
                    caption: caption,
                    accessibilityLabel: "\(stop.name), \(caption), \(note)",
                    identifier: AccessibilityID.fuelStop(stop.name, checked: checked),
                    pastFullTank: true
                ),
                id: stop.id,
                key: stop.key
            )
        }
        return set
    }

    /// One pass over stations and waypoints. Coordinate keys are formatted
    /// here so the background pass does not touch map items.
    private func fuelPlanInputs() -> FuelPlanInputs {
        let onRouteKeys = Set(waypoints.map { Self.coordinateKey($0.coordinate) })
        var onRouteDistances = gasFillDistances
        for station in gasStations where onRouteKeys.contains(Self.coordinateKey(station.coordinate)) {
            onRouteDistances.append(cachedDistance(for: station))
        }
        for stop in fuelStops where onRouteKeys.contains(Self.coordinateKey(stop.coordinate)) {
            onRouteDistances.append(cachedDistance(for: stop))
        }
        let rows = fuelPlanEntries.map { entry -> FuelPlanRow in
            switch entry {
            case .recommended(let stop):
                return FuelPlanRow(
                    entryID: entry.id,
                    stopID: stop.id,
                    key: Self.coordinateKey(stop.coordinate),
                    distance: cachedDistance(for: stop),
                    kind: .recommended
                )
            case .pastRange(let stop):
                return FuelPlanRow(
                    entryID: entry.id,
                    stopID: stop.id,
                    key: Self.coordinateKey(stop.coordinate),
                    distance: cachedDistance(for: stop),
                    kind: .pastRange
                )
            case .gap:
                return FuelPlanRow(
                    entryID: entry.id,
                    stopID: UUID(),
                    key: "",
                    distance: 0,
                    kind: .gap
                )
            }
        }
        return FuelPlanInputs(
            rows: rows,
            onRouteKeys: onRouteKeys,
            onRouteGasDistances: onRouteDistances,
            showsGap: showsFuelGapWarning,
            tank: fuelRangeMeters
        )
    }

    private nonisolated static func fuelPlanSnapshot(
        _ inputs: FuelPlanInputs
    ) -> FuelPlanSnapshot {
        let recommended = inputs.rows.compactMap { row -> TankCandidate? in
            guard row.kind == .recommended else { return nil }
            return TankCandidate(id: row.stopID, distance: row.distance)
        }
        let reachable = reachableStopIDs(
            candidates: recommended,
            onRoute: inputs.onRouteGasDistances,
            tank: inputs.tank
        )
        var visible: [String] = []
        var labelIDs: [String] = []
        var onRouteLabels: [String] = []
        var keys = Set<String>()
        visible.reserveCapacity(inputs.rows.count)
        for row in inputs.rows {
            switch row.kind {
            case .recommended:
                guard reachable.contains(row.stopID) else { continue }
                // On-route pumps stay out of the list. Their label is still
                // part of this snapshot so the row title exists after the swap.
                if inputs.onRouteKeys.contains(row.key) {
                    onRouteLabels.append(row.entryID)
                    continue
                }
                visible.append(row.entryID)
                labelIDs.append(row.entryID)
                keys.insert(row.key)
            case .pastRange:
                guard inputs.showsGap, !inputs.onRouteKeys.contains(row.key) else { continue }
                visible.append(row.entryID)
                labelIDs.append(row.entryID)
                keys.insert(row.key)
            case .gap:
                if inputs.showsGap {
                    visible.append(row.entryID)
                    labelIDs.append(row.entryID)
                }
            }
        }
        // Number the rows the list shows first, then pumps already on the route.
        labelIDs.append(contentsOf: onRouteLabels)
        return FuelPlanSnapshot(
            visibleEntryIDs: visible,
            labelEntryIDs: labelIDs,
            fuelPlanKeys: keys,
            onRouteKeys: inputs.onRouteKeys,
            onRouteGasDistances: inputs.onRouteGasDistances
        )
    }

    /// Stops the tank can reach, in ride order. The first stop past the tank
    /// ends the walk, matching the selection the rider can insert.
    private nonisolated static func reachableStopIDs(
        candidates: [TankCandidate],
        onRoute: [CLLocationDistance],
        tank: CLLocationDistance
    ) -> Set<UUID> {
        let onRoute = onRoute.filter(\.isFinite)
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        var reachable: [CLLocationDistance] = [0]

        func alreadyReached(_ distance: CLLocationDistance) -> Bool {
            reachable.contains { abs($0 - distance) <= tolerance }
        }

        func withinTank(_ distance: CLLocationDistance) -> Bool {
            let prior = reachable.filter { $0 <= distance + tolerance }
            guard let anchor = prior.max() else { return false }
            let hop = distance - anchor
            guard hop.isFinite else { return false }
            if hop < 0 { return -hop <= tolerance }
            return hop <= tank
        }

        func absorbOnRouteFuel() {
            var added = true
            while added {
                added = false
                for distance in onRoute where !alreadyReached(distance) {
                    guard withinTank(distance) else { continue }
                    reachable.append(distance)
                    added = true
                }
            }
        }

        absorbOnRouteFuel()
        var ids = Set<UUID>()
        for stop in candidates.sorted(by: { $0.distance < $1.distance }) {
            guard stop.distance.isFinite, withinTank(stop.distance) else { break }
            ids.insert(stop.id)
            if !alreadyReached(stop.distance) {
                reachable.append(stop.distance)
            }
            absorbOnRouteFuel()
        }
        return ids
    }

    /// Puts the pre-Apply pumps back on their new mile marks. A follow-up
    /// search that fails or comes back empty must not be the list the rider sees.
    private func restorePreservedFuelPool() -> Bool {
        guard let pool = preservedFuelPool, !pool.isEmpty else { return false }
        preservedFuelPool = nil
        gasStations = pool
        reprojectPreservedGasStations()
        replanFuelStops(pairingFood: false)
        gasLoadState = .loaded
        return true
    }

    /// Mile marks for the pumps kept across a hotel Apply, measured on the
    /// line that now stops at the hotel.
    private func reprojectPreservedGasStations() {
        let polylines = suggestionRoutePolylines
        guard polylines.contains(where: { $0.count > 1 }) else { return }
        func project(_ stop: SuggestedStop) -> SuggestedStop {
            var copy = stop
            let projected = RouteGeometry.distanceAlongRoute(of: stop.coordinate, alongPolylines: polylines)
            copy.distanceAlongRoute = RouteGeometry.preferredDistanceAlongRoute(
                projected: projected,
                known: stop.distanceAlongRoute
            )
            copy.detourMeters = RouteGeometry.distanceFromRoute(of: stop.coordinate, alongPolylines: polylines)
            return copy
        }
        gasStations = gasStations.map(project)
        if travelSideGasStations.isEmpty {
            travelSideGasStations = gasStations
        } else {
            travelSideGasStations = travelSideGasStations.map(project)
        }
    }

    /// Re-selects the recommended fuel stops from the already-computed
    /// travel-side gas stations, e.g. after a fill is added. Cheap when the
    /// tank-interval search has already run — no network.
    ///
    /// An overnight hotel with a named fill-up splits the ride: that morning
    /// starts with a full tank, and the pumps that get the rider to the hotel
    /// stay on the list. A hotel without one does not split it; fuel carries
    /// over and the plan rides straight through.
    func replanFuelStops(pairingFood: Bool = true) {
        guard totalDistanceMeters > fuelRangeMeters else {
            mealWindowCandidateIDs = []
            fuelFoodStops = []
            pairedFuelStopIDs = []
            mutateFuelList {
                fuelStops = []
                fuelPlanEntries = []
                hasFuelGap = false
            }
            rescheduleHotelsIfEveningsMoved()
            return
        }
        let overnights = overnightDistancesAlongRoute(fillUpsOnly: true)
        let clock = fuelPlanningClock()
        let plan: FuelPlan
        if overnights.isEmpty {
            plan = Self.fuelPlan(
                from: travelSideGasStations,
                totalDistance: totalDistanceMeters,
                range: fuelRangeMeters,
                filledAt: gasFillDistances,
                preferringFoodAt: gasStopsWithFood,
                departure: effectiveDeparture,
                totalTravelTime: totalExpectedTravelTime,
                unsearched: unsearchedFuelDistances,
                clock: clock
            )
        } else {
            let tolerance = FuelStopRidingTime.sameStopToleranceMeters
            let gasFills = gasFillDistances.filter { fill in
                !overnights.contains { abs($0 - fill) <= tolerance }
            }
            plan = Self.fuelPlanPerLeg(
                from: travelSideGasStations,
                totalDistance: totalDistanceMeters,
                range: fuelRangeMeters,
                overnightDistances: overnights,
                gasFills: gasFills,
                preferringFoodAt: gasStopsWithFood,
                departure: effectiveDeparture,
                totalTravelTime: totalExpectedTravelTime,
                unsearched: unsearchedFuelDistances,
                clock: clock
            )
        }
        // One snapshot after both arrays are in place. Publishing from the
        // first assignment would number old rows against the new stops.
        mealWindowCandidateIDs = plan.mealWindowCandidateIDs
        mutateFuelList {
            fuelStops = plan.stops
            fuelPlanEntries = plan.entries
            // A dry stretch only becomes the rider-facing warning when this pool
            // came from a search that returned every sample. Departure-time meal
            // replans keep that trust bit; they do not invent a gap.
            hasFuelGap = plan.hasGap && gasCoverageTrusted
        }
        gasLog.info("fuel gap gen=\(self.gasGeneration, privacy: .public) planGap=\(plan.hasGap, privacy: .public) trusted=\(self.gasCoverageTrusted, privacy: .public) show=\(self.hasFuelGap, privacy: .public)")
        // Re-pair food when the range slider changes the chosen stops. The
        // identity guard inside makes this a no-op (no network) when the set
        // of stops is unchanged.
        if pairingFood {
            Task { await refreshFoodNearFuelStops() }
        }
        rescheduleHotelsIfEveningsMoved()
    }

    /// Fuel stops are stops on the clock, so a new fuel plan can move an
    /// Evening. Search lodging again only when one actually moved.
    private func rescheduleHotelsIfEveningsMoved() {
        guard FeatureFlags.hotelsAlongRoute, !UITestStubLaunch.isEnabled, !cachedDriveLegs.isEmpty else { return }
        let stops = rideClockStops(includingFuelStops: true)
        let zones = routeZones
        guard stops != hotelClockStops || zones != hotelClockZones else { return }
        let departureMinutes = HotelAlongRoute.minutes(from: Self.departureOverride ?? effectiveDeparture)
        let moved = HotelAlongRoute.evenings(
            legs: cachedDriveLegs,
            overnightDistances: overnightDistancesAlongRoute(),
            departureMinutes: departureMinutes,
            targetMinutes: hotelTargetMinutes,
            stops: stops,
            zones: zones
        )
        let threshold = AppSettings.metersPerMile
        let same = moved.count == plannedLodgingEvenings.count
            && zip(moved, plannedLodgingEvenings).allSatisfy {
                abs($0.targetDistance - $1.targetDistance) < threshold
            }
        guard same else {
            scheduleHotelSearch()
            return
        }
        hotelClockStops = stops
        hotelClockZones = zones
        // Arrivals moved even though the Evenings did not: recompute
        // captions and which options are inside the window from the places
        // already measured. Search again only if an evening lost them all.
        var replanned: [HotelEveningPlan] = []
        for plan in hotelEvenings {
            guard !plan.pool.isEmpty else {
                replanned.append(plan)
                continue
            }
            guard let fresh = hotelPlan(
                dayNumber: plan.dayNumber,
                dayStartDistance: plan.dayStartDistance,
                departureMinutes: plan.departureMinutes,
                pool: plan.pool,
                widened: plan.widened,
                targetMinutes: hotelTargetMinutes,
                legs: cachedDriveLegs
            ) else {
                scheduleHotelSearch()
                return
            }
            replanned.append(fresh)
        }
        hotelEvenings = replanned
    }

    /// Pairs nearby food to each recommended fuel stop with one bounded search
    /// per stop, so cost scales with the number of refuels (typically 1–3) and
    /// not the route length. Skips the work entirely when the set of fuel stops
    /// hasn't changed since the last pairing.
    /// Recommended fuel stops plus gas fills already on the ride. Pairing
    /// covers both so food stays under a pump after Apply (FP-1 / FP-4).
    private var foodPairingFuelStops: [SuggestedStop] {
        var seen = Set<String>()
        var stops: [SuggestedStop] = []
        for stop in fuelStops + appliedGasFillStops {
            let key = Self.coordinateKey(stop.coordinate)
            guard seen.insert(key).inserted else { continue }
            stops.append(stop)
        }
        return stops
    }

    /// Map pins for food paired to fuel. Skips places already on the ride.
    var foodNearFuelPins: [SuggestedStop] {
        var seen = Set<String>()
        var pins: [SuggestedStop] = []
        for pair in fuelFoodStops {
            for food in pair.nearbyFood {
                guard !isStopOnRoute(food) else { continue }
                let key = Self.coordinateKey(food.coordinate)
                guard seen.insert(key).inserted else { continue }
                pins.append(food)
            }
        }
        return pins
    }

    func refreshFoodNearFuelStops() async {
        let targets = foodPairingFuelStops
        let currentIDs = Set(targets.map(\.id))
        guard currentIDs != pairedFuelStopIDs else { return }
        pairedFuelStopIDs = currentIDs

        guard !targets.isEmpty else {
            fuelFoodStops = []
            return
        }

        // Project food onto the same polylines used everywhere else, computed
        // once and reused across the per-stop searches. Searches run off the
        // main actor via MapKit; we only publish the finished array.
        let legPolylines = legs.map { RouteGeometry.coordinates(of: $0.polyline) }
        var paired: [FuelFoodStop] = []
        for stop in targets {
            let food = await searchFood(
                near: stop.coordinate,
                alongPolylines: legPolylines
            )
            // Superseded mid-pairing: reset the identity guard so the next
            // run redoes the (abandoned) pairing, and leave state untouched.
            guard !Task.isCancelled else {
                pairedFuelStopIDs = []
                return
            }
            paired.append(FuelFoodStop(fuelStop: stop, nearbyFood: food))
        }
        fuelFoodStops = paired
        // What pairing learned counts for the planner too. Otherwise a
        // picked pump with food would lose a meal tank to a nearer one the
        // second pass found.
        for pair in paired {
            foodCheckedPumpIDs.insert(pair.fuelStop.id)
            if !pair.nearbyFood.isEmpty {
                gasStopsWithFood.insert(pair.fuelStop.id)
            }
        }
        // Food decides which fuel stops are Meal stops (45 min, #64).
        rescheduleHotelsIfEveningsMoved()
        await checkMealWindowPumpsForFood()
    }

    /// The meal-window food targets: up to `perTank` of each tank's best
    /// pumps not yet checked, without repeats, within the remaining budget.
    nonisolated static func mealFoodSearchTargets(
        windows: [[UUID]],
        checked: Set<UUID>,
        perTank: Int = mealFoodCandidatesPerTank,
        budget: Int
    ) -> [UUID] {
        guard budget > 0 else { return [] }
        var seen = checked
        var targets: [UUID] = []
        for window in windows {
            for id in window.prefix(perTank) where seen.insert(id).inserted {
                targets.append(id)
                if targets.count == budget { return targets }
            }
        }
        return targets
    }

    /// #69, second pass. The planner can only prefer a pump with food when
    /// it knows which pumps have food, and pairing only looks under the
    /// stops it already picked. So check a few of the pumps that competed
    /// for each meal-time tank, then plan again with what was found. Each
    /// pump is checked once per station list and the searches are capped
    /// per ride, so the passes stop on their own.
    private func checkMealWindowPumpsForFood() async {
        let targets = Self.mealFoodSearchTargets(
            windows: mealWindowCandidateIDs,
            checked: foodCheckedPumpIDs,
            budget: Self.mealFoodSearchesPerRide - mealFoodSearchesUsed
        )
        guard !targets.isEmpty else { return }
        var byID: [UUID: SuggestedStop] = [:]
        for stop in gasStations + travelSideGasStations {
            byID[stop.id] = stop
        }
        let generation = gasGeneration
        let legPolylines = legs.map { RouteGeometry.coordinates(of: $0.polyline) }
        var foundFood = false
        for id in targets {
            guard let pump = byID[id] else { continue }
            let food = await searchFood(near: pump.coordinate, alongPolylines: legPolylines)
            // A new gas search reset the lists while this one waited.
            guard generation == gasGeneration, !Task.isCancelled else { return }
            foodCheckedPumpIDs.insert(id)
            mealFoodSearchesUsed += 1
            if !food.isEmpty, gasStopsWithFood.insert(id).inserted {
                foundFood = true
            }
        }
        // Only a pump newly known to have food can change a pick.
        if foundFood {
            replanFuelStops()
        }
    }

    private func resetMealFoodChecks() {
        mealWindowCandidateIDs = []
        foodCheckedPumpIDs = []
        mealFoodSearchesUsed = 0
    }


    /// Whether a gas station is one of the auto-recommended fuel stops.
    func isRecommendedFuelStop(_ stop: SuggestedStop) -> Bool {
        fuelStops.contains { $0.id == stop.id }
    }

    /// Fraction of the tank range at which a refuel is recommended, leaving a
    /// safety buffer so the rider isn't running on fumes (~85% = ~15% reserve,
    /// about 25 miles on a 170-mile tank).
    nonisolated static let fuelSafetyFactor = 0.85

    /// FUEL-9: a committed stop is at least this fraction of the tank past
    /// the previous fill (25 mi on a 100 mi tank). A shorter hop is taken
    /// only when no station at or past this spacing is inside the tank and
    /// the short hop is the only way to reach farther fuel or the
    /// destination.
    nonisolated static let fuelStopMinimumSeparationFactor = 0.25

    /// FUEL-9: stations whose miles differ by less than this fraction of the
    /// tank are treated as the same pick; the stable key decides. Search
    /// noise of a few hundred meters must not flip the stop.
    nonisolated static let fuelStopTieBandFactor = 0.01

    /// FUEL-7: on a full-tank start, the first recommended fill stays at or
    /// past this fraction of the tank when a later in-window option exists.
    /// 35% of 100 miles is mile 35; of 170 miles is ~mile 60.
    nonisolated static let fuelFirstFillEarlyFloorFactor = 0.35

    /// How close food must sit to a pump to count as "food at the stop."
    /// Matches `StopSuggestionService.findFood`'s default radius.
    nonisolated static let fuelFoodRadiusMeters: CLLocationDistance = 1_500

    /// Corridor for tank-interval gas/food search. Wider than the chip
    /// suggestion default (~5 mi) so a pump a town off the sample still counts.
    /// Each lookup keeps stations inside this radius of its sample, about 15 miles.
    nonisolated static let fuelSearchCorridorMeters: CLLocationDistance = 24_000

    /// Overlap between neighboring search bubbles, as a fraction of the
    /// diameter. The step stays under two radii so a bend in the highway
    /// still falls inside a lookup.
    nonisolated static let fuelSearchCoverOverlap = 0.15

    /// Along-route spacing of fuel searches. Bubbles of `fuelSearchCorridorMeters`
    /// overlap by `fuelSearchCoverOverlap`.
    nonisolated static let fuelSearchCoverStepMeters: CLLocationDistance =
        fuelSearchCorridorMeters * 2 * (1 - fuelSearchCoverOverlap)

    /// First-pass lookups. One per comfort edge, capped at the MapKit
    /// rate window. The dense 25-mile grid was about 110 requests and the
    /// later ones were throttled, which the planner read as no gas from
    /// mile 560 to 1,904.
    nonisolated static let fuelSearchMaxSamples = MapSearchPace.maxRequestsPerWindow

    /// Distances for the first fuel search: the comfort edge of every tank.
    /// About 14 lookups on a 2,471-mile ride with a 200-mile tank, inside
    /// one rate window. Gaps wider than the reserve are filled afterwards
    /// by `fuelDensifySearchDistances`.
    nonisolated static func fuelSearchDistances(
        totalDistance: CLLocationDistance,
        range: CLLocationDistance,
        safetyFactor: Double = fuelSafetyFactor,
        maxCount: Int = fuelSearchMaxSamples
    ) -> [CLLocationDistance] {
        guard range > 0, totalDistance > 0, maxCount > 0 else { return [] }

        let interval = range * safetyFactor
        guard interval > 0 else { return [] }

        if totalDistance <= range {
            return [min(totalDistance * 0.5, interval)]
        }

        var edges: [CLLocationDistance] = []
        var k = 1
        while true {
            let edge = interval * Double(k)
            if edge < totalDistance {
                edges.append(edge)
            }
            if edge >= totalDistance { break }
            k += 1
            if k > 10_000 { break }
        }

        // More comfort edges than the budget. Thin them, keeping both ends.
        if edges.count >= maxCount {
            return spacedDistances(edges, max: maxCount)
        }
        return edges
    }

    /// Extra lookups between two found stations that are farther apart than
    /// `limit` (the reserve). The open road before the first station and
    /// after the last one stays on the coarse pass. A hop inside the
    /// reserve adds nothing, and a failed sample inside a stretch is not
    /// a hole to fill. Samples stay about `fuelSearchCoverStepMeters`
    /// apart so the 15-mile corridor still overlaps, which is what keeps
    /// Arizona I-10 (Eloy to Quartzsite) inside the reserve.
    nonisolated static func fuelDensifySearchDistances(
        totalDistance: CLLocationDistance,
        limit: CLLocationDistance,
        stationDistances: [CLLocationDistance],
        alreadySearched: [CLLocationDistance] = [],
        unsearched: [CLLocationDistance] = [],
        coverStep: CLLocationDistance = fuelSearchCoverStepMeters,
        radius: CLLocationDistance = fuelSearchCorridorMeters,
        maxCount: Int = MapSearchPace.maxRequestsPerWindow
    ) -> [CLLocationDistance] {
        guard limit > 0, coverStep > 0, radius > 0, totalDistance > limit, maxCount > 0 else {
            return []
        }
        // A hop inside the reserve, and a hop that crosses a failed lookup,
        // adds nothing.
        // The start (full tank) and the destination bound the first and last
        // hop, so the stretch before the first pump and after the last one is
        // densified too (FUEL-1/FUEL-2). A route with no pumps at all is left
        // to the coarse pass.
        let found = stationDistances.filter { $0 > 0 && $0 < totalDistance }.sorted()
        guard !found.isEmpty else { return [] }
        let stations = [0] + found + [totalDistance]

        func covered(_ distance: CLLocationDistance, by points: [CLLocationDistance]) -> Bool {
            points.contains { abs($0 - distance) <= radius }
        }

        var gaps: [(start: CLLocationDistance, end: CLLocationDistance)] = []
        for index in 1..<stations.count {
            let start = stations[index - 1]
            let end = stations[index]
            guard end - start > limit else { continue }
            if unsearched.contains(where: { $0 > start && $0 < end }) { continue }
            gaps.append((start, end))
        }
        // Widest hole first, so one desert does not lose its lookups to
        // a long prefix that already has a station near every tank.
        gaps.sort { ($0.end - $0.start) > ($1.end - $1.start) }

        var samples: [CLLocationDistance] = []
        for gap in gaps {
            if samples.count >= maxCount { break }
            var cursor = gap.start
            while cursor < gap.end, samples.count < maxCount {
                let known = alreadySearched + samples
                if covered(cursor, by: known) {
                    cursor += radius * 0.5
                    continue
                }
                samples.append(cursor)
                cursor += coverStep
            }
            let known = alreadySearched + samples
            if samples.count < maxCount,
               !covered(gap.end, by: known),
               gap.end < totalDistance,
               gap.end > gap.start,
               !samples.contains(where: { abs($0 - gap.end) < 1 }) {
                samples.append(gap.end)
            }
        }
        return samples.sorted()
    }

    /// Highlight lookups spread across the whole ride. A handful, paced
    /// with the fuel search, so a long interstate still gets sights instead
    /// of an empty section after the gas queries have used the rate window.
    nonisolated static func highlightSearchDistances(
        totalDistance: CLLocationDistance,
        maxCount: Int = 12
    ) -> [CLLocationDistance] {
        guard totalDistance > 0, maxCount > 0 else { return [] }
        if maxCount == 1 { return [totalDistance * 0.5] }
        let step = totalDistance / Double(maxCount + 1)
        return (1...maxCount).compactMap { index in
            let distance = step * Double(index)
            return distance < totalDistance ? distance : nil
        }
    }

    /// Spreads `samples` down to `limit` items, keeping the first and last.
    private nonisolated static func spacedDistances(
        _ samples: [CLLocationDistance],
        max limit: Int
    ) -> [CLLocationDistance] {
        guard limit > 0 else { return [] }
        guard samples.count > limit else { return samples }
        guard limit > 1 else { return samples.isEmpty ? [] : [samples[0]] }
        let step = Double(samples.count - 1) / Double(limit - 1)
        return (0..<limit).map { samples[Int((Double($0) * step).rounded())] }
    }

    /// Gas stations that have at least one food stop within `radiusMeters`.
    nonisolated static func gasStopsWithNearbyFood(
        _ gasStops: [SuggestedStop],
        food: [SuggestedStop],
        radiusMeters: CLLocationDistance = fuelFoodRadiusMeters
    ) -> Set<UUID> {
        guard !food.isEmpty else { return [] }
        var ids = Set<UUID>()
        for gas in gasStops {
            let gasLocation = CLLocation(
                latitude: gas.coordinate.latitude,
                longitude: gas.coordinate.longitude
            )
            let nearby = food.contains { stop in
                gasLocation.distance(from: CLLocation(
                    latitude: stop.coordinate.latitude,
                    longitude: stop.coordinate.longitude
                )) <= radiusMeters
            }
            if nearby {
                ids.insert(gas.id)
            }
        }
        return ids
    }

    /// Distances along the current route of rider-added gas waypoints and
    /// overnight hotels with a named fill-up. Each is a full tank, so later
    /// recommendations start from that point. The values were measured when
    /// the waypoints or the route changed.
    private var gasFillDistances: [CLLocationDistance] {
        guard !legs.isEmpty || plannedCorridor.contains(where: { $0.count > 1 }) else { return [] }
        let cache = distanceAlongRouteCache
        guard cache.generation == routeGeometryGeneration else {
            return waypoints.indices.compactMap { index in
                isTankFill(at: index) ? 0 : nil
            }
        }
        return waypoints.enumerated().compactMap { index, waypoint in
            isTankFill(at: index) ? (cache.distances[waypoint.id] ?? 0) : nil
        }
    }

    /// Whether `date` falls in a typical meal window (breakfast / lunch / dinner).
    nonisolated static func isMealTime(
        _ date: Date,
        windows: [MealWindow] = MealWindow.typical,
        calendar: Calendar = .current
    ) -> Bool {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        let minutes = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        return windows.contains { window in
            if window.startMinutes <= window.endMinutes {
                return minutes >= window.startMinutes && minutes < window.endMinutes
            }
            return minutes >= window.startMinutes || minutes < window.endMinutes
        }
    }

    /// ETA at `distance` along the ride, interpolating travel time by fraction
    /// of total distance. Used to decide whether a tank-interval stop is a meal.
    nonisolated static func etaAlongRoute(
        distance: CLLocationDistance,
        totalDistance: CLLocationDistance,
        departure: Date,
        totalTravelTime: TimeInterval
    ) -> Date {
        guard totalDistance > 0, totalTravelTime > 0 else { return departure }
        let fraction = min(max(distance / totalDistance, 0), 1)
        return departure.addingTimeInterval(totalTravelTime * fraction)
    }

    /// Greedy fuel-stop selection. From the last fill-up (ride start, or a
    /// rider-added gas waypoint in `filledAt`), pick the gas station as far
    /// along as possible whose ridden hop stays within `safetyFactor` of the
    /// tank (so there's a reserve). The ridden hop is the along-route
    /// distance plus the detour back from the previous pump and out to this
    /// one — the leg Select recommended's replan actually rides. Food is
    /// optional: when the tank-interval ETA is near breakfast / lunch /
    /// dinner *and* `preferringFoodAt` lists an in-window pump, that pump
    /// wins over gas-only in the same window (FUEL-8), but the first fill of
    /// a full tank never lands in the first ~35% of tank range when a later
    /// in-window option exists (FUEL-7). Off-meal or missing food never
    /// skips the stop. That hop, including the leg into the destination,
    /// stays inside the reserve (tank × 0.85) when any station fits there.
    /// When the reserve window is empty, the nearest station still inside
    /// the full tank is the next stop. A station beyond the tank is not a
    /// fuel stop. Planning continues until the distance left fits in the
    /// reserve. A last stretch inside the hard tank with no station is not
    /// a gap.
    ///
    /// A hop shorter than `minimumSeparationFactor` of the tank is skipped
    /// when it does not unlock a station past the current reach. A segment
    /// with no useful station inside the hard range is a named gap from the
    /// last reachable station to the next one (or the destination). That
    /// next station is listed as past range, not as "Fuel stop N", and
    /// planning resumes from it so later in-range tanks still appear.
    ///
    /// `range`, `totalDistance`, `filledAt`, and each stop's
    /// `distanceAlongRoute` are meters along the road (polyline length summed
    /// across legs, the same unit as `MKRoute.distance`). The tank slider
    /// stores miles and converts with `AppSettings.metersPerMile` before this
    /// runs.
    nonisolated static func planFuelStops(
        from gasStops: [SuggestedStop],
        totalDistance: CLLocationDistance,
        range: CLLocationDistance,
        filledAt: [CLLocationDistance] = [],
        safetyFactor: Double = fuelSafetyFactor,
        preferringFoodAt: Set<UUID> = [],
        departure: Date? = nil,
        totalTravelTime: TimeInterval = 0,
        mealWindows: [MealWindow] = MealWindow.typical,
        calendar: Calendar = .current
    ) -> (stops: [SuggestedStop], hasGap: Bool) {
        let plan = fuelPlan(
            from: gasStops,
            totalDistance: totalDistance,
            range: range,
            filledAt: filledAt,
            safetyFactor: safetyFactor,
            preferringFoodAt: preferringFoodAt,
            departure: departure,
            totalTravelTime: totalTravelTime,
            mealWindows: mealWindows,
            calendar: calendar
        )
        return (plan.stops, plan.hasGap)
    }

    nonisolated static func fuelPlan(
        from gasStops: [SuggestedStop],
        totalDistance: CLLocationDistance,
        range: CLLocationDistance,
        filledAt: [CLLocationDistance] = [],
        safetyFactor: Double = fuelSafetyFactor,
        minimumSeparationFactor: Double = fuelStopMinimumSeparationFactor,
        preferringFoodAt: Set<UUID> = [],
        departure: Date? = nil,
        totalTravelTime: TimeInterval = 0,
        mealWindows: [MealWindow] = MealWindow.typical,
        calendar: Calendar = .current,
        unsearched: [CLLocationDistance] = [],
        clock: RideClock? = nil,
        planOrigin: CLLocationDistance = 0
    ) -> FuelPlan {
        // FUEL-7: a place that does not sell fuel never takes a slot or
        // counts toward range; the planner moves on to the next real pump.
        let gasStops = gasStops.filter(\.mayBeFuelPump)
        let draft = fuelPlanAcrossFills(
            from: gasStops.map {
                FuelCandidate(
                    id: $0.id,
                    distanceAlongRoute: $0.distanceAlongRoute,
                    detourMeters: $0.detourMeters,
                    key: $0.name + "|" + coordinateKey($0.coordinate)
                )
            },
            totalDistance: totalDistance,
            range: range,
            filledAt: filledAt,
            safetyFactor: safetyFactor,
            minimumSeparationFactor: minimumSeparationFactor,
            preferringFoodAt: preferringFoodAt,
            departure: departure,
            totalTravelTime: totalTravelTime,
            mealWindows: mealWindows,
            calendar: calendar,
            unsearched: unsearched,
            clock: clock,
            planOrigin: planOrigin
        )
        return fuelPlan(from: draft, stops: gasStops)
    }

    /// Rider-added gas fills in route order. Starting the plan at
    /// filledAt.max() skipped every stretch before the last applied fill, so
    /// a stop needed to reach that fill was dropped (Codex P1 on #112).
    /// Each stretch runs from the previous Fill (planOrigin: the route start
    /// or a fill-up Overnight, then each applied fill) to the next applied
    /// fill, and the last from the last applied fill to totalDistance. The
    /// rider leaves every applied fill with a full tank, so each stretch
    /// plans on its own. With no applied fill ahead of planOrigin this is
    /// the single plan it always was.
    fileprivate nonisolated static func fuelPlanAcrossFills(
        from candidates: [FuelCandidate],
        totalDistance: CLLocationDistance,
        range: CLLocationDistance,
        filledAt: [CLLocationDistance] = [],
        safetyFactor: Double = fuelSafetyFactor,
        minimumSeparationFactor: Double = fuelStopMinimumSeparationFactor,
        preferringFoodAt: Set<UUID> = [],
        departure: Date? = nil,
        totalTravelTime: TimeInterval = 0,
        mealWindows: [MealWindow] = MealWindow.typical,
        calendar: Calendar = .current,
        unsearched: [CLLocationDistance] = [],
        clock: RideClock? = nil,
        planOrigin: CLLocationDistance = 0
    ) -> FuelPlanDraft {
        let origin = planOrigin.isFinite ? max(0, planOrigin) : 0
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        var fills: [CLLocationDistance] = []
        for fill in filledAt.sorted() {
            guard fill.isFinite, fill > origin + tolerance, fill < totalDistance - tolerance else { continue }
            if let last = fills.last, abs(fill - last) <= tolerance { continue }
            fills.append(fill)
        }
        func segment(
            candidates: [FuelCandidate],
            start: CLLocationDistance,
            end: CLLocationDistance?,
            unsearched: [CLLocationDistance]
        ) -> FuelPlanDraft {
            fuelPlanDraft(
                from: candidates,
                totalDistance: totalDistance,
                range: range,
                filledAt: [start],
                safetyFactor: safetyFactor,
                minimumSeparationFactor: minimumSeparationFactor,
                preferringFoodAt: preferringFoodAt,
                departure: departure,
                totalTravelTime: totalTravelTime,
                mealWindows: mealWindows,
                calendar: calendar,
                unsearched: unsearched,
                clock: clock,
                planningEnd: end
            )
        }
        guard !fills.isEmpty else {
            return segment(candidates: candidates, start: origin, end: nil, unsearched: unsearched)
        }
        let edges = [origin] + fills
        var recommendedIDs: [UUID] = []
        var entries: [FuelPlanDraftEntry] = []
        var mealWindowCandidateIDs: [[UUID]] = []
        var hasGap = false
        for (index, start) in edges.enumerated() {
            let isLast = index == edges.count - 1
            let end: CLLocationDistance? = isLast ? nil : edges[index + 1]
            let stretchEnd = end ?? totalDistance
            let stretchCandidates = candidates.filter { candidate in
                candidate.distanceAlongRoute > start + tolerance
                    && (isLast || candidate.distanceAlongRoute < stretchEnd - tolerance)
            }
            let stretchUnsearched = unsearched.filter { sample in
                sample > start + tolerance && (isLast || sample < stretchEnd - tolerance)
            }
            let draft = segment(
                candidates: stretchCandidates,
                start: start,
                end: end,
                unsearched: stretchUnsearched
            )
            recommendedIDs.append(contentsOf: draft.recommendedIDs)
            entries.append(contentsOf: draft.entries)
            mealWindowCandidateIDs.append(contentsOf: draft.mealWindowCandidateIDs)
            hasGap = hasGap || draft.hasGap
        }
        return FuelPlanDraft(
            recommendedIDs: recommendedIDs,
            entries: entries,
            hasGap: hasGap,
            mealWindowCandidateIDs: mealWindowCandidateIDs
        )
    }

    /// Fuel for each riding day. `overnightDistances` are full tanks, so the
    /// stretch before a hotel is planned on its own and is not dropped when
    /// the next morning's tank is full.
    nonisolated static func planFuelStopsPerLeg(
        from gasStops: [SuggestedStop],
        totalDistance: CLLocationDistance,
        range: CLLocationDistance,
        overnightDistances: [CLLocationDistance],
        gasFills: [CLLocationDistance] = [],
        safetyFactor: Double = fuelSafetyFactor,
        preferringFoodAt: Set<UUID> = [],
        departure: Date? = nil,
        totalTravelTime: TimeInterval = 0,
        mealWindows: [MealWindow] = MealWindow.typical,
        calendar: Calendar = .current
    ) -> (stops: [SuggestedStop], hasGap: Bool) {
        let plan = fuelPlanPerLeg(
            from: gasStops,
            totalDistance: totalDistance,
            range: range,
            overnightDistances: overnightDistances,
            gasFills: gasFills,
            safetyFactor: safetyFactor,
            preferringFoodAt: preferringFoodAt,
            departure: departure,
            totalTravelTime: totalTravelTime,
            mealWindows: mealWindows,
            calendar: calendar
        )
        return (plan.stops, plan.hasGap)
    }

    nonisolated static func fuelPlanPerLeg(
        from gasStops: [SuggestedStop],
        totalDistance: CLLocationDistance,
        range: CLLocationDistance,
        overnightDistances: [CLLocationDistance],
        gasFills: [CLLocationDistance] = [],
        safetyFactor: Double = fuelSafetyFactor,
        preferringFoodAt: Set<UUID> = [],
        departure: Date? = nil,
        totalTravelTime: TimeInterval = 0,
        mealWindows: [MealWindow] = MealWindow.typical,
        calendar: Calendar = .current,
        unsearched: [CLLocationDistance] = [],
        clock: RideClock? = nil
    ) -> FuelPlan {
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        var boundaries: [CLLocationDistance] = []
        for distance in overnightDistances.sorted() {
            guard distance.isFinite, distance > tolerance, distance < totalDistance - tolerance else { continue }
            if let last = boundaries.last, abs(distance - last) <= tolerance { continue }
            boundaries.append(distance)
        }
        let edges = [0.0] + boundaries + [totalDistance]
        var stops: [SuggestedStop] = []
        var entries: [FuelPlanEntry] = []
        var hasGap = false
        var mealCandidateLists: [[UUID]] = []
        for index in 0..<(edges.count - 1) {
            let start = edges[index]
            let end = edges[index + 1]
            let segmentStations = gasStops.filter { stop in
                stop.distanceAlongRoute > start + tolerance
                    && stop.distanceAlongRoute < end - tolerance
            }
            let segmentFills = gasFills.filter { fill in
                fill > start + tolerance && fill < end - tolerance
            }
            let segmentUnsearched = unsearched.filter { sample in
                sample > start + tolerance && sample < end - tolerance
            }
            let plan = fuelPlan(
                from: segmentStations,
                totalDistance: end,
                range: range,
                filledAt: segmentFills,
                safetyFactor: safetyFactor,
                preferringFoodAt: preferringFoodAt,
                departure: departure,
                totalTravelTime: totalTravelTime,
                mealWindows: mealWindows,
                calendar: calendar,
                unsearched: segmentUnsearched,
                clock: clock,
                planOrigin: start
            )
            stops.append(contentsOf: plan.stops)
            entries.append(contentsOf: plan.entries)
            hasGap = hasGap || plan.hasGap
            mealCandidateLists.append(contentsOf: plan.mealWindowCandidateIDs)
        }
        return FuelPlan(stops: stops, entries: entries, hasGap: hasGap, mealWindowCandidateIDs: mealCandidateLists)
    }

    /// Maps a background plan back onto the stops the rider is holding.
    fileprivate nonisolated static func fuelPlan(
        from draft: FuelPlanDraft,
        stops: [SuggestedStop]
    ) -> FuelPlan {
        var byID: [UUID: SuggestedStop] = [:]
        byID.reserveCapacity(stops.count)
        for stop in stops where byID[stop.id] == nil {
            byID[stop.id] = stop
        }
        let recommended = draft.recommendedIDs.compactMap { byID[$0] }
        let entries = draft.entries.compactMap { entry -> FuelPlanEntry? in
            switch entry {
            case .recommended(let id):
                guard let stop = byID[id] else { return nil }
                return .recommended(stop)
            case .pastRange(let id):
                guard let stop = byID[id] else { return nil }
                return .pastRange(stop)
            case .gap(let fromMeters, let toMeters, let rangeMeters):
                return .gap(FuelGap(
                    fromMeters: fromMeters,
                    toMeters: toMeters,
                    rangeMeters: rangeMeters
                ))
            }
        }
        return FuelPlan(
            stops: recommended,
            entries: entries,
            hasGap: draft.hasGap,
            mealWindowCandidateIDs: draft.mealWindowCandidateIDs
        )
    }

    /// FUEL-9: the planner's candidate pool in one canonical form. Repeats
    /// of the same place (same key within 500 m of road) collapse to one,
    /// then ride order with stable tie-breaks: mile, key, detour. Input order
    /// and duplicate copies from separate searches no longer matter.
    fileprivate nonisolated static func canonicalFuelCandidates(
        _ candidates: [FuelCandidate]
    ) -> [FuelCandidate] {
        let ordered = candidates.sorted { lhs, rhs in
            if lhs.distanceAlongRoute != rhs.distanceAlongRoute {
                return lhs.distanceAlongRoute < rhs.distanceAlongRoute
            }
            return fuelCandidateKeyOrder(lhs, rhs)
        }
        let sameStop: CLLocationDistance = 500
        var kept: [FuelCandidate] = []
        var lastByKey: [String: CLLocationDistance] = [:]
        for candidate in ordered {
            if !candidate.key.isEmpty, let previous = lastByKey[candidate.key],
               candidate.distanceAlongRoute - previous <= sameStop {
                continue
            }
            if !candidate.key.isEmpty {
                lastByKey[candidate.key] = candidate.distanceAlongRoute
            }
            kept.append(candidate)
        }
        return kept
    }

    /// Stable order that does not use the per-search `id`: key, detour, then
    /// mile. `id` is only the last resort for keyless test fixtures.
    fileprivate nonisolated static func fuelCandidateKeyOrder(
        _ lhs: FuelCandidate, _ rhs: FuelCandidate
    ) -> Bool {
        if lhs.key != rhs.key { return lhs.key < rhs.key }
        if lhs.detourMeters != rhs.detourMeters { return lhs.detourMeters < rhs.detourMeters }
        if lhs.distanceAlongRoute != rhs.distanceAlongRoute {
            return lhs.distanceAlongRoute < rhs.distanceAlongRoute
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    fileprivate nonisolated static func fuelPlanDraft(
        from candidates: [FuelCandidate],
        totalDistance: CLLocationDistance,
        range: CLLocationDistance,
        filledAt: [CLLocationDistance] = [],
        safetyFactor: Double = fuelSafetyFactor,
        minimumSeparationFactor: Double = fuelStopMinimumSeparationFactor,
        preferringFoodAt: Set<UUID> = [],
        departure: Date? = nil,
        totalTravelTime: TimeInterval = 0,
        mealWindows: [MealWindow] = MealWindow.typical,
        calendar: Calendar = .current,
        unsearched: [CLLocationDistance] = [],
        clock: RideClock? = nil,
        planningEnd: CLLocationDistance? = nil
    ) -> FuelPlanDraft {
        guard range > 0, totalDistance > range else {
            return FuelPlanDraft(recommendedIDs: [], entries: [], hasGap: false)
        }
        // The stretch ends at the next applied fill when there is one; the
        // rider fills there. ETA fractions still use the whole route.
        let legEnd: CLLocationDistance = {
            guard let planningEnd, planningEnd.isFinite else { return totalDistance }
            return min(max(0, planningEnd), totalDistance)
        }()

        let comfortRange = range * safetyFactor
        let minimumSeparation = range * minimumSeparationFactor
        let sorted = canonicalFuelCandidates(candidates)
        let tieBand = range * fuelStopTieBandFactor
        var recommendedIDs: [UUID] = []
        var entries: [FuelPlanDraftEntry] = []
        var skippedNear = Set<UUID>()
        var mealWindowCandidateIDs: [[UUID]] = []
        // Rider-added gas stops count as fills; later pumps plan from the last one.
        var lastRefuel: CLLocationDistance = max(0, filledAt.max() ?? 0)
        // Detour of the pump we just left. The next leg starts there, off the
        // line, so the replan rides this distance again on the way out.
        var lastDetour: CLLocationDistance = 0
        var steps = 0
        let stepLimit = max(sorted.count * 3, 1) + 4

        func finiteDetour(_ stop: FuelCandidate) -> CLLocationDistance {
            let detour = stop.detourMeters
            guard detour.isFinite else { return 0 }
            return max(0, detour)
        }

        /// Along-route progress plus both detours. This is the leg length
        /// after Select recommended inserts the stop and the route replans.
        func riddenHop(to stop: FuelCandidate) -> CLLocationDistance {
            (stop.distanceAlongRoute - lastRefuel) + lastDetour + finiteDetour(stop)
        }

        func crossesUnsearched(_ distance: CLLocationDistance) -> Bool {
            unsearched.contains { sample in
                sample > lastRefuel + 1 && sample < distance - 1
            }
        }

        func inWindow(_ limit: CLLocationDistance) -> [FuelCandidate] {
            sorted.filter {
                $0.distanceAlongRoute > lastRefuel
                    && riddenHop(to: $0) <= limit
                    && !skippedNear.contains($0.id)
                    && !crossesUnsearched($0.distanceAlongRoute)
            }
        }

        // FUEL-7 / FUEL-8: on a full-tank start (first pick of this plan),
        // drop pumps in the first ~35% of tank range when a later in-window
        // option exists. Meal/food preference then chooses inside that floor,
        // never pulling the first fill earlier than it.
        let initialRefuel: CLLocationDistance = lastRefuel
        func afterEarlyFloor(_ window: [FuelCandidate]) -> [FuelCandidate] {
            guard recommendedIDs.isEmpty,
                  abs(lastRefuel - initialRefuel) <= 1 else { return window }
            let floor = lastRefuel + range * fuelFirstFillEarlyFloorFactor
            let pastFloor = window.filter { $0.distanceAlongRoute >= floor }
            if !pastFloor.isEmpty { return pastFloor }
            // Comfort may be empty past the floor while the full tank still
            // has a later pump (e.g. 25 mi early + 86 mi just past reserve).
            // Return empty so farthest(comfort) yields to nearest(tank) with
            // the floor still applied — only fall back to early pumps when
            // the whole tank has nothing past the floor (lone-early exception).
            let tankPastFloor = inWindow(range).filter { $0.distanceAlongRoute >= floor }
            return tankPastFloor.isEmpty ? window : []
        }

        // Farthest station within the window. Food is a meal-time preference,
        // not a gate — off-meal we keep the tank-interval gas pick.
        // FUEL-9: spacing is part of the choice, not a filter after it.
        // Only stations at least `minimumSeparation` past the last fill
        // compete for the reserve pick, the meal pick, and the
        // nearest-in-tank fallback.
        func spaced(_ window: [FuelCandidate]) -> [FuelCandidate] {
            window.filter { $0.distanceAlongRoute - lastRefuel >= minimumSeparation }
        }

        /// Stations closer than the spacing, for the forced case only.
        func short(_ window: [FuelCandidate]) -> [FuelCandidate] {
            window.filter { $0.distanceAlongRoute - lastRefuel < minimumSeparation }
        }

        /// Farthest by mile, but anything within `tieBand` of it counts as
        /// a tie and the stable key wins, so a few hundred meters of search
        /// noise cannot swap the stop.
        func farthestStable(_ pool: [FuelCandidate]) -> FuelCandidate? {
            guard let far = pool.map(\.distanceAlongRoute).max() else { return nil }
            return pool.filter { $0.distanceAlongRoute >= far - tieBand }
                .min(by: fuelCandidateKeyOrder)
        }

        /// Nearest by mile, with the same tie band.
        func nearestStable(_ pool: [FuelCandidate]) -> FuelCandidate? {
            guard let near = pool.map(\.distanceAlongRoute).min() else { return nil }
            return pool.filter { $0.distanceAlongRoute <= near + tieBand }
                .min(by: fuelCandidateKeyOrder)
        }

        func farthest(_ limit: CLLocationDistance, preferFood: Bool) -> FuelCandidate? {
            let window = afterEarlyFloor(spaced(inWindow(limit)))
            let withFood = (preferFood && !preferringFoodAt.isEmpty)
                ? window.filter { preferringFoodAt.contains($0.id) }
                : []
            let pool = withFood.isEmpty ? window : withFood
            return farthestStable(pool)
        }

        /// Closest spaced station still inside the tank. Used only when the
        /// reserve window is empty.
        func nearest(_ limit: CLLocationDistance) -> FuelCandidate? {
            nearestStable(afterEarlyFloor(spaced(inWindow(limit))))
        }

        /// Forced case: nothing spaced is inside the tank, so the farthest
        /// short hop is the candidate. It is kept only when it extends reach.
        func farthestShort(_ limit: CLLocationDistance) -> FuelCandidate? {
            farthestStable(afterEarlyFloor(short(inWindow(limit))))
        }

        /// A short hop is worth taking when the destination, or some later
        /// station, sits past the current tank but inside the tank measured
        /// from this stop.
        func extendsReach(_ stop: FuelCandidate) -> Bool {
            let unlockedStart = lastRefuel + range
            let unlockedEnd = stop.distanceAlongRoute + range
            if legEnd > unlockedStart, legEnd <= unlockedEnd {
                return true
            }
            return sorted.contains {
                $0.id != stop.id
                    && $0.distanceAlongRoute > unlockedStart
                    && $0.distanceAlongRoute <= unlockedEnd
            }
        }

        func nextStation(after distance: CLLocationDistance) -> FuelCandidate? {
            sorted.first { $0.distanceAlongRoute > distance }
        }

        func appendGap(from start: CLLocationDistance, to end: CLLocationDistance) {
            guard end - start > range else { return }
            entries.append(.gap(fromMeters: start, toMeters: end, rangeMeters: range))
        }

        // FUEL-8: a dry stretch behind the last committed fill is still on
        // the ride. Select recommended now plans past a gap, so the pump
        // after it becomes a fill and planning resumes beyond it; without
        // this the replan dropped that gap's warning (Codex review, #52).
        // Only hops between known pumps in this pool (and the start) count.
        // A hand-placed fill that is not one of these pumps, or a day that
        // starts at a hotel with this leg's pumps only, is not called dry,
        // and neither is a span with an unsearched sample.
        if lastRefuel > range {
            let samePump: CLLocationDistance = 1_000
            let behind = sorted.map(\.distanceAlongRoute).filter { $0 > 0 && $0 < lastRefuel - samePump }
            let endsOnPump = sorted.contains { abs($0.distanceAlongRoute - lastRefuel) <= samePump }
            let marks = [0] + behind + (endsOnPump ? [lastRefuel] : [])
            for (from, to) in zip(marks, marks.dropFirst()) where to - from > range {
                guard !unsearched.contains(where: { $0 > from + 1 && $0 < to - 1 }) else { continue }
                entries.append(.gap(fromMeters: from, toMeters: to, rangeMeters: range))
            }
        }

        // Keep refueling until the remaining distance fits in the reserve.
        // The nearest station inside the tank is the fallback when that
        // window is empty, including the stretch to the destination.
        while legEnd - lastRefuel > comfortRange {
            steps += 1
            if steps > stepLimit { break }

            let targetDistance = min(lastRefuel + comfortRange, legEnd)
            let preferFoodForMeal: Bool
            if let clock {
                // Riding time plus the allowance of every stop on the plan
                // so far, including the pumps this plan already picked.
                let picked = recommendedIDs.compactMap { id -> RideClock.Stop? in
                    guard let stop = sorted.first(where: { $0.id == id }) else { return nil }
                    return RideClock.Stop(
                        distance: stop.distanceAlongRoute,
                        kind: .fuel(hasFood: preferringFoodAt.contains(id))
                    )
                }
                let planned = clock.adding(picked)
                let eta = planned.minutes(atDistance: targetDistance)
                // #66: skips breakfast and dinner eaten at the hotel, and a
                // meal a food waypoint already covers that day.
                preferFoodForMeal = planned.isMealStopTime(minutes: eta, atDistance: targetDistance)
            } else if let departure, totalTravelTime > 0 {
                let eta = etaAlongRoute(
                    distance: targetDistance,
                    totalDistance: totalDistance,
                    departure: departure,
                    totalTravelTime: totalTravelTime
                )
                preferFoodForMeal = isMealTime(eta, windows: mealWindows, calendar: calendar)
            } else {
                preferFoodForMeal = false
            }

            if preferFoodForMeal {
                // Best first: the planner takes the farthest (stable) pump.
                let window = afterEarlyFloor(spaced(inWindow(comfortRange)))
                let ordered = window.sorted {
                    $0.distanceAlongRoute != $1.distanceAlongRoute
                        ? $0.distanceAlongRoute > $1.distanceAlongRoute
                        : fuelCandidateKeyOrder($0, $1)
                }
                if !ordered.isEmpty {
                    mealWindowCandidateIDs.append(ordered.map(\.id))
                }
            }

            // Reserve first: the farthest station inside 0.85 × tank.
            // When that window is empty, the nearest station still inside
            // the tank, so the rider fuels as soon as possible. A station
            // past the tank is not a stop.
            if let stop = farthest(comfortRange, preferFood: preferFoodForMeal)
                ?? nearest(range)
                ?? farthestShort(range) {
                let hop = stop.distanceAlongRoute - lastRefuel
                if hop < minimumSeparation, !extendsReach(stop) {
                    skippedNear.insert(stop.id)
                    // Nothing else inside the tank. The dry stretch starts
                    // after this last reachable station, not after the
                    // previous fill that made the hop look short.
                    if nearest(range) == nil {
                        // FUEL-7 exception: on the first full-tank pick only,
                        // keep the lone early pump rather than omitting the
                        // only station the rider can reach. Mid-route near
                        // duplicates still name the gap without recommending.
                        let isFirstFullTankPick = recommendedIDs.isEmpty
                            && abs(lastRefuel - initialRefuel) <= 1
                        if isFirstFullTankPick {
                            recommendedIDs.append(stop.id)
                            entries.append(.recommended(stop.id))
                            lastRefuel = stop.distanceAlongRoute
                            lastDetour = finiteDetour(stop)
                            skippedNear.removeAll()
                        }
                        // Gap / past-range resume from the skipped (or kept)
                        // pump, not from the previous fill — otherwise the
                        // skipped pump itself becomes a false past-range row.
                        let anchor = stop.distanceAlongRoute
                        let next = nextStation(after: anchor)
                        if let next, crossesUnsearched(next.distanceAlongRoute) {
                            if isFirstFullTankPick { continue }
                            break
                        }
                        let end = next?.distanceAlongRoute ?? legEnd
                        appendGap(from: anchor, to: end)
                        if let next {
                            entries.append(.pastRange(next.id))
                            lastRefuel = next.distanceAlongRoute
                            lastDetour = finiteDetour(next)
                            skippedNear.removeAll()
                            continue
                        }
                        break
                    }
                    continue
                }
                recommendedIDs.append(stop.id)
                entries.append(.recommended(stop.id))
                lastRefuel = stop.distanceAlongRoute
                lastDetour = finiteDetour(stop)
                skippedNear.removeAll()
                continue
            }

            // The destination is still inside the tank, and no station in
            // the reserve window can shorten the last stretch. Arriving
            // on the reserve is not a dry gap.
            if legEnd - lastRefuel <= range {
                break
            }

            // Nothing within range of the last fill. A sample that never
            // returned is not that stretch: don't resume on the far side
            // and call the hop a fuel stop. Name a real dry stretch and
            // keep the far station on the list as past range, then plan
            // the tanks after it. Recommending it as "Fuel stop N" is how
            // a 100-mile tank showed its first stop at mile 801.
            let next = nextStation(after: lastRefuel)
            if let next, crossesUnsearched(next.distanceAlongRoute) {
                break
            }
            let end = next?.distanceAlongRoute ?? legEnd
            appendGap(from: lastRefuel, to: end)
            if let next {
                entries.append(.pastRange(next.id))
                lastRefuel = next.distanceAlongRoute
                lastDetour = finiteDetour(next)
                skippedNear.removeAll()
                continue
            }
            break
        }

        let hasGap = entries.contains { entry in
            if case .gap = entry { return true }
            return false
        }
        return FuelPlanDraft(
            recommendedIDs: recommendedIDs,
            entries: entries,
            hasGap: hasGap,
            mealWindowCandidateIDs: mealWindowCandidateIDs
        )
    }

    // MARK: - Ride highlights (places of interest)

    /// Finds places of interest along the route and picks a handful worth
    /// stopping at — low-detour sights spread across the ride. Mirrors the
    /// fuel-stop pipeline: search wide, then select with pure logic.
    func refreshHighlights() async {
        highlightGeneration += 1
        let generation = highlightGeneration
        guard !legs.isEmpty else {
            rideHighlights = []
            return
        }

        // Reuse already-loaded sights when the rider is browsing that
        // category. Otherwise sample the whole ride, paced with the fuel
        // search. Half of the old 25-mile walk ran after a throttled gas
        // grid and came back empty, so the section never mounted.
        let searched: [SuggestedStop]
        if selectedCategory == .attraction, !suggestedStops.isEmpty {
            searched = suggestedStops
        } else {
            let found = await searchStops(
                category: .attraction,
                alongLegs: legs,
                sampleDistances: Self.highlightSearchDistances(totalDistance: totalDistanceMeters),
                corridorRadiusMeters: 8_000,
                generation: generation
            )
            // A newer route owns the list. A cancelled, throttled, or failed
            // lookup does not: landmarks on the line still publish. Clearing
            // the list here is what left Oklahoma City → Amarillo with no rows.
            guard generation == highlightGeneration else { return }
            searched = (found.status == .completed && !Task.isCancelled) ? found.stops : []
        }

        guard generation == highlightGeneration else { return }
        let landmarks = Self.landmarkHighlights(
            alongPolylines: suggestionRoutePolylines,
            totalDistance: totalDistanceMeters
        )
        let candidates = searched + landmarks.filter { landmark in
            !searched.contains { candidate in
                candidate.name.compare(landmark.name, options: .caseInsensitive) == .orderedSame
                    || Self.sameCoordinate(candidate.coordinate, landmark.coordinate)
            }
        }

        let picked = keepingAddedHighlights(PlaceDescriptionReader.clearingCrossNamedDescriptions(
            applyingKnownPlaceDescriptions(Self.selectHighlights(
                from: candidates,
                totalDistance: totalDistanceMeters
            ))
        ))
        rideHighlights = picked
        // FUEL-7: highlights can publish after the fuel plan. A sight that
        // was also in the gas pool leaves it, and the plan moves on.
        // Only a pump the new highlights rule out; places the category or
        // name check already rejects must not force a replan every refresh.
        if gasStations.contains(where: { $0.mayBeFuelPump && !FuelPumpCheck.isFuelPump($0, highlights: picked) }) {
            applyFuelCandidatePool()
        }
        guard generation == highlightGeneration else { return }
        let enriched = PlaceDescriptionReader.clearingCrossNamedDescriptions(
            await attachingPlaceDescriptions(picked)
        )
        // A rejected description blanks that card's text. It must not drop
        // the row, and a failed fetch must not replace the list with a
        // shorter one. Cancellation leaves the picks already published.
        guard generation == highlightGeneration, !Task.isCancelled else { return }
        guard enriched.count == picked.count else { return }
        rideHighlights = enriched
    }

    /// Copies Apple Maps prose onto scenic and sights stops before the row
    /// is shown. When that prose is missing or only engagement stats, a
    /// landmark with a known sentence (Cadillac Ranch) still gets it.
    /// Every other place with no prose stays nil.
    private func applyingKnownPlaceDescriptions(_ stops: [SuggestedStop]) -> [SuggestedStop] {
        stops.map { stop in
            guard stop.category.showsPlaceDescription, stop.placeDescription == nil else { return stop }
            if let text = PlaceDescriptionReader.appleMapsText(from: stop.mapItem) {
                return stop.withPlaceDescription(text)
            }
            if let known = PlaceDescriptionReader.knownPlaceDescription(name: stop.name) {
                return stop.withPlaceDescription(known)
            }
            return stop
        }
    }

    /// Cadillac Ranch sits just south of I-40 west of Amarillo. A dozen
    /// highlight samples on a coast-to-coast ride miss it unless one lands
    /// nearby. When the published line passes within the approach, the ranch
    /// is a candidate and already carries its description. A projection on
    /// the Amarillo endpoint is kept; `selectHighlights` parks it inside the
    /// end window. The stored sentence is applied here and is not fetched.
    nonisolated static func landmarkHighlights(
        alongPolylines polylines: [[CLLocationCoordinate2D]],
        totalDistance: CLLocationDistance,
        corridorMeters: CLLocationDistance = cadillacRanchApproachMeters
    ) -> [SuggestedStop] {
        guard totalDistance > 0, polylinesAreMeasurable(polylines) else { return [] }
        let coordinate = PlaceDescriptionReader.cadillacRanchCoordinate
        let detour = RouteGeometry.distanceFromRoute(of: coordinate, alongPolylines: polylines)
        guard detour.isFinite, detour <= corridorMeters else { return [] }
        let along = RouteGeometry.distanceAlongRoute(of: coordinate, alongPolylines: polylines)
        guard along > 1 else { return [] }
        let stop = SuggestedStop(
            name: "Cadillac Ranch",
            coordinate: coordinate,
            category: .attraction,
            distanceAlongRoute: along,
            detourMeters: detour
        )
        return [stop.withPlaceDescription(PlaceDescriptionReader.cadillacRanchDescription)]
    }

    /// Fills in a place's own page description when Apple Maps had no prose.
    /// Queries are sendable copies; the map item stays on the main actor.
    /// Every input stop is returned. A page that fails the place match, or
    /// that is only review-site filler, stores nil on that stop and leaves
    /// the row in the list.
    private func attachingPlaceDescriptions(_ stops: [SuggestedStop]) async -> [SuggestedStop] {
        let queries = stops.compactMap { stop -> PlaceDescriptionQuery? in
            guard stop.category.showsPlaceDescription, stop.placeDescription == nil else { return nil }
            let query = stop.placeDescriptionQuery()
            guard let url = query.websiteURL, PlaceDescriptionReader.isPlaceWebsite(url) else { return nil }
            return query
        }
        guard !queries.isEmpty else { return stops }
        let found = await PlaceDescriptionLoader.resolve(queries)
        guard !found.isEmpty else { return stops }
        return stops.map { stop in
            guard let text = found[stop.id] else { return stop }
            return stop.withPlaceDescription(text)
        }
    }

    /// Whether a stop is one of the auto-recommended ride highlights. A
    /// separate Sights search returns the same place under a new id, so the
    /// coordinate or the place name also counts.
    /// Highlights the rider added. A replan re-picks the list from a new
    /// search; these stay listed (with "Added") while they are on the ride.
    var addedHighlightStops: [SuggestedStop] = []

    /// True when this highlight is already a stop on the ride (same place,
    /// or the same name within a few hundred meters).
    func isHighlightAdded(_ stop: SuggestedStop) -> Bool {
        Self.highlight(stop, isAmong: waypoints.dropFirst().map { ($0.name, $0.coordinate) })
    }

    nonisolated static func highlight(
        _ stop: SuggestedStop,
        isAmong stops: [(name: String, coordinate: CLLocationCoordinate2D)]
    ) -> Bool {
        let here = CLLocation(latitude: stop.latitude, longitude: stop.longitude)
        return stops.contains { waypoint in
            if sameCoordinate(waypoint.coordinate, stop.coordinate) { return true }
            let there = CLLocation(latitude: waypoint.coordinate.latitude, longitude: waypoint.coordinate.longitude)
            return here.distance(from: there) < 300
                && PlaceDescriptionReader.placeNamesMatch(waypoint.name, stop.name)
        }
    }

    /// The new picks plus any added highlight the new search dropped,
    /// re-measured on the current line and kept in ride order.
    private func keepingAddedHighlights(_ picked: [SuggestedStop]) -> [SuggestedStop] {
        addedHighlightStops.removeAll { !isHighlightAdded($0) }
        let missing = addedHighlightStops.filter { added in
            !picked.contains { Self.sameCoordinate($0.coordinate, added.coordinate)
                || PlaceDescriptionReader.placeNamesMatch($0.name, added.name) }
        }
        guard !missing.isEmpty else { return picked }
        let polylines = suggestionRoutePolylines
        let remeasured = missing.map { stop -> SuggestedStop in
            var copy = stop
            copy.distanceAlongRoute = RouteGeometry.distanceAlongRoute(of: stop.coordinate, alongPolylines: polylines)
            copy.detourMeters = RouteGeometry.distanceFromRoute(of: stop.coordinate, alongPolylines: polylines)
            return copy
        }
        return (picked + remeasured).sorted { $0.distanceAlongRoute < $1.distanceAlongRoute }
    }

    func isRideHighlight(_ stop: SuggestedStop) -> Bool {
        guard !rideHighlights.isEmpty else { return false }
        let key = Self.coordinateKey(stop.coordinate)
        return rideHighlights.contains { highlight in
            if highlight.id == stop.id { return true }
            // A pump or a diner next door to a sight is not that sight.
            guard highlight.category == stop.category else { return false }
            return Self.coordinateKey(highlight.coordinate) == key
                || PlaceDescriptionReader.placeNamesMatch(highlight.name, stop.name)
        }
    }

    /// Pure selection of ride highlights from the places of interest found
    /// near the route. A sight farther than the search corridor is dropped,
    /// as are ones essentially at the start or destination. The rest are
    /// taken smallest-detour-first, keeping stops at least
    /// `minSeparationMeters` apart so the picks spread across the ride.
    /// Returned in ride order. The section header is the highlight list;
    /// an empty pick (a throttled search, or nothing inside the corridor)
    /// leaves the section off the sheet.
    nonisolated static func selectHighlights(
        from candidates: [SuggestedStop],
        totalDistance: CLLocationDistance,
        maxCount: Int = 4,
        maxDetourMeters: CLLocationDistance = 8_000,
        minSeparationMeters: CLLocationDistance = 15_000
    ) -> [SuggestedStop] {
        guard maxCount > 0, totalDistance > 0 else { return [] }

        // Ignore sights basically at the origin or destination. Cadillac
        // Ranch is the exception: a ride that ends in Amarillo leaves it
        // just past the city, and the row is parked inside this window
        // instead of being dropped. Other sights keep the 8 km cap.
        let endMargin = min(5_000, totalDistance * 0.05)
        // The parked ranch's mile mark is a stand-in, not where it is. It
        // does not crowd out a real sight near the end (Slug Bug Ranch, a
        // few miles before Amarillo), and a real sight does not crowd it out.
        var parkedIDs = Set<UUID>()
        let eligible = candidates.compactMap { stop -> SuggestedStop? in
            let ranch = PlaceDescriptionReader.placeNamesMatch(stop.name, "Cadillac Ranch")
            let detourLimit = ranch
                ? max(maxDetourMeters, cadillacRanchApproachMeters)
                : maxDetourMeters
            guard stop.detourMeters <= detourLimit else { return nil }
            var along = stop.distanceAlongRoute
            if ranch, along >= totalDistance - endMargin {
                let parked = totalDistance - endMargin - 1
                guard parked > endMargin else { return nil }
                along = parked
                parkedIDs.insert(stop.id)
            }
            guard along > endMargin, along < totalDistance - endMargin else { return nil }
            if along == stop.distanceAlongRoute { return stop }
            return stop.withDistanceAlongRoute(along)
        }

        var chosen: [SuggestedStop] = []
        // The parked ranch takes its slot first: its detour is the long
        // way round past Amarillo, so smallest-detour-first would always
        // fill the cap before it once a real search answers.
        let ordered = eligible.sorted { lhs, rhs in
            let lParked = parkedIDs.contains(lhs.id)
            let rParked = parkedIDs.contains(rhs.id)
            if lParked != rParked { return lParked }
            return lhs.detourMeters < rhs.detourMeters
        }
        for stop in ordered {
            guard chosen.count < maxCount else { break }
            let farEnough = chosen.allSatisfy {
                parkedIDs.contains($0.id) || parkedIDs.contains(stop.id)
                    || abs($0.distanceAlongRoute - stop.distanceAlongRoute) >= minSeparationMeters
            }
            if farEnough {
                chosen.append(stop)
            }
        }

        return chosen.sorted { $0.distanceAlongRoute < $1.distanceAlongRoute }
    }

    // MARK: - Suggestions

    /// Meters from the ride start for one suggestion row. This is the cached
    /// measurement. Projecting here walked the whole polyline once per row.
    func distanceFromStart(of stop: SuggestedStop) -> CLLocationDistance {
        cachedDistance(for: stop)
    }

    /// Cached mile mark for the current corridor. A stale generation, or an
    /// id the current measurement did not include, uses the same projection
    /// as `distanceFromStart(of:alongPolylines:)`.
    private func cachedDistance(for stop: SuggestedStop) -> CLLocationDistance {
        let cache = distanceAlongRouteCache
        if cache.generation == routeGeometryGeneration, let distance = cache.distances[stop.id] {
            return distance
        }
        // A view body reads this once per row, per sort comparison, and per
        // fuel anchor. Rebuilding the geodesic measurement of a long line on
        // each miss pinned the main thread while stops were calculating, and
        // the device watchdog killed the app. Reuse the measurement already
        // taken for this line; a long line that is still being measured off
        // the main actor uses the stop's stored mile until the cache publishes.
        if measuredRouteGeneration == routeGeometryGeneration, let cachedMeasuredRoute {
            return Self.projectedDistance(
                latitude: stop.coordinate.latitude,
                longitude: stop.coordinate.longitude,
                known: stop.distanceAlongRoute,
                on: cachedMeasuredRoute
            )
        }
        let points = suggestionRoutePolylines.reduce(0) { $0 + $1.count }
        if points > Self.inlineMeasureMaxPoints {
            return stop.distanceAlongRoute
        }
        return Self.distanceFromStart(of: stop, alongPolylines: suggestionRoutePolylines)
    }

    /// Longest line `cachedDistance` will measure on the caller after a miss.
    /// Matches the inline limit in `rebuildDistanceCache`.
    nonisolated static let inlineMeasureMaxPoints = 2_000

    /// Drops mile marks measured on a previous line. The next publish is the
    /// only value `distanceFromStart` will trust for the new generation.
    private func noteRouteGeometryChanged() {
        routeGeometryGeneration &+= 1
        cachedMeasuredRoute = nil
        measuredRouteGeneration = -1
        distanceAlongRouteCache = DistanceAlongRouteCache(generation: -1, distances: [:])
    }

    /// One assignment: the generation and every id measured on that corridor.
    private func publishDistanceCache(
        generation: Int,
        distances: [UUID: CLLocationDistance]
    ) {
        guard generation == routeGeometryGeneration else { return }
        distanceAlongRouteCache = DistanceAlongRouteCache(
            generation: generation,
            distances: distances
        )
        publishFuelPlanSnapshot()
    }

    /// Measures every current station and waypoint once.
    /// A short route stays on the caller so a unit test can read mile marks
    /// immediately. A long polyline is projected off the main actor, then
    /// published once — `DispatchQueue.sync` here blocked the tap for seconds.
    /// The vertices are copied before that work so the measurement cannot
    /// observe a later edit of the caller's storage.
    private func rebuildDistanceCache() {
        guard !suppressDistanceRebuild else { return }
        let queries = distanceQueries()
        let polylines = Self.snapshotPolylines(suggestionRoutePolylines)
        let generation = routeGeometryGeneration
        let points = polylines.reduce(0) { $0 + $1.count }
        if points <= Self.inlineMeasureMaxPoints, queries.count <= 400 {
            distanceRebuildToken &+= 1
            let distances = Self.projectDistances(
                queries: queries,
                on: measuredRoute(for: polylines)
            )
            publishDistanceCache(generation: generation, distances: distances)
            return
        }
        distanceRebuildToken &+= 1
        let token = distanceRebuildToken
        Task { @MainActor in
            guard token == self.distanceRebuildToken,
                  !self.suppressDistanceRebuild,
                  generation == self.routeGeometryGeneration else { return }
            let route = await Self.measureRouteAsync(polylines)
            let distances = await Self.projectDistancesOffMain(queries: queries, on: route)
            guard token == self.distanceRebuildToken,
                  !self.suppressDistanceRebuild,
                  generation == self.routeGeometryGeneration else { return }
            self.publishDistanceCache(generation: generation, distances: distances)
        }
    }

    /// Same measurement as `rebuildDistanceCache`, awaited so the main actor
    /// can draw the fuel spinner while a long polyline is projected.
    private func rebuildDistanceCacheOffMain() async {
        let queries = distanceQueries()
        let polylines = Self.snapshotPolylines(suggestionRoutePolylines)
        let generation = routeGeometryGeneration
        let route = await measuredRouteOffMain(for: polylines)
        guard generation == routeGeometryGeneration else { return }
        let distances = await Self.projectDistancesOffMain(queries: queries, on: route)
        publishDistanceCache(generation: generation, distances: distances)
    }

    private func distanceQueries() -> [AlongRouteQuery] {
        var queries: [AlongRouteQuery] = []
        var seen = Set<UUID>()
        func append(id: UUID, coordinate: CLLocationCoordinate2D, known: CLLocationDistance) {
            guard seen.insert(id).inserted else { return }
            queries.append(AlongRouteQuery(
                id: id,
                latitude: coordinate.latitude,
                longitude: coordinate.longitude,
                known: known
            ))
        }
        for stop in gasStations {
            append(id: stop.id, coordinate: stop.coordinate, known: stop.distanceAlongRoute)
        }
        for stop in travelSideGasStations {
            append(id: stop.id, coordinate: stop.coordinate, known: stop.distanceAlongRoute)
        }
        for stop in fuelStops {
            append(id: stop.id, coordinate: stop.coordinate, known: stop.distanceAlongRoute)
        }
        for entry in fuelPlanEntries {
            switch entry {
            case .recommended(let stop), .pastRange(let stop):
                append(id: stop.id, coordinate: stop.coordinate, known: stop.distanceAlongRoute)
            case .gap:
                break
            }
        }
        for stop in suggestedStops {
            append(id: stop.id, coordinate: stop.coordinate, known: stop.distanceAlongRoute)
        }
        for stop in rideHighlights {
            append(id: stop.id, coordinate: stop.coordinate, known: stop.distanceAlongRoute)
        }
        for stop in bufferedGasStops {
            append(id: stop.id, coordinate: stop.coordinate, known: stop.distanceAlongRoute)
        }
        for waypoint in waypoints {
            append(id: waypoint.id, coordinate: waypoint.coordinate, known: 0)
        }
        return queries
    }

    /// The polyline is measured once per route change. Later station edits
    /// only project onto that measurement.
    private func measuredRoute(
        for polylines: [[CLLocationCoordinate2D]]
    ) -> RouteGeometry.MeasuredRoute? {
        guard polylines.contains(where: { $0.count > 1 }) else {
            cachedMeasuredRoute = nil
            measuredRouteGeneration = routeGeometryGeneration
            return nil
        }
        if measuredRouteGeneration == routeGeometryGeneration, let cachedMeasuredRoute {
            return cachedMeasuredRoute
        }
        let route = Self.measureRouteOffMain(polylines)
        cachedMeasuredRoute = route
        measuredRouteGeneration = routeGeometryGeneration
        return route
    }

    /// Cache hit stays on the caller. A miss measures off the main actor
    /// and suspends, so the sheet can draw while the polyline is walked.
    private func measuredRouteOffMain(
        for polylines: [[CLLocationCoordinate2D]]
    ) async -> RouteGeometry.MeasuredRoute? {
        guard polylines.contains(where: { $0.count > 1 }) else {
            cachedMeasuredRoute = nil
            measuredRouteGeneration = routeGeometryGeneration
            return nil
        }
        if measuredRouteGeneration == routeGeometryGeneration, let cachedMeasuredRoute {
            return cachedMeasuredRoute
        }
        let generation = routeGeometryGeneration
        let route = await Self.measureRouteAsync(polylines)
        guard generation == routeGeometryGeneration else { return nil }
        cachedMeasuredRoute = route
        measuredRouteGeneration = generation
        return route
    }

    /// Copies each vertex into storage this measurement alone owns. An array
    /// copy still shares its buffer until the next mutation, and a background
    /// scan must not read that buffer while the route changes.
    private nonisolated static func snapshotPolylines(
        _ polylines: [[CLLocationCoordinate2D]]
    ) -> [[CLLocationCoordinate2D]] {
        polylines.map { coords in
            var copy: [CLLocationCoordinate2D] = []
            copy.reserveCapacity(coords.count)
            for coordinate in coords {
                copy.append(CLLocationCoordinate2D(
                    latitude: coordinate.latitude,
                    longitude: coordinate.longitude
                ))
            }
            return copy
        }
    }

    private nonisolated static func measureRouteAsync(
        _ polylines: [[CLLocationCoordinate2D]]
    ) async -> RouteGeometry.MeasuredRoute {
        await Task.detached(priority: .userInitiated) {
            RouteGeometry.MeasuredRoute(polylines: polylines)
        }.value
    }

    /// Vertex distances for one polyline. Not main-actor isolated.
    private nonisolated static func measureRouteOffMain(
        _ polylines: [[CLLocationCoordinate2D]]
    ) -> RouteGeometry.MeasuredRoute {
        DispatchQueue.global(qos: .userInitiated).sync { @Sendable in
            RouteGeometry.MeasuredRoute(polylines: polylines)
        }
    }

    /// One projection per id against a route that was already measured.
    /// A missing route keeps the distance stored on the stop.
    private nonisolated static func projectDistances(
        queries: [AlongRouteQuery],
        on route: RouteGeometry.MeasuredRoute?
    ) -> [UUID: CLLocationDistance] {
        guard !queries.isEmpty, route != nil else {
            return knownDistances(queries)
        }
        return DispatchQueue.global(qos: .userInitiated).sync { @Sendable in
            Self.projectedDistances(queries: queries, on: route)
        }
    }

    /// Projection that suspends the main actor instead of blocking it.
    private nonisolated static func projectDistancesOffMain(
        queries: [AlongRouteQuery],
        on route: RouteGeometry.MeasuredRoute?
    ) async -> [UUID: CLLocationDistance] {
        guard !queries.isEmpty, route != nil else {
            return knownDistances(queries)
        }
        return await Task.detached(priority: .userInitiated) {
            Self.projectedDistances(queries: queries, on: route)
        }.value
    }

    private nonisolated static func knownDistances(
        _ queries: [AlongRouteQuery]
    ) -> [UUID: CLLocationDistance] {
        var known: [UUID: CLLocationDistance] = [:]
        for query in queries {
            known[query.id] = query.known
        }
        return known
    }

    private nonisolated static func projectedDistances(
        queries: [AlongRouteQuery],
        on route: RouteGeometry.MeasuredRoute?
    ) -> [UUID: CLLocationDistance] {
        guard let route else { return knownDistances(queries) }
        var measured: [UUID: CLLocationDistance] = [:]
        measured.reserveCapacity(queries.count)
        for query in queries {
            measured[query.id] = projectedDistance(
                latitude: query.latitude,
                longitude: query.longitude,
                known: query.known,
                on: route
            )
        }
        return measured
    }

    nonisolated static func distanceFromStart(
        of stop: SuggestedStop,
        alongPolylines polylines: [[CLLocationCoordinate2D]]
    ) -> CLLocationDistance {
        guard polylinesAreMeasurable(polylines) else { return stop.distanceAlongRoute }
        let route = RouteGeometry.MeasuredRoute(polylines: snapshotPolylines(polylines))
        return projectedDistance(
            latitude: stop.coordinate.latitude,
            longitude: stop.coordinate.longitude,
            known: stop.distanceAlongRoute,
            on: route
        )
    }

    /// Copies each suggested stop with its projected distance from the
    /// start and returns them in ride order. Ids stay put. An
    /// unmeasurable route leaves the stored distances alone.
    nonisolated static func projectingDistancesFromStart(
        _ stops: [SuggestedStop],
        alongPolylines polylines: [[CLLocationCoordinate2D]]
    ) -> [SuggestedStop] {
        guard polylinesAreMeasurable(polylines) else { return stops }
        let route = RouteGeometry.MeasuredRoute(polylines: snapshotPolylines(polylines))
        return stops.map { stop in
            stop.withDistanceAlongRoute(
                projectedDistance(
                    latitude: stop.coordinate.latitude,
                    longitude: stop.coordinate.longitude,
                    known: stop.distanceAlongRoute,
                    on: route
                )
            )
        }
        .sorted { $0.distanceAlongRoute < $1.distanceAlongRoute }
    }

    nonisolated private static func polylinesAreMeasurable(
        _ polylines: [[CLLocationCoordinate2D]]
    ) -> Bool {
        polylines.contains { RouteGeometry.length(of: $0) > 1 }
    }

    func refreshSuggestions() async {
        guard !legs.isEmpty else { return }
        suggestionGeneration += 1
        let generation = suggestionGeneration
        if selectedCategory == .gas {
            await refreshGasCategorySuggestions(generation: generation)
            return
        }
        isLoadingSuggestions = true
        defer {
            if generation == suggestionGeneration {
                isLoadingSuggestions = false
            }
        }
        let found = await searchStops(
            category: selectedCategory,
            alongLegs: legs
        )
        // A throttle or a cancel must not replace the list with [] and read
        // as "no stops". Only a completed search publishes.
        guard generation == suggestionGeneration, !Task.isCancelled, found.status == .completed else { return }
        let projected = Self.projectingDistancesFromStart(
            found.stops,
            alongPolylines: suggestionRoutePolylines
        )
        let published = applyingKnownPlaceDescriptions(projected)
        suggestedStops = published
        // The corridor search is done. Page descriptions fill in afterwards
        // and must not keep the "searching" row on screen.
        if generation == suggestionGeneration {
            isLoadingSuggestions = false
        }
        let enriched = await attachingPlaceDescriptions(published)
        guard generation == suggestionGeneration, !Task.isCancelled else { return }
        suggestedStops = enriched
    }

    /// Suggested Gas rows come from the same tank-interval corridor as the
    /// fuel recommendations (`fuelSearchDistances` + `fuelSearchCorridorMeters`),
    /// not a second search that MapKit throttles down to the origin. Mile
    /// marks are the projection onto the published line.
    private func refreshGasCategorySuggestions(generation: Int) async {
        var stations = gasStations.filter { $0.category == .gas }
        if stations.isEmpty {
            isLoadingSuggestions = true
            defer {
                if generation == suggestionGeneration {
                    isLoadingSuggestions = false
                }
            }
            let found = await searchStops(
                category: .gas,
                alongLegs: legs,
                sampleDistances: Self.fuelSearchDistances(
                    totalDistance: totalDistanceMeters,
                    range: fuelRangeMeters
                ),
                corridorRadiusMeters: Self.fuelSearchCorridorMeters,
                generation: generation
            )
            guard generation == suggestionGeneration, !Task.isCancelled, found.status == .completed else { return }
            gasStations = found.stops
            stations = found.stops
            showFuelCorridorInSuggestedGasList(stations)
            applyFuelCandidatePool()
            return
        }
        guard generation == suggestionGeneration, !Task.isCancelled else { return }
        showFuelCorridorInSuggestedGasList(stations)
    }

    /// Copies the fuel-corridor stations onto the suggestion list with mile
    /// marks measured along the route. A stored 0 does not stay "~0 mi".
    func showFuelCorridorInSuggestedGasList(_ stations: [SuggestedStop]? = nil) {
        let pool = stations ?? gasStations.filter { $0.category == .gas }
        suggestedStops = Self.projectingDistancesFromStart(
            pool,
            alongPolylines: suggestionRoutePolylines
        )
    }

    func selectCategory(_ category: StopCategory) {
        selectedCategory = category
        // The in-flight plan already refreshes suggestions when it finishes.
        // A second search here races MKLocalSearch and can come back empty.
        guard !isCalculating, !isSearchingGas else { return }
        suggestionTask?.cancel()
        suggestionTask = Task { await refreshSuggestions() }
    }

    // MARK: - Sharing

    /// True once there's a complete ride (start + destination) worth sharing.
    var canShareRoute: Bool {
        waypoints.count >= 2
    }

    /// A serializable snapshot of the current ride — waypoints plus the
    /// suggested stops currently on screen — for sharing with other riders.
    var sharedRoute: SharedRoute {
        SharedRoute(waypoints: riderWaypoints, suggestedStops: suggestedStops)
    }

    /// Stops the rider put on the ride. The road-pick via is not one of them,
    /// so a saved or shared ride does not bring it back as a stop.
    var riderWaypoints: [Waypoint] {
        guard roadPickEnabled else { return waypoints }
        return waypoints.filter { !$0.isRoadPickVia }
    }

    /// Loads a ride received from another rider via a `perfectrouter://` link,
    /// or a `.gpx` file (Files / Open In). Replaces the current waypoints.
    /// Deep-link imports preserve the sender's suggested stops; GPX imports
    /// map `<wpt>` into plan waypoints and recalculate suggestions.
    /// Returns `false` if the URL isn't a valid shared route or GPX.
    @discardableResult
    func importRoute(from url: URL) -> Bool {
        if let shared = SharedRoute(url: url) {
            return applyImportedRoute(
                waypoints: shared.waypoints,
                suggestedStops: shared.suggestedStops,
                category: shared.suggestionCategory
            )
        }
        return importGPX(from: url)
    }

    /// Writes the current plan to a temporary `.gpx` for the share sheet.
    /// Includes a `<trk>` when route legs already have a polyline; otherwise
    /// waypoints-only. Returns `nil` when the plan isn't shareable.
    func makeGPXFileURL(date: Date = Date()) -> URL? {
        guard canShareRoute else { return nil }
        let track = legs.flatMap { RouteGeometry.coordinates(of: $0.polyline) }
        let data = GPXCodec.encode(
            waypoints: riderWaypoints,
            trackCoordinates: track,
            name: defaultRouteName,
            date: date
        )
        let filename = GPXCodec.suggestedFilename(date: date)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Loads plan waypoints from a GPX file URL (security-scoped when needed).
    @discardableResult
    func importGPX(from url: URL) -> Bool {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        guard let data = try? Data(contentsOf: url) else { return false }
        return importGPX(data: data)
    }

    /// Loads plan waypoints from GPX bytes. Used by file import and unit tests.
    @discardableResult
    func importGPX(data: Data) -> Bool {
        importNotice = nil
        guard let document = try? GPXCodec.decode(data) else { return false }
        let applied = applyImportedRoute(waypoints: document.waypoints, suggestedStops: [], category: nil)
        if applied, document.wasTrimmed {
            importNotice = Self.gpxTrimmedNotice(kept: document.waypoints.count,
                                                 of: document.originalWaypointCount)
        }
        return applied
    }

    /// Shown once after an import that kept fewer stops than the file had.
    /// The view clears it when the rider dismisses the alert.
    var importNotice: String?

    nonisolated static func gpxTrimmedNotice(kept: Int, of total: Int) -> String {
        "This file has \(total) stops. PerfectRouter kept \(kept), including your start and destination, spaced evenly along the ride."
    }

    /// Shared apply path for deep-link and GPX imports.
    @discardableResult
    private func applyImportedRoute(
        waypoints imported: [Waypoint],
        suggestedStops importedSuggestions: [SuggestedStop],
        category: StopCategory?
    ) -> Bool {
        // Drop any malformed (invalid / NaN) coordinates; a ride still needs a
        // start and a destination to be routable.
        let importedWaypoints = imported.filter { $0.coordinate.isValidLocation }
        guard importedWaypoints.count >= 2 else { return false }
        waypoints = importedWaypoints
        let importedStops = importedSuggestions.filter { $0.coordinate.isValidLocation }
        if let category {
            selectedCategory = category
        }
        let preserveImportedSuggestions = !importedStops.isEmpty
        scheduleRecalculation(refreshingSuggestions: !preserveImportedSuggestions)
        if preserveImportedSuggestions {
            let planned = routeTask
            let calcGen = calculatingGeneration
            Task { @MainActor in
                await planned?.value
                guard calcGen == calculatingGeneration, !Task.isCancelled else { return }
                self.suggestedStops = importedStops
            }
        }
        return true
    }

    // MARK: - Saved routes

    /// A default name for the current ride, derived from its start and end.
    var defaultRouteName: String {
        guard waypoints.count >= 2,
              let start = waypoints.first?.name,
              let end = waypoints.last?.name else {
            return "My Route"
        }
        return "\(start) → \(end)"
    }

    /// Saves the current ride under `name` (falling back to a start→end name)
    /// so the rider can reload it later. Persists immediately.
    func saveCurrentRoute(name: String) {
        guard canShareRoute else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = SavedRoute(
            name: trimmed.isEmpty ? defaultRouteName : trimmed,
            savedAt: Date(),
            route: sharedRoute
        )
        savedRoutes.insert(saved, at: 0)
        savedRouteStore.save(savedRoutes)
    }

    /// Records the current ride in the history log when the rider hands off to
    /// navigation, then captures an offline route snapshot in the background.
    func logCurrentRide() {
        guard waypoints.count >= 2, !legs.isEmpty else { return }
        let entry = RideLogEntry(
            name: defaultRouteName,
            date: Date(),
            distanceMeters: totalDistanceMeters,
            durationSeconds: totalExpectedTravelTime,
            stopCount: waypoints.count
        )
        rideLogStore.append(entry)

        // The rider is leaving now, which may not be the planned departure.
        // Re-time the rain alert from the forecast already in hand.
        if rainProfile != nil {
            Task { await scheduleRainAheadAlert(departure: Date()) }
        }

        let legsToCapture = legs
        let entryID = entry.id
        let store = rideLogStore
        Task {
            if let filename = await RouteSnapshotter.captureSnapshot(legs: legsToCapture) {
                store.updateSnapshot(id: entryID, filename: filename)
            }
        }
    }

    /// Loads a previously saved ride, replacing the current waypoints. Its
    /// suggested stops are restored as-is; if none were saved, fresh ones are
    /// generated. Mirrors `importRoute(from:)`.
    func loadSavedRoute(_ saved: SavedRoute) {
        let loadedWaypoints = saved.route.waypoints.filter { $0.coordinate.isValidLocation }
        guard loadedWaypoints.count >= 2 else { return }
        waypoints = loadedWaypoints
        let savedStops = saved.route.suggestedStops.filter { $0.coordinate.isValidLocation }
        if let category = saved.route.suggestionCategory {
            selectedCategory = category
        }
        let preserveSavedSuggestions = !savedStops.isEmpty
        scheduleRecalculation(refreshingSuggestions: !preserveSavedSuggestions)
        if preserveSavedSuggestions {
            let planned = routeTask
            let calcGen = calculatingGeneration
            Task { @MainActor in
                await planned?.value
                guard calcGen == calculatingGeneration, !Task.isCancelled else { return }
                suggestedStops = savedStops
            }
        }
    }

    func deleteSavedRoutes(at offsets: IndexSet) {
        savedRoutes.remove(atOffsets: offsets)
        savedRouteStore.save(savedRoutes)
    }

    // MARK: - Ride assistant

    /// Snapshot of the current ride and light history for Ask PerfectRouter.
    /// Stop names and mileages only — coordinates stay on-device.
    func rideContext() -> RideContext {
        let recent = rideLogStore.load().prefix(8).map(\.name)
        return RideContext(
            waypoints: waypoints.map(\.name),
            distanceMiles: legs.isEmpty ? nil : totalDistanceMeters / AppSettings.metersPerMile,
            durationSeconds: legs.isEmpty ? nil : totalExpectedTravelTime,
            isCalculating: isCalculating,
            isSearchingGas: isSearchingGas,
            fuelRangeMiles: fuelRangeMeters / AppSettings.metersPerMile,
            recommendedFuelStops: fuelStops.map {
                RideContext.Stop(
                    name: $0.name,
                    milesFromStart: $0.distanceAlongRoute / AppSettings.metersPerMile,
                    category: StopCategory.gas.rawValue
                )
            },
            hasFuelGap: hasFuelGap,
            rainWarning: rainWarning,
            isCheckingWeather: isCheckingWeather,
            selectedCategory: selectedCategory.rawValue,
            suggestedStops: suggestedStops.prefix(8).map {
                RideContext.Stop(
                    name: $0.name,
                    milesFromStart: $0.distanceAlongRoute / AppSettings.metersPerMile,
                    category: $0.category.rawValue
                )
            },
            gasStationCount: gasStations.count,
            savedRouteNames: savedRoutes.map(\.name),
            recentRideNames: Array(recent),
            errorMessage: errorMessage,
            routeStyle: routeStyle.rawValue,
            usesMetric: AppSettings.usesMetricUnits
        )
    }

    // MARK: - Rider groups

    /// Creates a new, empty rider group with the given name (falling back to a
    /// default) and persists it. Returns the created group.
    @discardableResult
    func createRiderGroup(name: String) -> RiderGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = RiderGroup(name: trimmed.isEmpty ? "New Group" : trimmed)
        riderGroups.append(group)
        riderGroupStore.save(riderGroups)
        return group
    }

    func deleteRiderGroups(at offsets: IndexSet) {
        riderGroups.remove(atOffsets: offsets)
        riderGroupStore.save(riderGroups)
    }

    /// Renames the group with the given id, ignoring blank names.
    func renameRiderGroup(id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = riderGroups.firstIndex(where: { $0.id == id }) else { return }
        riderGroups[index].name = trimmed
        riderGroupStore.save(riderGroups)
    }

    /// Adds a rider to the group with the given id, skipping exact duplicate
    /// phone numbers so the same person isn't messaged twice.
    func addRider(_ rider: Rider, toGroup id: UUID) {
        guard let index = riderGroups.firstIndex(where: { $0.id == id }) else { return }
        let normalized = rider.phoneNumber.filter(\.isNumber)
        let alreadyPresent = riderGroups[index].riders.contains {
            $0.phoneNumber.filter(\.isNumber) == normalized
        }
        guard !alreadyPresent else { return }
        riderGroups[index].riders.append(rider)
        riderGroupStore.save(riderGroups)
    }

    func removeRiders(at offsets: IndexSet, fromGroup id: UUID) {
        guard let index = riderGroups.firstIndex(where: { $0.id == id }) else { return }
        riderGroups[index].riders.remove(atOffsets: offsets)
        riderGroupStore.save(riderGroups)
    }

    /// The current state of a group by id (groups can be edited while a detail
    /// view is open), or `nil` if it has since been deleted.
    func riderGroup(id: UUID) -> RiderGroup? {
        riderGroups.first { $0.id == id }
    }

    /// The body for a Messages invite: the route summary plus the deep link.
    func rideInviteMessage() -> String {
        let route = sharedRoute
        guard let url = route.shareURL else { return route.shareMessage }
        return "\(route.shareMessage)\n\(url.absoluteString)"
    }

    // MARK: - Search (for adding waypoints by name)

    func searchPlaces(query: String, near region: MKCoordinateRegion) async -> [MKMapItem] {
        if let placeSearchOverride {
            return await placeSearchOverride.searchPlaces(query: query, near: region)
        }
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.region = region
        let response = try? await MKLocalSearch(request: request).start()
        return response?.mapItems ?? []
    }

    // MARK: - Time zones along the route (#67)

    /// Looks up a coordinate's time zone. Reverse geocoding by default; unit
    /// tests replace it. Nil: unknown, so that point uses the phone's zone.
    @ObservationIgnored var timeZoneLookup: @MainActor (CLLocationCoordinate2D) async -> TimeZone? = { coordinate in
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        return try? await CLGeocoder().reverseGeocodeLocation(location).first?.timeZone
    }

    /// Waypoint zones by coordinate key. A stored nil means the lookup ran
    /// and found nothing, so it is not repeated.
    @ObservationIgnored private var waypointZoneCache: [String: TimeZone?] = [:]
    @ObservationIgnored private var waypointZoneLookupTask: Task<Void, Never>?

    /// The zone found for a waypoint's coordinate, if any.
    func cachedTimeZone(for coordinate: CLLocationCoordinate2D) -> TimeZone? {
        waypointZoneCache[Self.coordinateKey(coordinate)] ?? nil
    }

    /// Time zones along the planned line: each waypoint whose zone is
    /// known, plus every gas station Apple Maps returned with one. Offsets
    /// are taken on the departure date, so daylight saving matches the ride.
    var routeZones: RideClock.Zones {
        let date = Self.departureOverride ?? effectiveDeparture
        var marks: [RideClock.Zones.Mark] = []
        if cachedDriveLegs.count + 1 == waypoints.count {
            for (index, waypoint) in waypoints.enumerated() {
                guard let zone = cachedTimeZone(for: waypoint.coordinate) else { continue }
                marks.append(.init(distance: waypointDistance(at: index), secondsFromGMT: zone.secondsFromGMT(for: date)))
            }
        }
        for station in gasStations {
            guard let zone = station.mapItem.timeZone, station.distanceAlongRoute.isFinite else { continue }
            marks.append(.init(distance: station.distanceAlongRoute, secondsFromGMT: zone.secondsFromGMT(for: date)))
        }
        return RideClock.Zones(marks: marks, phoneSecondsFromGMT: TimeZone.current.secondsFromGMT(for: date))
    }

    /// Reverse-geocodes waypoints whose zone is not cached yet, one at a
    /// time (the geocoder is rate-limited). When a zone turns up, the fuel
    /// plan and hotel clocks are recomputed.
    private func lookUpWaypointZones() {
        guard !UITestStubLaunch.isEnabled else { return }
        let missing = waypoints.map(\.coordinate).filter {
            $0.isValidLocation && waypointZoneCache[Self.coordinateKey($0)] == nil
        }
        guard !missing.isEmpty, waypointZoneLookupTask == nil else { return }
        waypointZoneLookupTask = Task { @MainActor in
            var found = false
            for coordinate in missing {
                let key = Self.coordinateKey(coordinate)
                guard self.waypointZoneCache[key] == nil else { continue }
                let zone = await self.timeZoneLookup(coordinate)
                self.waypointZoneCache[key] = .some(zone)
                if zone != nil { found = true }
            }
            self.waypointZoneLookupTask = nil
            // Waypoints added while this ran.
            self.lookUpWaypointZones()
            if found { self.timeZonesDidChange() }
        }
    }

    /// Clocks read the new zones: replan fuel (meal stops), which also
    /// moves Evenings and hotel captions when they shift.
    private func timeZonesDidChange() {
        guard !cachedDriveLegs.isEmpty else { return }
        replanFuelStops()
    }

    /// Waits for pending waypoint zone lookups. Unit tests only.
    func waitForTimeZoneLookups() async {
        while let task = waypointZoneLookupTask { await task.value }
    }

    // MARK: - Road-pick via

    private struct RoadPickCommit {
        var generation: Int
        var viaID: UUID
        var offRouteMeters: CLLocationDistance
        var snapshot: RoadPickSnapshot
    }

    /// Long-press on the map once a route exists. Snaps to the road under
    /// the finger, inserts one via, and replans through the usual directions
    /// path. A second press replaces that via. Flag off: does nothing.
    /// The snap runs on `roadPickGestureTask` so Remove can cancel it.
    func pickRoad(at press: CLLocationCoordinate2D) {
        guard roadPickEnabled else { return }
        guard press.isValidLocation, !legs.isEmpty else { return }
        roadPickGestureTask?.cancel()
        roadPickSearch &+= 1
        let token = roadPickSearch
        roadPickGestureTask = Task { await self.performRoadPick(at: press, token: token) }
    }

    /// A hold with no route showing. Nothing changes except the toast.
    func noteRoadPickWithoutRoute() {
        guard roadPickEnabled else { return }
        showRoadPickNotice(Self.roadPickNoRouteCopy)
    }

    /// Waits for the snap started by `pickRoad`. Unit tests use this so a
    /// late probe cannot still be running when the assertion reads the route.
    func waitForRoadPickGesture() async {
        await roadPickGestureTask?.value
    }

    private func performRoadPick(at press: CLLocationCoordinate2D, token: Int) async {
        guard token == roadPickSearch, !Task.isCancelled else { return }
        guard let road = await roadPolyline(near: press) else {
            guard token == roadPickSearch, !Task.isCancelled else { return }
            showRoadPickMiss()
            return
        }
        guard token == roadPickSearch, !Task.isCancelled, !legs.isEmpty else { return }
        guard let snap = RoadPick.snapped(press, onto: road) else {
            guard token == roadPickSearch, !Task.isCancelled else { return }
            showRoadPickMiss()
            return
        }
        guard token == roadPickSearch, !Task.isCancelled else { return }
        if waypoints.contains(where: {
            !$0.isRoadPickVia && RoadPick.meters($0.coordinate, snap) < RoadPick.duplicateMeters
        }) {
            showRoadPickMiss(Self.roadPickAlreadyCopy)
            return
        }
        if let existing = waypoints.first(where: \.isRoadPickVia),
           RoadPick.meters(existing.coordinate, snap) < RoadPick.duplicateMeters {
            showRoadPickMiss(Self.roadPickAlreadyCopy)
            return
        }
        let riders = waypoints.filter { !$0.isRoadPickVia }
        let line = roadPickLine
        let polylines = [line]
        let along = RouteGeometry.distanceAlongRoute(of: snap, alongPolylines: polylines)
        let off = RouteGeometry.distanceFromRoute(of: snap, alongPolylines: polylines)
        let middle = riders.dropFirst().dropLast().map {
            RouteGeometry.distanceAlongRoute(of: $0.coordinate, alongPolylines: polylines)
        }
        let index = RoadPick.insertionIndex(viaDistanceAlong: along, middleDistances: middle)
        let via = Waypoint(name: "Via", coordinate: snap, isRoadPickVia: true)
        let snapshot = captureRoadPickSnapshot()
        guard token == roadPickSearch, !Task.isCancelled else { return }
        roadPickCommit = RoadPickCommit(
            generation: calculatingGeneration + 1,
            viaID: via.id,
            offRouteMeters: off,
            snapshot: snapshot
        )
        waypoints = RoadPick.placing(via, in: riders, at: index)
        scheduleRecalculation()
    }

    /// Unit tests only: commits `via` the way `pickRoad` does after the snap
    /// (snapshot, insert in ride order, replan), without the snap probe and
    /// without the compile-time flag, so the routing and fuel outcome of a
    /// via can be tested against injected directions.
    func commitRoadPickViaForTesting(_ via: Waypoint, at index: Int, offRouteMeters: CLLocationDistance) {
        let riders = waypoints.filter { !$0.isRoadPickVia }
        var placed = via
        placed.isRoadPickVia = true
        let snapshot = captureRoadPickSnapshot()
        roadPickCommit = RoadPickCommit(
            generation: calculatingGeneration + 1,
            viaID: placed.id,
            offRouteMeters: offRouteMeters,
            snapshot: snapshot
        )
        waypoints = RoadPick.placing(placed, in: riders, at: index)
        scheduleRecalculation()
    }

    /// Unit tests only: waits for the toast's dismiss timer to finish.
    func waitForRoadPickToastForTesting() async {
        await roadPickToastTask?.value
    }

    /// Unit tests only: waits for the route task `scheduleRecalculation`
    /// started, including its gas tail.
    func waitForRouteCalculationForTesting() async {
        await routeTask?.value
    }

    /// Drops the via and replans. This is not Undo: the route is calculated
    /// again instead of putting the previous fuel list back. A snap that is
    /// still waiting is cancelled and its token is retired, so the probe
    /// cannot insert the via again when it returns.
    func removeRoadPickVia(_ id: UUID) {
        guard roadPickEnabled else { return }
        guard let index = waypoints.firstIndex(where: { $0.id == id && $0.isRoadPickVia }) else { return }
        invalidateRoadPickGesture()
        if roadPickCommit?.viaID == id { roadPickCommit = nil }
        if roadPickToast?.viaID == id {
            roadPickToast = nil
            roadPickUndoSnapshot = nil
            roadPickToastTask?.cancel()
        }
        waypoints.remove(at: index)
        scheduleRecalculation()
    }

    /// Puts back the route, lodging, highlights, suggestions, and twisty
    /// note from before the via. A snap still in flight is cancelled.
    func undoRoadPick() {
        guard let snapshot = roadPickUndoSnapshot else { return }
        invalidateRoadPickGesture()
        roadPickToast = nil
        roadPickToastTask?.cancel()
        restoreRoadPickSnapshot(snapshot)
    }

    /// Retires the in-flight snap. The probe keeps the token it started
    /// with, so advancing `roadPickSearch` makes that return a no-op even
    /// if cancellation does not stop the directions request itself.
    private func invalidateRoadPickGesture() {
        roadPickSearch &+= 1
        roadPickGestureTask?.cancel()
    }

    func captureRoadPickSnapshot() -> RoadPickSnapshot {
        RoadPickSnapshot(
            waypoints: waypoints,
            legs: legs,
            corridor: plannedCorridor,
            fuelStops: fuelStops,
            fuelPlanEntries: fuelPlanEntries,
            gasStations: gasStations,
            travelSideGasStations: travelSideGasStations,
            fuelFoodStops: fuelFoodStops,
            hasFuelGap: hasFuelGap,
            gasLoadState: gasLoadState,
            gasCoverageTrusted: gasCoverageTrusted,
            pairedFuelStopIDs: pairedFuelStopIDs,
            acrossDividedHighwayGasIDs: acrossDividedHighwayGasIDs,
            presentation: fuelListPresentation,
            distanceMeters: totalDistanceMeters,
            travelSeconds: totalExpectedTravelTime,
            line: roadPickLine,
            hotelEvenings: hotelEvenings,
            plannedLodgingEvenings: plannedLodgingEvenings,
            hotelClockStops: hotelClockStops,
            hotelClockZones: hotelClockZones,
            hotelLoadFailed: hotelLoadFailed,
            rideHighlights: rideHighlights,
            suggestedStops: suggestedStops,
            twistyLimitationNote: twistyLimitationNote
        )
    }

    func restoreRoadPickSnapshot(_ snapshot: RoadPickSnapshot) {
        calculatingGeneration += 1
        gasGeneration += 1
        hotelGeneration += 1
        highlightGeneration += 1
        suggestionGeneration += 1
        routeTask?.cancel()
        gasTask?.cancel()
        suggestionTask?.cancel()
        hotelTask?.cancel()
        replanProgressTask?.cancel()
        showsReplanProgress = false
        replanStepDetail = nil
        roadPickCommit = nil
        roadPickUndoSnapshot = nil
        roadPickToastTask?.cancel()
        roadPickToast = nil
        suppressDistanceRebuild = true
        waypoints = snapshot.waypoints
        legs = snapshot.legs
        plannedCorridor = snapshot.corridor
        fuelStops = snapshot.fuelStops
        fuelPlanEntries = snapshot.fuelPlanEntries
        gasStations = snapshot.gasStations
        travelSideGasStations = snapshot.travelSideGasStations
        fuelFoodStops = snapshot.fuelFoodStops
        hasFuelGap = snapshot.hasFuelGap
        gasLoadState = snapshot.gasLoadState
        gasCoverageTrusted = snapshot.gasCoverageTrusted
        pairedFuelStopIDs = snapshot.pairedFuelStopIDs
        acrossDividedHighwayGasIDs = snapshot.acrossDividedHighwayGasIDs
        hotelEvenings = snapshot.hotelEvenings
        plannedLodgingEvenings = snapshot.plannedLodgingEvenings
        hotelClockStops = snapshot.hotelClockStops
        hotelClockZones = snapshot.hotelClockZones
        hotelLoadFailed = snapshot.hotelLoadFailed
        isSearchingHotels = false
        rideHighlights = snapshot.rideHighlights
        suggestedStops = snapshot.suggestedStops
        twistyLimitationNote = snapshot.twistyLimitationNote
        isLoadingSuggestions = false
        suppressDistanceRebuild = false
        rebuildDistanceCache()
        fuelListPresentation = snapshot.presentation
        refreshPublishedRideDays()
        isCalculating = false
        isSearchingGas = false
        calculationStatus = nil
        errorMessage = nil
    }

    private var roadPickLine: [CLLocationCoordinate2D] {
        let corridor = plannedCorridor.flatMap { $0 }
        if corridor.count >= 2 { return corridor }
        return legs.flatMap { RouteGeometry.coordinates(of: $0.polyline) }
    }

    /// A short directions request. MapKit snaps the press onto a road; the
    /// nearest point of that line is the via, when it falls inside 50 m.
    /// The first direction that returns a line can be a farther road. That
    /// line is not a snap, and the other directions still run. A press
    /// within 50 m of a road in a later direction is kept.
    private func roadPolyline(near press: CLLocationCoordinate2D) async -> [CLLocationCoordinate2D]? {
        let probes: [(Double, Double)] = [
            (RoadPick.snapProbeMeters, 0),
            (0, RoadPick.snapProbeMeters),
            (-RoadPick.snapProbeMeters, 0),
            (0, -RoadPick.snapProbeMeters),
        ]
        for probe in probes {
            if Task.isCancelled { return nil }
            let destination = RoadPick.offset(press, northMeters: probe.0, eastMeters: probe.1)
            do {
                let routes = try await calculateRoutes(
                    from: press,
                    to: destination,
                    avoidsHighways: false,
                    avoidsTolls: false,
                    alternates: false
                )
                if Task.isCancelled { return nil }
                if let route = routes.first {
                    let line = RouteGeometry.coordinates(of: route.polyline)
                    if RoadPick.snapped(press, onto: line) != nil { return line }
                }
            } catch {
                if Task.isCancelled { return nil }
                continue
            }
        }
        return nil
    }

    /// The new line turns around to reach the via, or a leg through the via
    /// did not come back as a road line. Keep the previous route, fuel stops,
    /// lodging, highlights, suggestions, and twisty note, and say so. Runs
    /// before `legs` is published and before the gas search, so fuel only
    /// ever replans on accepted road legs.
    private func rejectCommittedRoadPick(newLegs: [MKRoute], calcGen: Int) -> Bool {
        guard let commit = roadPickCommit, commit.generation == calcGen,
              let via = waypoints.first(where: { $0.id == commit.viaID }) else { return false }
        let legLines = newLegs.map { RouteGeometry.coordinates(of: $0.polyline) }
        if !RoadPick.legsAreRoadLines(legLines, through: via.coordinate) {
            restoreRoadPickSnapshot(commit.snapshot)
            showRoadPickNotice(Self.roadPickDetourCopy)
            return true
        }
        let updated = legLines.flatMap { $0 }
        guard RoadPick.rejects(
            previous: commit.snapshot.line,
            updated: updated,
            via: via.coordinate,
            viaOffRouteMeters: commit.offRouteMeters
        ) else { return false }
        restoreRoadPickSnapshot(commit.snapshot)
        showRoadPickNotice(Self.roadPickDetourCopy)
        return true
    }

    private func noteRoadPickAccepted(calcGen: Int) {
        guard let commit = roadPickCommit, commit.generation == calcGen else { return }
        let message = RoadPickDelta.format(
            distanceMeters: totalDistanceMeters - commit.snapshot.distanceMeters,
            seconds: totalExpectedTravelTime - commit.snapshot.travelSeconds,
            usesMetric: AppSettings.usesMetricUnits
        )
        roadPickUndoSnapshot = commit.snapshot
        let viaID = commit.viaID
        roadPickCommit = nil
        showRoadPickUndo(message, viaID: viaID)
    }

    /// Routing to the via failed, or the line doubled back. Same rider copy.
    private func abortRoadPick() -> Bool {
        guard let commit = roadPickCommit, commit.generation == calculatingGeneration else { return false }
        restoreRoadPickSnapshot(commit.snapshot)
        showRoadPickNotice(Self.roadPickDetourCopy)
        return true
    }

    /// A miss leaves an Undo toast alone. Covering it would hide the only
    /// control that puts the previous fuel stops back.
    private func showRoadPickMiss(_ copy: String = RoutePlannerViewModel.roadPickMissCopy) {
        guard roadPickToast?.offersUndo != true else { return }
        showRoadPickNotice(copy)
    }

    private func showRoadPickNotice(_ message: String) {
        presentRoadPickToast(
            RoadPickToast(message: message, offersUndo: false, viaID: nil),
            seconds: Self.roadPickNoticeSeconds
        )
    }

    private func showRoadPickUndo(_ message: String, viaID: UUID) {
        presentRoadPickToast(
            RoadPickToast(message: message, offersUndo: true, viaID: viaID),
            seconds: Self.roadPickUndoSeconds
        )
    }

    private func presentRoadPickToast(_ toast: RoadPickToast, seconds: Double) {
        roadPickToastTask?.cancel()
        roadPickToast = toast
        let id = toast.id
        let clock = roadPickToastClock
        roadPickToastTask = Task { @MainActor in
            await clock(seconds)
            guard !Task.isCancelled else { return }
            if roadPickToast?.id == id {
                roadPickToast = nil
                if toast.offersUndo { roadPickUndoSnapshot = nil }
            }
        }
    }

    // MARK: - Contacts

    /// Forward-geocodes a postal address picked from the rider's contacts and
    /// adds it as a waypoint. Surfaces an error (rather than failing silently)
    /// when the address can't be located. Returns the added waypoint, or `nil`.
    @discardableResult
    func addWaypoint(named name: String, at postalAddress: CNPostalAddress) async -> Waypoint? {
        let query = ContactLabel.mailingAddress(postalAddress)
        guard !query.isEmpty else {
            errorMessage = "That contact has no usable address."
            return nil
        }
        // Structured postal geocode first; fall back to the formatted string
        // so sparse simulator contacts still resolve.
        let geocoder = CLGeocoder()
        var placemarks = try? await geocoder.geocodePostalAddress(postalAddress)
        if placemarks?.contains(where: { $0.location?.coordinate.isValidLocation == true }) != true {
            placemarks = try? await geocoder.geocodeAddressString(query)
        }
        guard let coordinate = placemarks?.first?.location?.coordinate,
              coordinate.isValidLocation else {
            errorMessage = "Couldn't find a location for \(name)."
            return nil
        }
        let waypoint = Waypoint(name: name, coordinate: coordinate)
        addWaypoint(waypoint)
        return waypoint
    }
}
