import CoreLocation
import Foundation

/// How the Suggested Gas list is cut into riding days and fuel legs.
///
/// A fuel leg belongs to one recommended fill. A station stays with the
/// fill it is closer to, including a pump a few miles past that fill, so
/// the next leg does not list it as an alternate. The midpoint of the gap
/// is the boundary, and a tie stays with the later leg. The open tail
/// after the last fill keeps the stations closer to the route end than to
/// that fill. A leg that runs past an overnight stays on the day where it
/// starts. One leg has no day or leg chrome: the stations stay one list,
/// the way a short ride already showed them.
///
/// This is a value, not a namespace: the grouped days are stored on it.
struct GasListGrouping: Equatable {

    /// The two alternates kept beside the recommended stop before Show more.
    static let nearestAlternateCount = 2

    struct Station: Equatable, Identifiable {
        var id: UUID
        var name: String
        var distance: CLLocationDistance
        var isRecommended: Bool
        var pastRange: Bool
        /// Opposite-side pump that fills a travel-side gap.
        var acrossDividedHighway: Bool = false
    }

    /// Alternates must be reachable from the previous fill with this share
    /// of the tank (99 mi on a 100 mi tank is out).
    static let alternateReachFraction = 0.9
    /// Alternates this close to the start (share of the tank) are dropped
    /// unless they are the leg's only option: the rider left on a full tank.
    static let earlyAlternateFraction = 0.2

    static let acrossDividedHighwayTag = "Across the road"

    /// Leg alternates kept for display. `start` is the previous fill (or
    /// the route start). The recommended stop is never passed in here.
    static func eligibleAlternates(
        _ alternates: [Station],
        legStart start: CLLocationDistance,
        hasRecommended: Bool,
        rangeMeters: CLLocationDistance
    ) -> [Station] {
        guard rangeMeters > 0 else { return alternates }
        let reach = rangeMeters * alternateReachFraction
        let reachable = alternates.filter { $0.distance - start <= reach }
        // A leg with no pick and nothing in reach is a past-range leg: its
        // pumps are the only option and carry the leg's warning (FUEL-3).
        if reachable.isEmpty && !hasRecommended { return alternates }
        let early = rangeMeters * earlyAlternateFraction
        let notEarly = reachable.filter { $0.distance >= early }
        if notEarly.isEmpty && !hasRecommended { return reachable }
        return notEarly
    }

    /// Planned evening, in meters along the route. The arrival day is included.
    struct DaySpan: Equatable {
        var dayNumber: Int
        var start: CLLocationDistance
        var end: CLLocationDistance
    }

    struct Leg: Equatable, Identifiable {
        var number: Int
        var dayNumber: Int
        /// Where this tank window opens. The day is chosen from this mile.
        var startDistance: CLLocationDistance
        /// Recommended fill, or the leg start when the window has no pick.
        var markerDistance: CLLocationDistance
        var title: String
        /// Recommended stop, then up to two nearest alternates.
        var preview: [Station]
        /// The rest of the leg, in ride order. Shown after Show more.
        var overflow: [Station]
        var pastRange: Bool
        /// Previous leg's fill (0 on the first leg). The leg's own length
        /// and each row's hop are measured from here.
        var hopStartDistance: CLLocationDistance = 0

        var id: Int { number }

        var stationCount: Int { preview.count + overflow.count }
    }

    struct Day: Equatable, Identifiable {
        var dayNumber: Int
        var legs: [Leg]

        var id: Int { dayNumber }

        var pastRange: Bool { legs.contains(where: \.pastRange) }
    }

    enum Row: Equatable, Identifiable {
        case dayHeader(Day)
        case legHeader(Leg)
        case station(Station)
        case showMore(legNumber: Int, expanded: Bool)

        var id: String {
            switch self {
            case .dayHeader(let day):
                return "day-\(day.dayNumber)"
            case .legHeader(let leg):
                return "leg-\(leg.number)"
            case .station(let station):
                return "station-\(station.id.uuidString)"
            case .showMore(let legNumber, _):
                return "more-\(legNumber)"
            }
        }
    }

