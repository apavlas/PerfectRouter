import CoreLocation
import Foundation

/// Drive time along a planned route, for the fuel-stop rows.
///
/// Each leg contributes its own `MKRoute.expectedTravelTime`, spread in
/// proportion to distance along that leg's polyline. A highway leg and a
/// mountain leg keep different paces — this is not total time times
/// distance over total distance.
///
/// Time the rider spends stopped is not part of the result. Leg times are
/// driving time only, and a leg with no length (a point where the rider
/// is sitting still) adds nothing.
enum FuelStopRidingTime {

    /// One planned leg: polyline length, and that leg's drive time.
    struct Leg: Equatable, Sendable {
        var distanceMeters: CLLocationDistance
        var expectedTravelTime: TimeInterval
    }

    /// Cumulative drive time to a stop, and drive time since the previous one.
    struct Reading: Equatable, Sendable {
        var cumulative: TimeInterval
        /// Drive time since the previous fuel stop, or since departure when
        /// this is the first.
        var sincePrevious: TimeInterval
        /// True when no earlier stop anchors this reading.
        var sinceDeparture: Bool
    }

    /// Two anchors closer than this are the same stop, so one does not
    /// count as "since last" for the other. Projection noise after a replan
    /// is well under this; real fuel stops are miles apart.
    static let sameStopToleranceMeters: CLLocationDistance = 50

    /// Builds a leg from the polyline the router drew and that leg's
    /// `expectedTravelTime`. Length is polyline length, not a separate
    /// road-distance field, so it lines up with `distanceAlongRoute`.
    static func leg(
        polyline: [CLLocationCoordinate2D],
        expectedTravelTime: TimeInterval
    ) -> Leg {
        Leg(
            distanceMeters: RouteGeometry.length(of: polyline),
            expectedTravelTime: finite(expectedTravelTime)
        )
    }

    /// Drive time from the start to `distance`, walking each leg in order.
    static func ridingTime(atDistance distance: CLLocationDistance, legs: [Leg]) -> TimeInterval {
        guard distance.isFinite else { return 0 }
        let target = max(0, distance)
        var traveled: CLLocationDistance = 0
        var elapsed: TimeInterval = 0

        for leg in legs {
            let length = finite(leg.distanceMeters)
            let legTime = finite(leg.expectedTravelTime)
            // No road to ride. Whatever time is attached here is time at a
            // point — a stop — and does not count as riding.
            guard length > 0 else { continue }
            if target <= traveled {
                return elapsed
            }
            let legEnd = traveled + length
            if target >= legEnd {
                elapsed += legTime
                traveled = legEnd
                continue
            }
            elapsed += legTime * ((target - traveled) / length)
            return elapsed
        }
        return elapsed
    }

    /// Inverse of `ridingTime(atDistance:legs:)`. The distance at which
    /// planned riding time reaches `target`, walking each leg at that leg's
    /// own pace. A time past the end of the route clamps to the route length.
    static func distance(atRidingTime target: TimeInterval, legs: [Leg]) -> CLLocationDistance {
        guard target.isFinite, target > 0 else { return 0 }
        var traveled: CLLocationDistance = 0
        var elapsed: TimeInterval = 0
        for leg in legs {
            let length = finite(leg.distanceMeters)
            let legTime = finite(leg.expectedTravelTime)
            guard length > 0 else { continue }
            if elapsed >= target { return traveled }
            if legTime <= 0 {
                traveled += length
                continue
            }
            let legEndTime = elapsed + legTime
            if target >= legEndTime {
                elapsed = legEndTime
                traveled += length
                continue
            }
            let fraction = (target - elapsed) / legTime
            return traveled + length * fraction
        }
        return traveled
    }

    /// `anchors` are fuel-stop and applied-fill distances along the route.
    /// The previous stop is the farthest anchor still before `distance`.
    static func clock(
        at distance: CLLocationDistance,
        anchors: [CLLocationDistance],
        legs: [Leg]
    ) -> Reading {
        let distance = distance.isFinite ? max(0, distance) : 0
        let cumulative = ridingTime(atDistance: distance, legs: legs)
        let previous = anchors
            .filter { $0.isFinite && $0 < distance - sameStopToleranceMeters }
            .max()
        guard let previous else {
            return Reading(
                cumulative: cumulative,
                sincePrevious: cumulative,
                sinceDeparture: true
            )
        }
        let since = max(0, cumulative - ridingTime(atDistance: previous, legs: legs))
        return Reading(
            cumulative: cumulative,
            sincePrevious: since,
            sinceDeparture: false
        )
    }

