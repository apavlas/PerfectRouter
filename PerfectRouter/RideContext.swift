import Foundation

/// A MapKit-free snapshot of the current ride, plus light app history, that
/// the ride assistant can reason over. Distances match the rest of
/// PerfectRouter: stored as miles, shown in the rider's locale unit.
struct RideContext: Equatable, Sendable {

    /// A named place along the ride, with an optional distance from the start.
    struct Stop: Equatable, Sendable {
        var name: String
        var milesFromStart: Double?
        var category: String?
    }

    /// Ordered waypoint names (first = start, last = destination).
    var waypoints: [String]
    /// Total planned distance, once a route has been calculated.
    var distanceMiles: Double?
    var durationSeconds: Double?
    var isCalculating: Bool
    /// True while the corridor gas search is still in flight.
    var isSearchingGas: Bool = false
    /// Tank range currently set on the Plan Ride slider.
    var fuelRangeMiles: Double
    var recommendedFuelStops: [Stop]
    var hasFuelGap: Bool
    /// Rider-facing rain warning already computed by WeatherKit, if any.
    var rainWarning: String?
    var isCheckingWeather: Bool
    var selectedCategory: String
    var suggestedStops: [Stop]
    var gasStationCount: Int
    var savedRouteNames: [String]
    var recentRideNames: [String]
    var errorMessage: String?
    /// Fastest, Avoid Highways, Scenic, or Twisty.
    var routeStyle: String = "Fastest"
    /// Whether rider-facing distances in this snapshot are kilometers.
    var usesMetric: Bool = false

    /// True once the rider has a start and a destination.
    var hasPlannedRide: Bool { waypoints.count >= 2 }

    /// Suggested prompts that fit whatever the rider is looking at right now.
    var suggestedQuestions: [String] {
        if !hasPlannedRide {
            return [
                "How do I plan a ride?",
                "How does fuel planning work?",
                "What kinds of stops can PerfectRouter suggest?",
            ]
        }
        var questions = [
            "Summarize this ride",
            "Where should I stop for fuel?",
        ]
        if rainWarning != nil {
            questions.append("Do I need rain gear?")
        } else {
            questions.append("What's the weather looking like on this ride?")
        }
        questions.append("Any good \(selectedCategory.lowercased()) stops along this route?")
        return questions
    }
}