    var days: [Day]
    /// Two or more riding days. A one-day ride has no Day rows.
    var showsDayHeaders: Bool
    /// Two or more fuel legs. A single leg is the plain station list.
    var showsLegHeaders: Bool
    var stationCount: Int
    var pastRange: Bool
    /// The no-fuel last-leg line is in the list (`droppingLastLegPumps`).
    var showsNoFuelNeededLine: Bool = false

    /// "Leg 2 · 86 mi (166 mi from start)". The leg's own length comes
    /// first, from the previous leg's fill to this leg's recommended fill,
    /// so a rider never reads the mile mark as the hop. A leg with no pick
    /// uses the end of its window. The first leg starts at the origin, so
    /// its length is the mile mark and the parenthetical is dropped.
    static func legTitle(
        number: Int,
        startMeters: CLLocationDistance,
        markerMeters: CLLocationDistance,
        usesMetric: Bool
    ) -> String {
        "Leg \(number) · " + FuelStopRidingTime.legDistanceText(
            fromMeters: startMeters,
            toMeters: markerMeters,
            usesMetric: usesMetric
        )
    }

    /// Where each listed station's hop starts: its leg's previous fill.
    var hopStartByStation: [UUID: CLLocationDistance] {
        var starts: [UUID: CLLocationDistance] = [:]
        for day in days {
            for leg in day.legs {
                for station in leg.preview + leg.overflow {
                    starts[station.id] = leg.hopStartDistance
                }
            }
        }
        return starts
    }

    static func legAccessibilityLabel(title: String, pastRange: Bool) -> String {
        guard pastRange else { return title }
        return "\(title), Past your range"
    }

    /// Rows under the gas header. A collapsed list, day, or Show more omits
    /// the stations it is hiding and does not drop the header those stations
    /// belong to.
    func visibleRows(
        listExpanded: Bool,
        collapsedDays: Set<Int>,
        overflowLegs: Set<Int>
    ) -> [Row] {
        guard listExpanded else { return [] }
        var rows: [Row] = []
        for day in days {
            if showsDayHeaders {
                rows.append(.dayHeader(day))
            }
            let dayOpen = !showsDayHeaders || !collapsedDays.contains(day.dayNumber)
            guard dayOpen else { continue }
            for leg in day.legs {
                if showsLegHeaders {
                    rows.append(.legHeader(leg))
                }
                let showOverflow = showsLegHeaders
                    && !leg.overflow.isEmpty
                    && overflowLegs.contains(leg.number)
                let stations = showOverflow ? leg.preview + leg.overflow : leg.preview
                for station in stations {
                    rows.append(.station(station))
                }
                if showsLegHeaders, !leg.overflow.isEmpty {
                    rows.append(.showMore(legNumber: leg.number, expanded: showOverflow))
                }
            }
        }
        return rows
    }

