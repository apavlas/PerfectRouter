import Foundation
import Observation

/// One turn in the ride-assistant conversation.
struct RideAssistantMessage: Identifiable, Equatable, Sendable {
    enum Role: String, Sendable {
        case user
        case assistant
    }

    let id: UUID
    var role: Role
    var text: String

    init(id: UUID = UUID(), role: Role, text: String) {
        self.id = id
        self.role = role
        self.text = text
    }
}

/// How the assistant reaches a model. An empty `apiKey` means "answer on-device
/// from the current ride snapshot" — the local/dev path when no secret is set.
struct RideAssistantConfig: Equatable, Sendable {
    var apiKey: String
    var baseURL: String
    var model: String

    var usesLiveModel: Bool {
        !apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static let defaultBaseURL = "https://api.openai.com/v1"
    static let defaultModel = "gpt-4o-mini"

    /// Reads Settings, then process environment, then Info.plist. Later sources
    /// only fill in blanks so a key pasted in Settings always wins.
    static func current(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> RideAssistantConfig {
        // Key names match `AppSettings.Keys` so this file stays Foundation-only.
        let storedKey = defaults.string(forKey: "settings.assistantAPIKey") ?? ""
        let envKey = environment["PERFECTROUTER_OPENAI_API_KEY"]
            ?? environment["OPENAI_API_KEY"]
            ?? ""
        let plistKey = infoDictionary?["PERFECTROUTER_OPENAI_API_KEY"] as? String ?? ""

        let storedBase = defaults.string(forKey: "settings.assistantBaseURL") ?? ""
        let envBase = environment["PERFECTROUTER_OPENAI_BASE_URL"] ?? ""

        let storedModel = defaults.string(forKey: "settings.assistantModel") ?? ""
        let envModel = environment["PERFECTROUTER_OPENAI_MODEL"] ?? ""

        return RideAssistantConfig(
            apiKey: firstNonEmpty(storedKey, envKey, plistKey),
            baseURL: firstNonEmpty(storedBase, envBase, defaultBaseURL),
            model: firstNonEmpty(storedModel, envModel, defaultModel)
        )
    }

    private static func firstNonEmpty(_ values: String...) -> String {
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return ""
    }
}

enum RideAssistantError: LocalizedError, Equatable {
    case emptyQuestion
    case invalidURL(String)
    case httpStatus(Int, String)
    case emptyReply
    case transport(String)

    var errorDescription: String? {
        switch self {
        case .emptyQuestion:
            return "Type a question about this ride first."
        case .invalidURL(let value):
            return "The assistant API URL isn't valid: \(value)"
        case .httpStatus(let code, let message):
            if code == 401 || code == 403 {
                return "The API key was rejected (\(code)). Check it in Settings → Ride Assistant."
            }
            return message.isEmpty ? "The assistant API returned HTTP \(code)." : message
        case .emptyReply:
            return "The assistant API returned an empty reply."
        case .transport(let message):
            return "Couldn't reach the assistant API: \(message)"
        }
    }
}

/// Builds a PerfectRouter-grounded prompt, answers on-device when no key is
/// configured, and otherwise calls an OpenAI-compatible Chat Completions API.
enum RideAssistantService {

    static let temperature = 0.3
    static let maxOutputTokens = 600

    /// System instructions plus a snapshot of the ride the rider is planning.
    static func systemPrompt(for context: RideContext) -> String {
        """
        You are PerfectRouter's ride assistant — not a generic chatbot.

        PerfectRouter is a motorcycle trip planner. Riders plot multi-stop rides on a map, get fuel / food / coffee / scenic / sights suggestions along the route, plan fuel stops from their tank range, check rain along the ride, pick hotels for each Evening, save and share rides, and hand off to Apple or Google Maps for turn-by-turn.

        How the app works (use this when the rider asks how to do something):
        - Add a destination with the search field on Plan Ride, or long-press the map to drop a start.
        - Category chips on the map (Gas, Food, Coffee, Scenic, Sights) show suggested stops along the current route. Tap a pin or a row to add it. Recommended fuel stops and hotels are checked, then applied.
        - The Tank range slider sets tank range for this ride; green pump pins are the auto-recommended fuel stops (planned with a ~15% reserve).
        - Route style is Fastest, Avoid Highways, Scenic, or Twisty (Twisty is Pro).
        - Navigate sends the ride to Apple Maps, or Google Maps if it is installed. That also logs the ride in Ride History (Pro).
        - Bookmark saves the ride on this device; Share sends a perfectrouter:// link another rider can open.

        Answer using the current-ride snapshot below. If the snapshot doesn't have the fact, say so and tell the rider how to get it in the app. Stay concise — this is glanced at on a phone, often in gloves. Distances use the same unit as the rest of the app (miles or kilometers). Do not invent gas stations, weather, or mileages that are not in the snapshot. If asked something unrelated to riding or PerfectRouter, briefly decline and offer ride help instead.

        Current ride snapshot:
        \(contextBlock(for: context))
        """
    }

    /// Human-readable snapshot injected into the system prompt (and used by
    /// on-device answers so both paths share the same facts).
    static func contextBlock(for context: RideContext) -> String {
        var lines: [String] = []

        if context.waypoints.isEmpty {
            lines.append("- Stops: none yet. The rider hasn't set a start and a destination.")
        } else {
            lines.append("- Stops (\(context.waypoints.count)): \(context.waypoints.joined(separator: " → "))")
        }

        if context.isCalculating {
            lines.append("- Route: still calculating.")
        } else if let miles = context.distanceMiles {
            var route = "- Route: \(formatDistance(miles: miles, usesMetric: context.usesMetric))"
            if let seconds = context.durationSeconds {
                route += ", about \(formatDuration(seconds))"
            }
            lines.append(route)
        } else if context.hasPlannedRide {
            lines.append("- Route: start and destination are set, but no polyline yet.")
        } else {
            lines.append("- Route: not calculated. Need at least two stops.")
        }

        lines.append("- Route style: \(context.routeStyle)")
        lines.append("- Tank range: \(formatDistance(miles: context.fuelRangeMiles, usesMetric: context.usesMetric))")

        if context.recommendedFuelStops.isEmpty && context.isSearchingGas {
            lines.append("- Recommended fuel stops: still searching along the route.")
        } else if context.recommendedFuelStops.isEmpty {
            if let miles = context.distanceMiles, miles <= context.fuelRangeMiles {
                lines.append("- Recommended fuel stops: none needed; the ride fits in one tank.")
            } else if context.hasPlannedRide {
                lines.append("- Recommended fuel stops: none selected.")
            } else {
                lines.append("- Recommended fuel stops: none (no route yet).")
            }
        } else {
            let stops = context.recommendedFuelStops.map { describeStop($0, usesMetric: context.usesMetric) }.joined(separator: "; ")
            lines.append("- Recommended fuel stops: \(stops)")
        }

        if context.hasFuelGap {
            lines.append("- Fuel gap: yes — a stretch of this route has no gas station within tank range.")
        } else {
            lines.append("- Fuel gap: no")
        }

        lines.append("- Gas stations found on route: \(context.gasStationCount)")

        if context.isCheckingWeather {
            lines.append("- Weather: still checking.")
        } else if let warning = context.rainWarning, !warning.isEmpty {
            lines.append("- Weather: \(warning)")
        } else if context.hasPlannedRide {
            lines.append("- Weather: no rain warning (either rain is unlikely or WeatherKit wasn't available).")
        } else {
            lines.append("- Weather: unknown until a route is planned.")
        }

        lines.append("- Stop category being browsed: \(context.selectedCategory)")
        if context.suggestedStops.isEmpty {
            lines.append("- Suggested \(context.selectedCategory.lowercased()) stops: none listed right now.")
        } else {
            let stops = context.suggestedStops.prefix(8).map { describeStop($0, usesMetric: context.usesMetric) }.joined(separator: "; ")
            lines.append("- Suggested \(context.selectedCategory.lowercased()) stops: \(stops)")
        }

        if context.savedRouteNames.isEmpty {
            lines.append("- Saved routes on this device: none")
        } else {
            lines.append("- Saved routes: \(context.savedRouteNames.prefix(8).joined(separator: ", "))")
        }

        if context.recentRideNames.isEmpty {
            lines.append("- Recent rides opened in Maps: none")
        } else {
            lines.append("- Recent rides: \(context.recentRideNames.prefix(8).joined(separator: ", "))")
        }

        if let error = context.errorMessage, !error.isEmpty {
            lines.append("- Planner error: \(error)")
        }

        return lines.joined(separator: "\n")
    }

    /// On-device answers grounded in `context`. Used when no API key is
    /// configured, and as the Linux/dev path for trying the feature.
    static func localAnswer(question: String, context: RideContext) -> String {
        let q = question.lowercased()

        if matches(q, ["fuel", "gas", "petrol", "tank", "refuel", "fill up"]) {
            return fuelAnswer(context)
        }
        if matches(q, ["rain", "weather", "wet", "storm"]) {
            return weatherAnswer(context)
        }
        if matches(q, ["food", "coffee", "scenic", "sights", "restaurant", "eat", "lunch", "suggest", "stop along"]) {
            return suggestionsAnswer(context)
        }
        if matches(q, ["saved", "bookmark", "history", "past ride", "last ride"]) {
            return historyAnswer(context)
        }
        if matches(q, ["maps", "navigate", "navigation", "google maps", "apple maps", "share"]) {
            return mapsAnswer(context)
        }
        if matches(q, ["summarize", "summary", "how far", "how long", "distance", "duration", "this ride", "this route", "my route", "my ride"]) {
            return summaryAnswer(context)
        }
        if matches(q, ["how do i", "how to", "what can", "what does perfectrouter", "using the app", "plan a ride", "plan a trip"]) {
            return helpAnswer()
        }
        return defaultAnswer(context)
    }

    /// Asks a live OpenAI-compatible model when `config` has a key; otherwise
    /// returns `localAnswer`.
    static func answer(
        question: String,
        history: [RideAssistantMessage] = [],
        context: RideContext,
        config: RideAssistantConfig,
        session: URLSession = .shared
    ) async throws -> String {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RideAssistantError.emptyQuestion }

        if !config.usesLiveModel {
            return localAnswer(question: trimmed, context: context)
        }

        return try await completeLive(
            question: trimmed,
            history: history,
            context: context,
            config: config,
            session: session
        )
    }

    static func completionsEndpoint(from baseURL: String) -> URL? {
        let trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let root = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let resolved = root.isEmpty ? RideAssistantConfig.defaultBaseURL : root
        if resolved.hasSuffix("chat/completions") {
            return URL(string: resolved)
        }
        return URL(string: resolved + "/chat/completions")
    }

    // MARK: - Live model

    private static func completeLive(
        question: String,
        history: [RideAssistantMessage],
        context: RideContext,
        config: RideAssistantConfig,
        session: URLSession
    ) async throws -> String {
        guard let url = completionsEndpoint(from: config.baseURL) else {
            throw RideAssistantError.invalidURL(config.baseURL)
        }

        var messages: [[String: String]] = [
            ["role": "system", "content": systemPrompt(for: context)],
        ]
        for turn in history.suffix(10) {
            messages.append(["role": turn.role.rawValue, "content": turn.text])
        }
        messages.append(["role": "user", "content": question])

        let body: [String: Any] = [
            "model": config.model,
            "temperature": temperature,
            "max_tokens": maxOutputTokens,
            "messages": messages,
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw RideAssistantError.transport(error.localizedDescription)
        }

        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let decoded = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        if status == 200 {
            let choices = decoded?["choices"] as? [[String: Any]]
            let message = choices?.first?["message"] as? [String: Any]
            let content = (message?["content"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !content.isEmpty else { throw RideAssistantError.emptyReply }
            return content
        }

        let apiMessage = ((decoded?["error"] as? [String: Any])?["message"] as? String) ?? ""
        throw RideAssistantError.httpStatus(status, apiMessage)
    }

    // MARK: - On-device answers

    private static func helpAnswer() -> String {
        """
        Plan a ride on the map sheet:

        1. Search for a destination (or long-press the map to drop a start if you don't have a GPS fix).
        2. PerfectRouter routes from your current location to that place. Add more stops from the suggested pins or search.
        3. Set tank range with the Tank range slider — green pumps are the recommended fill-ups. Check them, then Apply.
        4. Use the Gas / Food / Coffee / Scenic / Sights chips to browse stops along the route.
        5. Navigate when you're ready to ride. Bookmark saves it; Share sends a link.

        Ask me about this ride's distance, fuel, weather, or suggested stops once you've plotted one.
        """
    }

    private static func summaryAnswer(_ context: RideContext) -> String {
        guard context.hasPlannedRide else {
            return "There's no ride to summarize yet. Search for a destination on Plan Ride — PerfectRouter will route from your current location (or drop a start with a long-press)."
        }

        var parts: [String] = ["This ride is \(context.waypoints.joined(separator: " → "))."]
        if context.isCalculating {
            parts.append("The route is still calculating.")
        } else if let miles = context.distanceMiles {
            var stats = "That's \(formatDistance(miles: miles, usesMetric: context.usesMetric))"
            if let seconds = context.durationSeconds {
                stats += " and about \(formatDuration(seconds))"
            }
            stats += "."
            parts.append(stats)
        }
        return parts.joined(separator: " ")
    }

    private static func fuelAnswer(_ context: RideContext) -> String {
        var parts: [String] = ["Your tank range for this ride is \(formatDistance(miles: context.fuelRangeMiles, usesMetric: context.usesMetric))."]

        guard context.hasPlannedRide else {
            parts.append("Plot a start and destination and I'll recommend fill-ups along the route — green pump pins, one per tank with a small reserve.")
            return parts.joined(separator: " ")
        }

        if context.isCalculating {
            parts.append("Waiting on the route before fuel stops can be planned.")
            return parts.joined(separator: " ")
        }

        if let miles = context.distanceMiles, miles <= context.fuelRangeMiles {
            parts.append("This ride is \(formatDistance(miles: miles, usesMetric: context.usesMetric)), so it fits in one tank — no fuel stop is required.")
            return parts.joined(separator: " ")
        }

        if context.isSearchingGas && context.recommendedFuelStops.isEmpty {
            parts.append("Still searching for gas along the route. Ask again in a moment for recommended fill-ups.")
            return parts.joined(separator: " ")
        }

        if context.recommendedFuelStops.isEmpty {
            parts.append("No recommended fuel stop has been picked yet.")
        } else {
            let listed = context.recommendedFuelStops.enumerated().map { index, stop in
                "Fuel stop \(index + 1): \(describeStop(stop, usesMetric: context.usesMetric))"
            }.joined(separator: ". ")
            parts.append("Recommended: \(listed).")
        }

        if context.hasFuelGap {
            parts.append("There's a stretch with no gas station within range — consider another path, a shorter hop, or bumping tank range if that's realistic.")
        }

        if context.gasStationCount > 0 {
            parts.append("\(context.gasStationCount) stations were found along the route; you can tap any of them on the map or in the Gas list.")
        }

        return parts.joined(separator: " ")
    }

    private static func weatherAnswer(_ context: RideContext) -> String {
        if context.isCheckingWeather {
            return "Still checking WeatherKit along the route. Rain warnings show on Plan Ride when the chance is 30% or more at the time you'd be passing through."
        }
        if let warning = context.rainWarning, !warning.isEmpty {
            return warning
        }
        if context.hasPlannedRide {
            return "No rain warning on this ride — either the chance stays under 30% along your path, or weather data wasn't available. Packing a light rain layer is still reasonable on a motorcycle."
        }
        return "Weather is checked along a calculated route. Add a destination first, then ask again — PerfectRouter samples the ride and flags rain at the time you'd pass through."
    }

    private static func suggestionsAnswer(_ context: RideContext) -> String {
        guard context.hasPlannedRide else {
            return "Suggested stops show up after you have a route. Add a destination, then use the Gas, Food, Coffee, Scenic, or Sights chips on the map. Tap a pin to add it before the destination."
        }
        if context.suggestedStops.isEmpty {
            return "No \(context.selectedCategory.lowercased()) stops are listed for this route right now. Try another category chip, or search for a specific place to add it by hand."
        }
        let listed = context.suggestedStops.prefix(5).map { describeStop($0, usesMetric: context.usesMetric) }.joined(separator: "; ")
        return "Browsing \(context.selectedCategory.lowercased()) along this ride. Nearby picks: \(listed). Tap one on the map or in the list to add it as a stop."
    }

    private static func historyAnswer(_ context: RideContext) -> String {
        var parts: [String] = []
        if context.savedRouteNames.isEmpty {
            parts.append("No saved routes on this device yet. Use the bookmark on Plan Ride to keep one.")
        } else {
            parts.append("Saved routes: \(context.savedRouteNames.prefix(8).joined(separator: ", ")). Tap one on Plan Ride to reload it.")
        }
        if context.recentRideNames.isEmpty {
            parts.append("Ride History is empty until you Navigate.")
        } else {
            parts.append("Recent rides sent to Maps: \(context.recentRideNames.prefix(8).joined(separator: ", ")).")
        }
        return parts.joined(separator: " ")
    }

    private static func mapsAnswer(_ context: RideContext) -> String {
        guard context.hasPlannedRide else {
            return "Navigate is available once a route is plotted. PerfectRouter plans the ride; Apple Maps (or Google Maps, if installed) does turn-by-turn. Sharing a route sends a perfectrouter:// link another rider can open."
        }
        return "This ride is ready to hand off. Navigate on Plan Ride sends \(context.waypoints.first ?? "start") → \(context.waypoints.last ?? "destination") to Apple Maps, or Google Maps if you have it. That also logs the ride in History. Share Route sends a link that reloads these stops in PerfectRouter."
    }

    private static func defaultAnswer(_ context: RideContext) -> String {
        var parts = [summaryAnswer(context)]
        if context.hasPlannedRide {
            parts.append("I can also talk through fuel stops, weather, suggested \(context.selectedCategory.lowercased()) stops, or how to open this in Maps.")
        } else {
            parts.append("Ask how to plan a ride, or about fuel planning and stop types.")
        }
        parts.append("This is the on-device assistant (no API key in Settings). Add an OpenAI-compatible key under Settings → Ride Assistant for live model answers, still grounded in this same ride snapshot.")
        return parts.joined(separator: " ")
    }

    // MARK: - Formatting

    /// Rider-facing distance from a stored miles value.
    static func formatDistance(miles: Double, usesMetric: Bool) -> String {
        let display = usesMetric ? miles * AppSettings.kilometersPerMile : miles
        let unit = usesMetric ? "km" : "mi"
        if display < 10 {
            return String(format: "%.1f \(unit)", display)
        }
        return "\(Int(display.rounded())) \(unit)"
    }

    /// Miles-only formatter used by tests and the Linux self-test contract.
    static func formatMiles(_ miles: Double) -> String {
        formatDistance(miles: miles, usesMetric: false)
    }

    static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        if hours > 0 {
            return "\(hours)h \(minutes)m"
        }
        return "\(minutes) min"
    }

    private static func describeStop(_ stop: RideContext.Stop, usesMetric: Bool) -> String {
        var text = stop.name
        if let miles = stop.milesFromStart {
            text += " (~\(formatDistance(miles: miles, usesMetric: usesMetric)) in)"
        }
        return text
    }

    /// Word-start match so "gas" does not fire inside "Las Vegas" and "eat"
    /// does not fire inside "great", while inflections like raining,
    /// restaurants, gasoline, and suggested still route.
    static func matches(_ question: String, _ keywords: [String]) -> Bool {
        keywords.contains { keyword in
            if keyword.contains(" ") {
                return question.contains(keyword)
            }
            let escaped = NSRegularExpression.escapedPattern(for: keyword)
            return question.range(of: "\\b\(escaped)[a-z]*\\b", options: .regularExpression) != nil
        }
    }
}

/// Owns the chat transcript shown in `RideAssistantView`.
@MainActor
@Observable
final class RideAssistantSession {
    var messages: [RideAssistantMessage] = []
    var input = ""
    var isThinking = false
    var errorMessage: String?

    /// Caption under the title so the rider knows which path will answer.
    var sourceCaption: String {
        let config = RideAssistantConfig.current()
        if config.usesLiveModel {
            return "Live answers via \(config.model), using this ride as context."
        }
        return "On-device answers from this ride. Add an API key in Settings for a live model."
    }

    func send(question: String? = nil, context: RideContext) async {
        let text = (question ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isThinking else { return }

        input = ""
        errorMessage = nil
        let userTurn = RideAssistantMessage(role: .user, text: text)
        messages.append(userTurn)
        isThinking = true
        defer { isThinking = false }

        do {
            let reply = try await RideAssistantService.answer(
                question: text,
                history: Array(messages.dropLast()),
                context: context,
                config: RideAssistantConfig.current()
            )
            messages.append(RideAssistantMessage(role: .assistant, text: reply))
        } catch {
            errorMessage = error.localizedDescription
            messages.removeAll { $0.id == userTurn.id }
            input = Self.inputAfterFailedSend(currentInput: input, failedQuestion: text)
        }
    }

    /// Restores the failed question only when the composer is still empty, so a
    /// follow-up typed while the request was in flight is not overwritten.
    nonisolated static func inputAfterFailedSend(currentInput: String, failedQuestion: String) -> String {
        currentInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? failedQuestion : currentInput
    }
}
