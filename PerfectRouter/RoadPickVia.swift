import CoreLocation
import Foundation

/// What a long-press on the map does.
///
/// With road-pick off, or before a route exists, it is the start drop.
/// The flag-off call site keeps that gesture and does not consult this.
enum MapLongPress {
    enum Action: Equatable {
        case dropStart
        case pickRoad
    }

    static func action(roadPickEnabled: Bool, hasRoute: Bool) -> Action {
        if roadPickEnabled, hasRoute { return .pickRoad }
        return .dropStart
    }
}

/// "+12 mi · +18 min" against the route the via replaced.
enum RoadPickDelta {
    static func format(
        distanceMeters: CLLocationDistance,
        seconds: TimeInterval,
        usesMetric: Bool
    ) -> String {
        let distance = distanceMeters.isFinite ? distanceMeters : 0
        let time = seconds.isFinite ? seconds : 0
        let unit: CLLocationDistance = usesMetric ? 1_000 : AppSettings.metersPerMile
        let whole = Int((distance / unit).rounded())
        let minutes = Int((time / 60).rounded())
        let name = usesMetric ? "km" : "mi"
        return "\(signed(whole)) \(name) · \(signed(minutes)) min"
    }

    private static func signed(_ value: Int) -> String {
        value >= 0 ? "+\(value)" : "\(value)"
    }
}

/// Snapping a long-press onto a road, placing that via in ride order, and
/// refusing a route that turns around to reach it.
///
/// MapKit cannot hand back a road object. The press is snapped to the
/// nearest point of a short directions probe — the road the router actually
/// put under the finger — and kept only when that point is within
/// `snapRadiusMeters`.
enum RoadPick {

    /// v1 is one snapped point. A new long-press replaces that point.
    /// A traced stretch of road is a later decision, not this release.
    static let maxVias = 1

    /// The finger has to land within this far of a road.
    static let snapRadiusMeters: CLLocationDistance = 50

    /// How far the snap probe asks the router to drive. Only the point
    /// nearest the press is kept; the rest of the probe is discarded.
    static let snapProbeMeters: CLLocationDistance = 400

    /// A press this close to a point already on the ride is that point.
    static let duplicateMeters: CLLocationDistance = 40

    /// Opposite-direction pieces closer than this are the same stretch
    /// of road, not the other carriageway or the next switchback.
    static let sameStretchMeters: CLLocationDistance = 18

    /// A new reversal has to be at least this long. Shorter than that is
    /// an intersection, not riding the stretch both ways.
    static let minimumBacktrackMeters: CLLocationDistance = 40

    /// Only reversals this close to the via are the via's fault. A
    /// turnaround the ride already had, miles away, is left alone.
    static let reversalNeighborhoodMeters: CLLocationDistance = 1_500

    /// A point this close to the previous route is still on it.
    static let onRouteMeters: CLLocationDistance = 40

    /// Leaving the previous route and rejoining within this distance,
    /// measured along that route, is a spur. Farther apart, it is a
    /// different road the rider asked for.
    static let rejoinWindowMeters: CLLocationDistance = 250

    /// Length of a spur above this multiple of the straight-out detour
    /// (twice the via's distance off the previous route) is not a clean
    /// pass. Going out to the via and straight back lands near 1×. A loop
    /// that wanders well past that out-and-back exceeds this. A long
    /// alternate rejoins outside `rejoinWindowMeters`, so the ratio is
    /// not applied to it.
    static let detourRatioLimit: Double = 3