    static func make(
        stations: [Station],
        fillDistances: [CLLocationDistance],
        daySpans: [DaySpan],
        totalDistance: CLLocationDistance,
        usesMetric: Bool,
        rangeMeters: CLLocationDistance = 0
    ) -> GasListGrouping {
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        let finite = stations.filter { $0.distance.isFinite }
        let farthest = finite.map(\.distance).max() ?? 0
        let routeEnd = max(totalDistance.isFinite ? totalDistance : 0, farthest)
        var edges: [CLLocationDistance] = [0]
        var fillEdges: [CLLocationDistance] = []
        for fill in fillDistances.sorted() where fill.isFinite {
            guard fill > tolerance, fill + tolerance < routeEnd || fill <= routeEnd else { continue }
            guard let last = edges.last, fill > last + tolerance else { continue }
            guard fill + tolerance < routeEnd else { continue }
            edges.append(fill)
            fillEdges.append(fill)
        }
        if routeEnd > (edges.last ?? 0) + tolerance {
            edges.append(routeEnd)
        }

        var buckets = Array(repeating: [Station](), count: max(edges.count - 1, 0))
        for station in finite.sorted(by: { $0.distance < $1.distance }) {
            guard let index = bucketIndex(
                for: station.distance,
                edges: edges,
                fillEdges: fillEdges,
                tolerance: tolerance
            ) else {
                continue
            }
            buckets[index].append(station)
        }

        var legs: [Leg] = []
        for index in buckets.indices where !buckets[index].isEmpty {
            let start = edges[index]
            let end = edges[index + 1]
            let number = legs.count + 1
            let built = leg(
                number: number,
                start: start,
                previousMarker: legs.last?.markerDistance ?? 0,
                end: end,
                stations: buckets[index],
                dayNumber: dayNumber(for: start, spans: daySpans, tolerance: tolerance),
                usesMetric: usesMetric,
                rangeMeters: rangeMeters
            )
            legs.append(built)
        }

        let multipleLegs = legs.count >= 2
        if !multipleLegs, let only = legs.first {
            let ordered = (only.preview + only.overflow).sorted { $0.distance < $1.distance }
            legs = [
                Leg(
                    number: only.number,
                    dayNumber: only.dayNumber,
                    startDistance: only.startDistance,
                    markerDistance: only.markerDistance,
                    title: only.title,
                    preview: ordered,
                    overflow: [],
                    pastRange: only.pastRange,
                    hopStartDistance: only.hopStartDistance
                )
            ]
        }

        var days: [Day] = []
        for leg in legs {
            if let last = days.indices.last, days[last].dayNumber == leg.dayNumber {
                days[last].legs.append(leg)
            } else {
                days.append(Day(dayNumber: leg.dayNumber, legs: [leg]))
            }
        }

        let placed = legs.reduce(0) { $0 + $1.stationCount }
        return GasListGrouping(
            days: days,
            showsDayHeaders: daySpans.count >= 2 && !days.isEmpty,
            showsLegHeaders: multipleLegs,
            stationCount: placed,
            pastRange: legs.contains(where: \.pastRange)
        )
    }

    private static func leg(
        number: Int,
        start: CLLocationDistance,
        previousMarker: CLLocationDistance,
        end: CLLocationDistance,
        stations: [Station],
        dayNumber: Int,
        usesMetric: Bool,
        rangeMeters: CLLocationDistance
    ) -> Leg {
        let recommended = stations
            .filter(\.isRecommended)
            .min { abs($0.distance - end) < abs($1.distance - end) }
        let anchor = recommended?.distance ?? end
        let alternates = eligibleAlternates(
            stations.filter { station in
                guard let recommended else { return true }
                return station.id != recommended.id
            },
            legStart: start,
            hasRecommended: recommended != nil,
            rangeMeters: rangeMeters
        )
        let nearest = alternates.sorted { lhs, rhs in
            let left = abs(lhs.distance - anchor)
            let right = abs(rhs.distance - anchor)
            if abs(left - right) > 1 { return left < right }
            return lhs.distance < rhs.distance
        }
        let kept = Array(nearest.prefix(nearestAlternateCount))
        let keptIDs = Set(kept.map(\.id))
        var preview: [Station] = []
        if let recommended {
            preview.append(recommended)
        }
        preview.append(contentsOf: kept.sorted { $0.distance < $1.distance })
        let overflow = alternates
            .filter { !keptIDs.contains($0.id) }
            .sorted { $0.distance < $1.distance }
        let marker = recommended?.distance ?? end
        return Leg(
            number: number,
            dayNumber: dayNumber,
            startDistance: start,
            markerDistance: marker,
            title: legTitle(number: number, startMeters: min(previousMarker, marker), markerMeters: marker, usesMetric: usesMetric),
            preview: preview,
            overflow: overflow,
            pastRange: stations.contains(where: \.pastRange),
            hopStartDistance: min(previousMarker, marker)
        )
    }