    /// "6h 05m", "40m" under an hour, "25h 05m" past a day. Nearest minute.
    /// Hours are not rolled into days.
    static func formatDuration(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite else { return "0m" }
        let totalMinutes = max(0, Int((seconds / 60).rounded()))
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours > 0 {
            return "\(hours)h \(String(format: "%02d", minutes))m"
        }
        return "\(minutes)m"
    }

    /// Whole miles or kilometers, matching the short unit the rest of the
    /// ride uses ("212 mi", "341 km").
    static func formatDistance(_ meters: CLLocationDistance, usesMetric: Bool) -> String {
        guard meters.isFinite else { return usesMetric ? "0 km" : "0 mi" }
        let unitMeters: CLLocationDistance = usesMetric ? 1_000 : AppSettings.metersPerMile
        let value = max(0, Int((max(0, meters) / unitMeters).rounded()))
        return usesMetric ? "\(value) km" : "\(value) mi"
    }

    /// Riding line for a route-list row (`WaypointsSection` via
    /// `waypointRidingCaption`). The origin (`index` 0) has none. The first
    /// stop drops the since-last clause, which only repeats the time since
    /// departure: "170 mi · 2h 38m riding". Later rows, including the
    /// destination, keep it: "344 mi · 5h 04m riding (2h 29m since last)".
    /// The destination's cumulative time is the whole trip: the sum of leg
    /// `expectedTravelTime` values, so time spent stopped is not included.
    ///
    /// `dayStartIndex` is the overnight stop the next morning leaves from.
    /// Miles, riding time, and "since last" are measured from that row. The
    /// first stop of the new day drops the since-last clause, same as the
    /// first stop of the ride. The default, 0, is a one-day ride.
    ///
    /// `previousIndex` is the last stop "since last" is measured from. It
    /// defaults to the waypoint before `index`. A road-pick via stays in the
    /// waypoint list and splits the legs, but its row is hidden, so the
    /// next stop passes the last visible stop here. Otherwise "since last"
    /// is only the leg after that via.
    static func waypointCaption(
        index: Int,
        legs: [Leg],
        dayStartIndex: Int = 0,
        dayStartMeters: CLLocationDistance? = nil,
        previousIndex: Int? = nil,
        usesMetric: Bool = AppSettings.usesMetricUnits
    ) -> String? {
        guard index > 0, index <= legs.count else { return nil }
        let origin = min(max(dayStartIndex, 0), index)
        let prior = min(max(previousIndex ?? (index - 1), 0), index - 1)
        let endDistance = distanceThroughWaypoint(index, legs: legs)
        let originDistance = dayStartMeters.map { min(max(0, $0), endDistance) }
            ?? distanceThroughWaypoint(origin, legs: legs)
        let distance = max(0, endDistance - originDistance)
        let cumulative = max(
            0,
            ridingTime(atDistance: endDistance, legs: legs)
                - ridingTime(atDistance: originDistance, legs: legs)
        )
        let miles = formatDistance(distance, usesMetric: usesMetric)
        let riding = formatDuration(cumulative)
        // The first stop of this morning. "Since last" would only repeat
        // the time since the overnight stop. A planned evening that is not
        // a waypoint is that morning when the previous stop is still behind it.
        // With no day-start distance, `prior <= origin` matches the old
        // `index == origin + 1` when `prior` is the previous waypoint, and
        // also treats a stop whose previous visible stop is the day start
        // as the first of the day when a hidden via sits between them.
        let firstOfDay: Bool
        if dayStartMeters != nil {
            let previous = distanceThroughWaypoint(prior, legs: legs)
            firstOfDay = previous <= originDistance + sameStopToleranceMeters
        } else {
            firstOfDay = prior <= origin
        }
        if firstOfDay {
            return "\(miles) · \(riding) riding"
        }
        let previousDistance = distanceThroughWaypoint(prior, legs: legs)
        let since = max(
            0,
            cumulative
                - (ridingTime(atDistance: previousDistance, legs: legs)
                    - ridingTime(atDistance: originDistance, legs: legs))
        )
        return "\(miles) · \(riding) riding (\(formatDuration(since)) since last)"
    }

    /// Polyline length from the origin through `index` legs. Index 0 is the origin.
    private static func distanceThroughWaypoint(_ index: Int, legs: [Leg]) -> CLLocationDistance {
        guard index > 0 else { return 0 }
        return legs.prefix(index).reduce(0) { partial, leg in
            partial + finite(leg.distanceMeters)
        }
    }