    static func meters(
        _ a: CLLocationCoordinate2D,
        _ b: CLLocationCoordinate2D
    ) -> CLLocationDistance {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    static func offset(
        _ origin: CLLocationCoordinate2D,
        northMeters: Double,
        eastMeters: Double
    ) -> CLLocationCoordinate2D {
        let latScale = 111_320.0
        let cosLat = cos(origin.latitude * .pi / 180)
        let lonScale = latScale * (abs(cosLat) < 1e-6 ? 1 : cosLat)
        return CLLocationCoordinate2D(
            latitude: origin.latitude + northMeters / latScale,
            longitude: origin.longitude + eastMeters / lonScale
        )
    }

    /// The point on `road` nearest the press, when that point is within
    /// `snapRadiusMeters`. Nil when the press missed every road.
    static func snapped(
        _ press: CLLocationCoordinate2D,
        onto road: [CLLocationCoordinate2D]
    ) -> CLLocationCoordinate2D? {
        guard let projected = RouteGeometry.project(press, alongPolylines: [road]),
              projected.distanceFrom <= snapRadiusMeters else { return nil }
        return projected.coordinate
    }

    /// One via, in ride order. Any previous road-pick via is dropped first
    /// so the list never holds two. `index` is into that filtered list.
    static func placing(_ via: Waypoint, in waypoints: [Waypoint], at index: Int) -> [Waypoint] {
        var next = waypoints.filter { !$0.isRoadPickVia }
        guard next.count >= 2 else { return next }
        var placed = via
        placed.isRoadPickVia = true
        next.insert(placed, at: min(max(index, 1), next.count - 1))
        return next
    }

    /// Where a via at `viaDistanceAlong` goes in the full waypoint list.
    /// Start stays at 0 and the destination stays last. Middle marks are
    /// the other points already on the ride, measured with
    /// `RouteGeometry.distanceAlongRoute`.
    static func insertionIndex(
        viaDistanceAlong: CLLocationDistance,
        middleDistances: [CLLocationDistance]
    ) -> Int {
        RoutePlannerViewModel.rideOrderIndex(
            forStopAt: viaDistanceAlong,
            middleDistances: middleDistances
        )
    }

    /// How far the via may sit from the routed line and still count as on
    /// it. The via was snapped to a road within 50 m, and the router snaps
    /// each leg's ends to the nearest road, so allow both.
    static let viaOnLegMeters: CLLocationDistance = 2 * snapRadiusMeters

    /// True when every leg is a drawn road line (two or more points) and the
    /// via is on one of them. A leg that came back with no line is not a
    /// road route, and a line that misses the via was not routed through it.
    /// Fuel planning must not run on either.
    static func legsAreRoadLines(
        _ legLines: [[CLLocationCoordinate2D]],
        through via: CLLocationCoordinate2D
    ) -> Bool {
        guard !legLines.isEmpty else { return false }
        guard legLines.allSatisfy({ $0.count >= 2 }) else { return false }
        return RouteGeometry.distanceFromRoute(of: via, alongPolylines: legLines) <= viaOnLegMeters
    }

    /// True when `updated` turns around to reach `via`: it rides some
    /// stretch near the via both ways, and the previous route did not, or
    /// the excursion off the previous route is a spur far longer than the
    /// straight-out detour.
    static func rejects(
        previous: [CLLocationCoordinate2D],
        updated: [CLLocationCoordinate2D],
        via: CLLocationCoordinate2D,
        viaOffRouteMeters: CLLocationDistance
    ) -> Bool {
        guard updated.count >= 2 else { return false }
        let previousOverlap = oppositeOverlap(near: via, on: previous)
        let addedReversal = oppositeOverlap(near: via, on: updated) - previousOverlap
        if addedReversal > minimumBacktrackMeters,
           addedReversal > previousOverlap * 0.25 {
            return true
        }
        return spurExceedsStraightOut(
            previous: previous,
            updated: updated,
            viaOffRouteMeters: viaOffRouteMeters
        )
    }

    // MARK: - Spur

    /// A run off the previous route that rejoins within `rejoinWindowMeters`
    /// and is longer than `detourRatioLimit` times the out-and-back.
    private static func spurExceedsStraightOut(
        previous: [CLLocationCoordinate2D],
        updated: [CLLocationCoordinate2D],
        viaOffRouteMeters: CLLocationDistance
    ) -> Bool {
        guard previous.count >= 2, updated.count >= 2 else { return false }
        let straightOut = 2 * max(viaOffRouteMeters.isFinite ? viaOffRouteMeters : 0, 1)
        let limit = detourRatioLimit * straightOut
        let origin = updated[0]
        let old = pieces(of: previous, origin: origin)
        guard !old.isEmpty else { return false }
        let index = Grid(pieces: old, cell: onRouteMeters)
        let samples = classify(
            resampled(updated, spacing: reversalSampleSpacingMeters),
            old: old,
            index: index,
            origin: origin
        )
        for run in excursions(in: samples, old: old, origin: origin) {
            let gap = abs(run.rejoinAlong - run.leaveAlong)
            guard gap <= rejoinWindowMeters else { continue }
            if run.length > limit { return true }
        }
        return false
    }

    // MARK: - Opposite overlap near the via

    /// How much of `line`, within `reversalNeighborhoodMeters` of `via`,
    /// is ridden in both directions. Each piece is counted once.
    private static func oppositeOverlap(
        near via: CLLocationCoordinate2D,
        on line: [CLLocationCoordinate2D]
    ) -> CLLocationDistance {
        // Resample so no piece is longer than `reversalSampleSpacingMeters`.
        // The neighborhood test below measures from the via to the piece, but
        // a sparse line (the stub line has 24 segments over ~280 mi) can put
        // a whole reversal inside one long piece; short pieces also keep the
        // grid lookup local to where the two passes overlap.
        let samples = resampled(line, spacing: reversalSampleSpacingMeters)
        guard samples.count >= 2 else { return 0 }
        let parts = pieces(of: samples, origin: via)
        guard parts.count >= 2 else { return 0 }
        let index = Grid(pieces: parts, cell: sameStretchMeters)
        var covered = [CLLocationDistance](repeating: 0, count: parts.count)
        for later in parts.indices {
            let piece = parts[later]
            // Distance from the via (the flat origin) to the piece itself,
            // not to its midpoint, so a long piece that runs past the via
            // still counts as near it.
            if distance(Flat(x: 0, y: 0), to: piece) > reversalNeighborhoodMeters { continue }
            // Look along the whole piece, not only around its midpoint: a
            // 150 m piece's end is ~75 m from its midpoint, past the two
            // 18 m cells the midpoint lookup reaches.
            for earlier in index.neighbors(along: piece, radius: 2) where earlier < later {
                let overlap = oppositeOverlap(parts[earlier], piece)
                guard overlap > 0 else { continue }
                covered[earlier] = max(covered[earlier], overlap)
                covered[later] = max(covered[later], overlap)
            }
        }
        return covered.reduce(0, +)
    }

    /// Length of `b` that lies back along `a`, when the two pieces run
    /// opposite directions and sit on the same stretch. Zero otherwise.
    private static func oppositeOverlap(_ a: Piece, _ b: Piece) -> CLLocationDistance {
        guard a.length > 1, b.length > 1 else { return 0 }
        let cos = (a.dx * b.dx + a.dy * b.dy) / (a.length * b.length)
        guard cos <= -0.85 else { return 0 }
        guard closest(a, b) <= sameStretchMeters else { return 0 }
        let ux = a.dx / a.length
        let uy = a.dy / a.length
        let b0 = (b.ax - a.ax) * ux + (b.ay - a.ay) * uy
        let b1 = (b.bx - a.ax) * ux + (b.by - a.ay) * uy
        let lo = max(0, min(b0, b1))
        let hi = min(a.length, max(b0, b1))
        return max(0, hi - lo)
    }

    private static func closest(_ a: Piece, _ b: Piece) -> Double {
        min(
            distance(Flat(x: a.ax, y: a.ay), to: b),
            distance(Flat(x: a.bx, y: a.by), to: b),
            distance(Flat(x: b.ax, y: b.ay), to: a),
            distance(Flat(x: b.bx, y: b.by), to: a),
            distance(Flat(x: (a.ax + a.bx) / 2, y: (a.ay + a.by) / 2), to: b)
        )
    }

    private static func distance(_ point: Flat, to piece: Piece) -> Double {
        var t = 0.0
        let len2 = piece.dx * piece.dx + piece.dy * piece.dy
        if len2 > 0 {
            t = ((point.x - piece.ax) * piece.dx + (point.y - piece.ay) * piece.dy) / len2
            t = min(1, max(0, t))
        }
        let dx = point.x - (piece.ax + t * piece.dx)
        let dy = point.y - (piece.ay + t * piece.dy)
        return hypot(dx, dy)
    }

    // MARK: - Flat projection

    private struct Flat {
        var x: Double
        var y: Double
    }

    private struct Piece {
        var ax: Double
        var ay: Double
        var bx: Double
        var by: Double
        var dx: Double
        var dy: Double
        var length: Double
        var cumulative: Double
    }

    private struct Cell: Hashable {
        var x: Int
        var y: Int
    }

    private struct Sample {
        var coordinate: CLLocationCoordinate2D
        var off: Double
        var alongOld: Double
    }

    private struct Excursion {
        var length: Double
        var leaveAlong: Double
        var rejoinAlong: Double
    }

    /// Local meters around `origin`. Accurate at the scale of a road
    /// corridor; the via checks only compare points near each other.
    private static func flat(
        _ coordinate: CLLocationCoordinate2D,
        origin: CLLocationCoordinate2D
    ) -> Flat {
        let latScale = 111_320.0
        let lonScale = latScale * cos(origin.latitude * .pi / 180)
        return Flat(
            x: (coordinate.longitude - origin.longitude) * lonScale,
            y: (coordinate.latitude - origin.latitude) * latScale
        )
    }

    private static func thinned(
        _ coordinates: [CLLocationCoordinate2D],
        minimum: CLLocationDistance
    ) -> [CLLocationCoordinate2D] {
        guard let first = coordinates.first else { return [] }
        var kept = [first]
        for coordinate in coordinates.dropFirst() {
            if meters(kept[kept.count - 1], coordinate) >= minimum {
                kept.append(coordinate)
            }
        }
        if let last = coordinates.last, meters(kept[kept.count - 1], last) > 1 {
            kept.append(last)
        }
        return kept
    }

    /// Spacing of the points the reversal and spur checks sample the line
    /// at. Well under `reversalNeighborhoodMeters`, and small enough that a
    /// there-and-back of `minimumBacktrackMeters` spans several samples.
    static let reversalSampleSpacingMeters: CLLocationDistance = 150

    /// `line` thinned to at least 20 m between points and then split so no
    /// segment is longer than `spacing`. The result does not depend on how
    /// many vertices the router put on the line: a 2-point straight line and
    /// a 3,000-point road line give the same samples along the same path.
    private static func resampled(
        _ coordinates: [CLLocationCoordinate2D],
        spacing: CLLocationDistance
    ) -> [CLLocationCoordinate2D] {
        let thin = thinned(coordinates, minimum: 20)
        guard thin.count >= 2, spacing > 0 else { return thin }
        var result: [CLLocationCoordinate2D] = [thin[0]]
        for index in 1..<thin.count {
            let a = thin[index - 1]
            let b = thin[index]
            let length = meters(a, b)
            let steps = Int((length / spacing).rounded(.up))
            if steps > 1 {
                for step in 1..<steps {
                    let t = Double(step) / Double(steps)
                    result.append(CLLocationCoordinate2D(
                        latitude: a.latitude + (b.latitude - a.latitude) * t,
                        longitude: a.longitude + (b.longitude - a.longitude) * t
                    ))
                }
            }
            result.append(b)
        }
        return result
    }

    private static func pieces(
        of coordinates: [CLLocationCoordinate2D],
        origin: CLLocationCoordinate2D
    ) -> [Piece] {
        var result: [Piece] = []
        var cumulative = 0.0
        for index in 1..<coordinates.count {
            let a = flat(coordinates[index - 1], origin: origin)
            let b = flat(coordinates[index], origin: origin)
            let dx = b.x - a.x
            let dy = b.y - a.y
            let length = hypot(dx, dy)
            guard length > 0.5 else { continue }
            result.append(Piece(
                ax: a.x, ay: a.y, bx: b.x, by: b.y,
                dx: dx, dy: dy, length: length, cumulative: cumulative
            ))
            cumulative += length
        }
        return result
    }

    private static func cells(from a: Flat, to b: Flat, size: Double) -> [Cell] {
        var seen: [Cell] = []
        var known = Set<Cell>()
        let steps = max(1, Int((hypot(b.x - a.x, b.y - a.y) / size).rounded(.up)))
        for step in 0...steps {
            let t = Double(step) / Double(steps)
            let stepped = Cell(
                x: Int(floor((a.x + (b.x - a.x) * t) / size)),
                y: Int(floor((a.y + (b.y - a.y) * t) / size))
            )
            if known.insert(stepped).inserted { seen.append(stepped) }
        }
        return seen
    }

    private struct Grid {
        var pieces: [Piece]
        var cell: Double
        var buckets: [Cell: [Int]]

        init(pieces: [Piece], cell: Double) {
            self.pieces = pieces
            self.cell = cell
            var buckets: [Cell: [Int]] = [:]
            for (index, piece) in pieces.enumerated() {
                let crossed = RoadPick.cells(
                    from: Flat(x: piece.ax, y: piece.ay),
                    to: Flat(x: piece.bx, y: piece.by),
                    size: cell
                )
                for key in crossed {
                    buckets[key, default: []].append(index)
                }
            }
            self.buckets = buckets
        }

        func neighbors(of point: Flat, radius: Int) -> [Int] {
            let cx = Int(floor(point.x / cell))
            let cy = Int(floor(point.y / cell))
            var hits: [Int] = []
            var seen = Set<Int>()
            for dx in -radius...radius {
                for dy in -radius...radius {
                    for index in buckets[Cell(x: cx + dx, y: cy + dy)] ?? [] {
                        if seen.insert(index).inserted { hits.append(index) }
                    }
                }
            }
            return hits
        }

        /// Every piece stored in a cell within `radius` cells of any cell
        /// the given piece crosses.
        func neighbors(along piece: Piece, radius: Int) -> [Int] {
            var hits: [Int] = []
            var seen = Set<Int>()
            let crossed = RoadPick.cells(
                from: Flat(x: piece.ax, y: piece.ay),
                to: Flat(x: piece.bx, y: piece.by),
                size: cell
            )
            for base in crossed {
                for dx in -radius...radius {
                    for dy in -radius...radius {
                        for index in buckets[Cell(x: base.x + dx, y: base.y + dy)] ?? [] {
                            if seen.insert(index).inserted { hits.append(index) }
                        }
                    }
                }
            }
            return hits
        }
    }

    private static func classify(
        _ coordinates: [CLLocationCoordinate2D],
        old: [Piece],
        index: Grid,
        origin: CLLocationCoordinate2D
    ) -> [Sample] {
        coordinates.map { coordinate in
            let point = flat(coordinate, origin: origin)
            var best = (off: Double.infinity, along: 0.0)
            for pieceIndex in index.neighbors(of: point, radius: 3) {
                let piece = old[pieceIndex]
                var t = 0.0
                let len2 = piece.dx * piece.dx + piece.dy * piece.dy
                if len2 > 0 {
                    t = ((point.x - piece.ax) * piece.dx + (point.y - piece.ay) * piece.dy) / len2
                    t = min(1, max(0, t))
                }
                let dx = point.x - (piece.ax + t * piece.dx)
                let dy = point.y - (piece.ay + t * piece.dy)
                let off = hypot(dx, dy)
                if off < best.off {
                    best = (off, piece.cumulative + t * piece.length)
                }
            }
            if best.off == .infinity {
                best = projection(of: coordinate, onto: old, origin: origin)
            }
            return Sample(coordinate: coordinate, off: best.off, alongOld: best.along)
        }
    }

    private static func projection(
        of coordinate: CLLocationCoordinate2D,
        onto pieces: [Piece],
        origin: CLLocationCoordinate2D
    ) -> (off: Double, along: Double) {
        let point = flat(coordinate, origin: origin)
        var best = (off: Double.infinity, along: 0.0)
        for piece in pieces {
            var t = 0.0
            let len2 = piece.dx * piece.dx + piece.dy * piece.dy
            if len2 > 0 {
                t = ((point.x - piece.ax) * piece.dx + (point.y - piece.ay) * piece.dy) / len2
                t = min(1, max(0, t))
            }
            let dx = point.x - (piece.ax + t * piece.dx)
            let dy = point.y - (piece.ay + t * piece.dy)
            let off = hypot(dx, dy)
            if off < best.off {
                best = (off, piece.cumulative + t * piece.length)
            }
        }
        return best
    }

    private static func excursions(
        in samples: [Sample],
        old: [Piece],
        origin: CLLocationCoordinate2D
    ) -> [Excursion] {
        var runs: [Excursion] = []
        var current: [Sample] = []
        var leave = 0.0
        func close(_ rejoin: Double) {
            guard current.count >= 2 else {
                current = []
                return
            }
            var length = 0.0
            for index in 1..<current.count {
                length += meters(current[index - 1].coordinate, current[index].coordinate)
            }
            runs.append(Excursion(length: length, leaveAlong: leave, rejoinAlong: rejoin))
            current = []
        }
        for (index, sample) in samples.enumerated() {
            if sample.off > onRouteMeters {
                if current.isEmpty {
                    leave = index > 0 ? samples[index - 1].alongOld : sample.alongOld
                    if index > 0 { current.append(samples[index - 1]) }
                }
                current.append(sample)
            } else if !current.isEmpty {
                current.append(sample)
                close(sample.alongOld)
            }
        }
        if !current.isEmpty, let last = current.last {
            let rejoin = projection(of: last.coordinate, onto: old, origin: origin).along
            close(rejoin)
        }
        return runs
    }
}