    /// Ralph's last-leg rule (build 20): when the fuel on board at the start
    /// of the last leg covers that leg with the planner's reserve, the last
    /// leg lists no pumps and its header reads
    /// "Last leg · 10 mi to Amarillo · no fuel needed".
    ///
    /// Every listed pump past `lastLegStart` is dropped. The legs left keep
    /// their titles and order; a leg left with no pumps goes. The no-fuel leg is added at the end on the day where it
    /// starts, and leg headers are shown so its line is visible.
    func droppingLastLegPumps(
        lastLegStart: CLLocationDistance,
        lastLegMeters: CLLocationDistance,
        destinationName: String,
        daySpans: [DaySpan],
        usesMetric: Bool
    ) -> GasListGrouping {
        let tolerance = FuelStopRidingTime.sameStopToleranceMeters
        var legs = days.flatMap(\.legs)
        for index in legs.indices {
            legs[index].preview.removeAll { $0.distance > lastLegStart + tolerance }
            legs[index].overflow.removeAll { $0.distance > lastLegStart + tolerance }
        }
        legs.removeAll { $0.stationCount == 0 }
        let number = (legs.map(\.number).max() ?? 0) + 1
        legs.append(
            Leg(
                number: number,
                dayNumber: Self.dayNumber(for: lastLegStart, spans: daySpans, tolerance: tolerance),
                startDistance: lastLegStart,
                markerDistance: lastLegStart + lastLegMeters,
                title: Self.noFuelNeededTitle(
                    lastLegMeters: lastLegMeters,
                    destinationName: destinationName,
                    usesMetric: usesMetric
                ),
                preview: [],
                overflow: [],
                pastRange: false,
                hopStartDistance: lastLegStart
            )
        )

        var rebuilt: [Day] = []
        for leg in legs {
            if let last = rebuilt.indices.last, rebuilt[last].dayNumber == leg.dayNumber {
                rebuilt[last].legs.append(leg)
            } else {
                rebuilt.append(Day(dayNumber: leg.dayNumber, legs: [leg]))
            }
        }
        return GasListGrouping(
            days: rebuilt,
            showsDayHeaders: showsDayHeaders,
            showsLegHeaders: true,
            stationCount: legs.reduce(0) { $0 + $1.stationCount },
            pastRange: legs.contains(where: \.pastRange),
            showsNoFuelNeededLine: true
        )
    }

    /// "Last leg · 10 mi to Amarillo · no fuel needed".
    static func noFuelNeededTitle(
        lastLegMeters: CLLocationDistance,
        destinationName: String,
        usesMetric: Bool
    ) -> String {
        let distance = FuelStopRidingTime.formatDistance(lastLegMeters, usesMetric: usesMetric)
        let name = destinationName.trimmingCharacters(in: .whitespacesAndNewlines)
        let toDestination = name.isEmpty ? "" : " to \(name)"
        return "Last leg · \(distance)\(toDestination) · no fuel needed"
    }

    /// Half a long gap is a few meters longer than the other half, because
    /// the geodesic mile stretches as latitude changes. A one-meter tie sent
    /// the midpoint pump to the earlier stop.
    private static let midpointTieMeters: CLLocationDistance = 1_609

    /// The station joins the closer edge. Edges are the applied fills, plus
    /// the route end when the ride continues past the last fill. A tie stays
    /// with the later edge, so the middle of a leg is that leg's alternate
    /// and a pump just past the last fill stays on that fill's leg.
    private static func bucketIndex(
        for distance: CLLocationDistance,
        edges: [CLLocationDistance],
        fillEdges: [CLLocationDistance],
        tolerance: CLLocationDistance
    ) -> Int? {
        guard edges.count >= 2 else { return nil }
        guard !fillEdges.isEmpty else {
            return windowIndex(for: distance, edges: edges, tolerance: tolerance)
        }
        let tailBucket: Int? = edges.count == fillEdges.count + 2 ? fillEdges.count : nil
        var chosenBucket = 0
        var chosenAt = fillEdges[0]
        var chosenGap = abs(distance - chosenAt)
        func consider(bucket: Int, at edge: CLLocationDistance) {
            let gap = abs(distance - edge)
            let closer = gap + midpointTieMeters < chosenGap
            let tiedLater = abs(gap - chosenGap) <= midpointTieMeters && edge > chosenAt
            if closer || tiedLater {
                chosenGap = gap
                chosenAt = edge
                chosenBucket = bucket
            }
        }
        for (offset, fill) in fillEdges.enumerated() {
            consider(bucket: offset, at: fill)
        }
        if let tailBucket, let end = edges.last {
            consider(bucket: tailBucket, at: end)
        }
        return chosenBucket
    }