    /// First stop: "170 mi · 2h 35m riding". Later stops keep the time since
    /// the previous one: "344 mi · 5h 04m riding (2h 29m since last)".
    ///
    /// `dayStartMeters` is the overnight stop. Miles and both clocks start
    /// over there; an anchor at or before that stop is the morning's
    /// departure, not a previous fill. Zero keeps the one-day caption.
    static func caption(
        distanceMeters: CLLocationDistance,
        anchors: [CLLocationDistance],
        legs: [Leg],
        dayStartMeters: CLLocationDistance = 0,
        usesMetric: Bool = AppSettings.usesMetricUnits
    ) -> String {
        let distance = distanceMeters.isFinite ? max(0, distanceMeters) : 0
        let origin = dayStartMeters.isFinite ? max(0, dayStartMeters) : 0
        let relative = max(0, distance - origin)
        let cumulative = max(
            0,
            ridingTime(atDistance: distance, legs: legs) - ridingTime(atDistance: origin, legs: legs)
        )
        let previous = anchors.filter { anchor in
            guard anchor.isFinite, anchor < distance - sameStopToleranceMeters else { return false }
            if origin > sameStopToleranceMeters, anchor <= origin + sameStopToleranceMeters {
                return false
            }
            return true
        }.max()
        let miles = formatDistance(relative, usesMetric: usesMetric)
        let riding = formatDuration(cumulative)
        guard let previous else {
            return "\(miles) · \(riding) riding"
        }
        let since = max(
            0,
            cumulative - (ridingTime(atDistance: previous, legs: legs) - ridingTime(atDistance: origin, legs: legs))
        )
        return "\(miles) · \(riding) riding (\(formatDuration(since)) since last)"
    }

    /// "86 mi (166 mi from start)": the hop from `fromMeters` first, then
    /// the mile mark. From the origin the two are the same number, so it is
    /// just "80 mi". Measured whole miles or kilometers, never "~".
    static func legDistanceText(
        fromMeters: CLLocationDistance,
        toMeters: CLLocationDistance,
        usesMetric: Bool = AppSettings.usesMetricUnits
    ) -> String {
        let end = toMeters.isFinite ? max(0, toMeters) : 0
        let start = fromMeters.isFinite ? min(max(0, fromMeters), end) : 0
        let hop = formatDistance(end - start, usesMetric: usesMetric)
        guard start > sameStopToleranceMeters else { return hop }
        return "\(hop) (\(formatDistance(end, usesMetric: usesMetric)) from start)"
    }

    /// Fuel-list row: `caption` with the leading miles replaced by the hop
    /// from the previous fill and the mile mark from the start:
    /// "86 mi (166 mi from start) · 2h 30m riding (1h 15m since last)".
    ///
    /// `fuelResetMeters` is the last Overnight that filled the tank. The
    /// hop never starts later than a fill, so an Overnight without a named
    /// fill-up (`dayStartMeters` only) leaves it measured from the last
    /// real fill. Nil keeps the day start as the hop's start.
    ///
    /// The riding time starts where the miles start their leg. With
    /// `fuelResetMeters` given, the clock starts at that reset, never at a
    /// no-fill Overnight's day start, so one row never mixes two legs
    /// (Bugbot on #110). A later previous fill still shows as since-last.
    static func fuelRowCaption(
        distanceMeters: CLLocationDistance,
        anchors: [CLLocationDistance],
        legs: [Leg],
        dayStartMeters: CLLocationDistance = 0,
        fuelResetMeters: CLLocationDistance? = nil,
        usesMetric: Bool = AppSettings.usesMetricUnits
    ) -> String {
        let distance = distanceMeters.isFinite ? max(0, distanceMeters) : 0
        let origin = dayStartMeters.isFinite ? max(0, dayStartMeters) : 0
        let previous = previousFill(before: distance, anchors: anchors) ?? 0
        let legStart = max(previous, fuelResetMeters.map { $0.isFinite ? max(0, $0) : 0 } ?? origin)
        let base = caption(
            distanceMeters: distanceMeters,
            anchors: anchors,
            legs: legs,
            dayStartMeters: fuelResetMeters ?? dayStartMeters,
            usesMetric: usesMetric
        )
        let miles = legDistanceText(
            fromMeters: legStart,
            toMeters: distance,
            usesMetric: usesMetric
        )
        guard let split = base.range(of: " · ") else { return miles }
        return miles + base[split.lowerBound...]
    }

    /// Last fill behind `distance`, or nil from the origin.
    static func previousFill(
        before distance: CLLocationDistance,
        anchors: [CLLocationDistance]
    ) -> CLLocationDistance? {
        anchors.filter { anchor in
            anchor.isFinite && anchor > sameStopToleranceMeters && anchor < distance - sameStopToleranceMeters
        }.max()
    }

    private static func finite(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return max(0, value)
    }
}