    /// First window includes the origin. Later windows start after the fill
    /// that closed the previous one, so the recommended stop stays in the
    /// leg that ends on it.
    private static func windowIndex(
        for distance: CLLocationDistance,
        edges: [CLLocationDistance],
        tolerance: CLLocationDistance
    ) -> Int? {
        guard edges.count >= 2 else { return nil }
        for index in 0..<(edges.count - 1) {
            let start = edges[index]
            let end = edges[index + 1]
            let opens = index == 0 ? distance >= start - tolerance : distance > start + tolerance
            if opens, distance <= end + tolerance {
                return index
            }
        }
        return nil
    }

    /// The day whose morning contains `distance`. A mile that lands on an
    /// overnight belongs to the day that starts there.
    private static func dayNumber(
        for distance: CLLocationDistance,
        spans: [DaySpan],
        tolerance: CLLocationDistance
    ) -> Int {
        let ordered = spans.sorted { $0.start < $1.start }
        guard let first = ordered.first else { return 1 }
        for span in ordered {
            let opens = distance >= span.start - tolerance
            let beforeEnd = distance < span.end - tolerance
            if opens, beforeEnd { return span.dayNumber }
        }
        return ordered.last?.dayNumber ?? first.dayNumber
    }
}

/// Open and closed sections for one ride. A nil override means "use the
/// default": gas and food start open until a stop of that kind is on the
/// route, highlights start open. Toggles replace the override so a replan
/// does not put a section back.
struct ListDisclosureMemory: Equatable {
    var gasOverride: Bool?
    var foodOverride: Bool?
    var highlightsOverride: Bool?
    var collapsedDays: Set<Int>
    var overflowLegs: Set<Int>

    init() {
        gasOverride = nil
        foodOverride = nil
        highlightsOverride = nil
        collapsedDays = []
        overflowLegs = []
    }

    func gasExpanded(fuelApplied: Bool) -> Bool {
        gasOverride ?? !fuelApplied
    }

    func foodExpanded(foodApplied: Bool) -> Bool {
        foodOverride ?? !foodApplied
    }

    func highlightsExpanded() -> Bool {
        highlightsOverride ?? true
    }

    mutating func toggleGas(fuelApplied: Bool) {
        gasOverride = !gasExpanded(fuelApplied: fuelApplied)
    }

    mutating func toggleFood(foodApplied: Bool) {
        foodOverride = !foodExpanded(foodApplied: foodApplied)
    }

    mutating func toggleHighlights() {
        highlightsOverride = !highlightsExpanded()
    }

    func dayExpanded(_ day: Int) -> Bool {
        !collapsedDays.contains(day)
    }

    mutating func toggleDay(_ day: Int) {
        if collapsedDays.contains(day) {
            collapsedDays.remove(day)
        } else {
            collapsedDays.insert(day)
        }
    }

    func overflowExpanded(_ leg: Int) -> Bool {
        overflowLegs.contains(leg)
    }

    mutating func toggleOverflow(_ leg: Int) {
        if overflowLegs.contains(leg) {
            overflowLegs.remove(leg)
        } else {
            overflowLegs.insert(leg)
        }
    }

    mutating func reset() {
        self = ListDisclosureMemory()
    }
}

/// Titles and VoiceOver labels shared by the gas, food, and highlights headers.
enum CollapsibleListCopy {
    static func gasTitle(count: Int) -> String { "Suggested Gas Stops (\(count))" }
    static func foodTitle(count: Int) -> String { "Food (\(count))" }
    static func highlightsTitle(count: Int) -> String { "Highlights (\(count))" }
    static func dayTitle(_ day: Int) -> String { "Day \(day)" }

    static func stateLabel(title: String, expanded: Bool, pastRange: Bool = false) -> String {
        var label = "\(title), \(expanded ? "expanded" : "collapsed")"
        if pastRange, !expanded {
            label += ", Past your range"
        }
        return label
    }

    static func showMoreTitle(expanded: Bool) -> String {
        expanded ? "Show less" : "Show more"
    }
}
