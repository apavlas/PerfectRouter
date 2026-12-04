import CoreLocation
import XCTest
@testable import PerfectRouter

/// Ask PerfectRouter: ride-grounded prompt, on-device answers, and
/// OpenAI-compatible Chat Completions wiring. No live network.
final class RideAssistantTests: XCTestCase {

    private let sample = RideContext(
        waypoints: ["Current Location", "Atlanta, GA"],
        distanceMiles: 145,
        durationSeconds: 2.5 * 3600,
        isCalculating: false,
        fuelRangeMiles: 100,
        recommendedFuelStops: [
            RideContext.Stop(name: "Shell on I-20", milesFromStart: 90, category: "Gas"),
        ],
        hasFuelGap: false,
        rainWarning: "40% chance of rain along your route (around 80 mi from start). Pack rain gear.",
        isCheckingWeather: false,
        selectedCategory: "Food",
        suggestedStops: [
            RideContext.Stop(name: "The Varsity", milesFromStart: 140, category: "Food"),
            RideContext.Stop(name: "Mary Mac's Tea Room", milesFromStart: 142, category: "Food"),
        ],
        gasStationCount: 12,
        savedRouteNames: ["Augusta → Savannah"],
        recentRideNames: ["Current Location → Atlanta, GA"],
        errorMessage: nil,
        routeStyle: "Fastest",
        usesMetric: false
    )

    private let empty = RideContext(
        waypoints: [],
        distanceMiles: nil,
        durationSeconds: nil,
        isCalculating: false,
        fuelRangeMiles: 100,
        recommendedFuelStops: [],
        hasFuelGap: false,
        rainWarning: nil,
        isCheckingWeather: false,
        selectedCategory: "Gas",
        suggestedStops: [],
        gasStationCount: 0,
        savedRouteNames: [],
        recentRideNames: [],
        errorMessage: nil
    )

    func testFormatters() {
        XCTAssertEqual(RideAssistantService.formatMiles(9.4), "9.4 mi")
        XCTAssertEqual(RideAssistantService.formatMiles(145.2), "145 mi")
        // 9.4 mi is 15.13 km; same rule as miles: one decimal under 10, whole units at 10+.
        XCTAssertEqual(RideAssistantService.formatDistance(miles: 9.4, usesMetric: true), "15 km")
        XCTAssertEqual(RideAssistantService.formatDuration(2.5 * 3600), "2h 30m")
        XCTAssertEqual(RideAssistantService.formatDuration(45 * 60), "45 min")
    }

    func testCompletionsEndpoint() {
        XCTAssertEqual(
            RideAssistantService.completionsEndpoint(from: "")?.absoluteString,
            "https://api.openai.com/v1/chat/completions"
        )
        XCTAssertEqual(
            RideAssistantService.completionsEndpoint(from: "http://127.0.0.1:11434/v1")?.absoluteString,
            "http://127.0.0.1:11434/v1/chat/completions"
        )
        XCTAssertEqual(
            RideAssistantService.completionsEndpoint(from: "https://example.com/v1/chat/completions")?.absoluteString,
            "https://example.com/v1/chat/completions"
        )
    }

    func testConfigPriority() {
        let suite = "RideAssistantConfigTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("sk-settings", forKey: AppSettings.Keys.assistantAPIKey)
        var cfg = RideAssistantConfig.current(
            defaults: defaults,
            environment: [
                "OPENAI_API_KEY": "sk-env",
                "PERFECTROUTER_OPENAI_API_KEY": "sk-pr",
            ],
            infoDictionary: ["PERFECTROUTER_OPENAI_API_KEY": "sk-plist"]
        )
        XCTAssertEqual(cfg.apiKey, "sk-settings")

        defaults.removeObject(forKey: AppSettings.Keys.assistantAPIKey)
        cfg = RideAssistantConfig.current(
            defaults: defaults,
            environment: [
                "OPENAI_API_KEY": "sk-env",
                "PERFECTROUTER_OPENAI_API_KEY": "sk-pr",
            ]
        )
        XCTAssertEqual(cfg.apiKey, "sk-pr")

        cfg = RideAssistantConfig.current(
            defaults: defaults,
            environment: ["OPENAI_API_KEY": "sk-env"]
        )
        XCTAssertEqual(cfg.apiKey, "sk-env")

        cfg = RideAssistantConfig.current(
            defaults: defaults,
            environment: [:],
            infoDictionary: ["PERFECTROUTER_OPENAI_API_KEY": "sk-plist"]
        )
        XCTAssertEqual(cfg.apiKey, "sk-plist")

        cfg = RideAssistantConfig.current(defaults: defaults, environment: [:], infoDictionary: [:])
        XCTAssertEqual(cfg.apiKey, "")
        XCTAssertEqual(cfg.model, RideAssistantConfig.defaultModel)
        XCTAssertFalse(cfg.usesLiveModel)
    }

    func testContextMentionsRideFacts() {
        let block = RideAssistantService.contextBlock(for: sample)
        XCTAssertTrue(block.contains("Current Location → Atlanta, GA"))
        XCTAssertTrue(block.contains("145 mi"))
        XCTAssertTrue(block.contains("Shell on I-20"))
        XCTAssertTrue(block.contains("40% chance of rain"))
        XCTAssertTrue(block.contains("The Varsity"))
        XCTAssertTrue(block.contains("Augusta → Savannah"))
        XCTAssertTrue(block.contains("Route style: Fastest"))
        XCTAssertFalse(block.contains("33."))
        XCTAssertFalse(block.contains("-84."))
    }

    func testSystemPromptIsPerfectRouterNotGeneric() {
        let prompt = RideAssistantService.systemPrompt(for: sample)
        XCTAssertTrue(prompt.contains("not a generic chatbot"))
        XCTAssertTrue(prompt.contains("Tank range slider"))
        XCTAssertTrue(prompt.contains("Current ride snapshot"))
        XCTAssertTrue(prompt.contains("Shell on I-20"))
        XCTAssertTrue(prompt.contains("Do not invent gas stations"))
        XCTAssertTrue(prompt.contains("perfectrouter://"))
        XCTAssertFalse(prompt.contains("MotoRoute"))
    }

    func testLocalFuelUsesRecommendedStop() {
        let reply = RideAssistantService.localAnswer(question: "Where should I stop for fuel?", context: sample)
        XCTAssertTrue(reply.contains("Shell on I-20"))
        XCTAssertTrue(reply.contains("100 mi"))
        XCTAssertFalse(reply.lowercased().contains("invent"))
    }

    func testLocalWeatherUsesSnapshot() {
        let reply = RideAssistantService.localAnswer(question: "Do I need rain gear?", context: sample)
        XCTAssertTrue(reply.contains("40%"))
    }

    func testLocalHelpExplainsTheApp() {
        let reply = RideAssistantService.localAnswer(question: "How do I plan a ride?", context: empty)
        XCTAssertTrue(reply.contains("long-press"))
        XCTAssertTrue(reply.contains("Tank range"))
        XCTAssertTrue(reply.contains("Sights"))
        XCTAssertTrue(reply.contains("Navigate"))
        XCTAssertFalse(reply.contains("MotoRoute"))
    }

    func testEmptyRideDoesNotInventARoute() {
        let reply = RideAssistantService.localAnswer(question: "Summarize this ride", context: empty)
        XCTAssertTrue(reply.lowercased().contains("no ride to summarize"))
        XCTAssertFalse(reply.contains("Atlanta"))
    }

    func testUnrelatedQuestionStaysOnTheRide() {
        let reply = RideAssistantService.localAnswer(question: "Write me a poem about taxes", context: sample)
        XCTAssertTrue(reply.contains("Current Location → Atlanta, GA"))
        XCTAssertTrue(reply.contains("on-device assistant"))
    }

    func testSubstringKeywordsDoNotStealTheTopic() {
        let vegas = RideAssistantService.localAnswer(question: "Is Las Vegas nearby?", context: sample)
        XCTAssertFalse(vegas.contains("Shell on I-20"))
        let great = RideAssistantService.localAnswer(question: "Is this a great day?", context: sample)
        XCTAssertFalse(great.contains("The Varsity"))
        XCTAssertTrue(RideAssistantService.matches("where should i stop for fuel?", ["fuel", "gas"]))
        XCTAssertFalse(RideAssistantService.matches("las vegas", ["gas"]))
        XCTAssertFalse(RideAssistantService.matches("great day", ["eat"]))
        XCTAssertTrue(RideAssistantService.matches("will it be raining?", ["rain"]))
        XCTAssertTrue(RideAssistantService.matches("any restaurants nearby?", ["restaurant"]))
        XCTAssertTrue(RideAssistantService.matches("need gasoline?", ["gas"]))
        XCTAssertTrue(RideAssistantService.matches("any suggested stops?", ["suggest"]))
        XCTAssertTrue(RideAssistantService.matches("any suggestions?", ["suggest"]))
        let raining = RideAssistantService.localAnswer(question: "Will it be raining?", context: sample)
        XCTAssertTrue(raining.contains("40%"))
        let restaurants = RideAssistantService.localAnswer(question: "Any restaurants along the way?", context: sample)
        XCTAssertTrue(restaurants.contains("The Varsity"))
        let gasoline = RideAssistantService.localAnswer(question: "Do I need gasoline?", context: sample)
        XCTAssertTrue(gasoline.contains("Shell on I-20"))
        let suggested = RideAssistantService.localAnswer(question: "Any suggested stops?", context: sample)
        XCTAssertTrue(suggested.contains("The Varsity"))
    }

    func testSearchingGasDoesNotClaimNoFuelStops() {
        let searching = RideContext(
            waypoints: ["Current Location", "Atlanta, GA"],
            distanceMiles: 145,
            durationSeconds: 2.5 * 3600,
            isCalculating: false,
            isSearchingGas: true,
            fuelRangeMiles: 100,
            recommendedFuelStops: [],
            hasFuelGap: false,
            rainWarning: nil,
            isCheckingWeather: false,
            selectedCategory: "Gas",
            suggestedStops: [],
            gasStationCount: 0,
            savedRouteNames: [],
            recentRideNames: [],
            errorMessage: nil
        )
        let block = RideAssistantService.contextBlock(for: searching)
        XCTAssertTrue(block.contains("still searching along the route"))
        XCTAssertFalse(block.contains("none selected"))
        XCTAssertFalse(block.contains("none needed"))
        let reply = RideAssistantService.localAnswer(question: "Where should I stop for fuel?", context: searching)
        XCTAssertTrue(reply.contains("Still searching for gas"))
        XCTAssertFalse(reply.contains("No recommended fuel stop has been picked yet"))
    }

    func testEmptyQuestionThrows() async {
        do {
            _ = try await RideAssistantService.answer(
                question: "   ",
                context: empty,
                config: RideAssistantConfig(apiKey: "", baseURL: "", model: "")
            )
            XCTFail("expected emptyQuestion")
        } catch RideAssistantError.emptyQuestion {
            // expected
        } catch {
            XCTFail("wrong error: \(error)")
        }
    }

    func testOnDevicePathWhenKeyIsBlank() async throws {
        let reply = try await RideAssistantService.answer(
            question: "Where should I stop for fuel?",
            context: sample,
            config: RideAssistantConfig(apiKey: "", baseURL: RideAssistantConfig.defaultBaseURL, model: RideAssistantConfig.defaultModel)
        )
        XCTAssertTrue(reply.contains("Shell on I-20"))
    }

    func testMockLiveModelCall() async throws {
        MockAssistantURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/chat/completions")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
            if let data = request.httpBody,
               let body = try JSONSerialization.jsonObject(with: data) as? [String: Any] {
                XCTAssertEqual(body["model"] as? String, RideAssistantConfig.defaultModel)
                XCTAssertEqual(body["temperature"] as? Double, RideAssistantService.temperature)
                let messages = body["messages"] as? [[String: String]]
                XCTAssertEqual(messages?.first?["role"], "system")
                XCTAssertTrue(messages?.first?["content"]?.contains("Current Location → Atlanta, GA") == true)
                XCTAssertEqual(messages?.last?["content"], "Where should I fuel?")
            }
            let payload = """
            {"choices":[{"message":{"content":"Stop at Shell on I-20 about 90 mi in; pack rain gear for the 40% chance."}}]}
            """
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(payload.utf8))
        }
        defer { MockAssistantURLProtocol.handler = nil }

        let session = URLSession(configuration: MockAssistantURLProtocol.sessionConfiguration())
        let reply = try await RideAssistantService.answer(
            question: "Where should I fuel?",
            context: sample,
            config: RideAssistantConfig(
                apiKey: "sk-test",
                baseURL: "https://assistant.test/v1",
                model: RideAssistantConfig.defaultModel
            ),
            session: session
        )
        XCTAssertTrue(reply.contains("Shell on I-20"))
    }

    func testSuggestedQuestionsWithoutARide() {
        XCTAssertEqual(empty.suggestedQuestions.first, "How do I plan a ride?")
        XCTAssertTrue(sample.suggestedQuestions.contains("Summarize this ride"))
        XCTAssertTrue(sample.suggestedQuestions.contains("Do I need rain gear?"))
    }

    func testFailedSendKeepsTypedFollowUp() {
        XCTAssertEqual(
            RideAssistantSession.inputAfterFailedSend(currentInput: "", failedQuestion: "Where should I stop for fuel?"),
            "Where should I stop for fuel?"
        )
        XCTAssertEqual(
            RideAssistantSession.inputAfterFailedSend(currentInput: "  ", failedQuestion: "Where should I stop for fuel?"),
            "Where should I stop for fuel?"
        )
        XCTAssertEqual(
            RideAssistantSession.inputAfterFailedSend(currentInput: "Do I need rain gear?", failedQuestion: "Where should I stop for fuel?"),
            "Do I need rain gear?"
        )
    }
}

@MainActor
final class RideAssistantPlannerTests: XCTestCase {

    func testRideContextUsesStopNamesNotCoordinates() {
        let model = RoutePlannerViewModel()
        model.waypoints = [
            Waypoint(name: "Current Location", coordinate: CLLocationCoordinate2D(latitude: 33.4735, longitude: -82.0105)),
            Waypoint(name: "Atlanta, GA", coordinate: CLLocationCoordinate2D(latitude: 33.749, longitude: -84.388)),
        ]
        model.fuelRangeMeters = 100 * AppSettings.metersPerMile
        model.fuelStops = [
            SuggestedStop(
                name: "Shell on I-20",
                coordinate: CLLocationCoordinate2D(latitude: 33.6, longitude: -83.0),
                category: .gas,
                distanceAlongRoute: 90 * AppSettings.metersPerMile
            ),
        ]
        model.selectedCategory = .food
        model.routeStyle = .scenic

        let context = model.rideContext()
        XCTAssertEqual(context.waypoints, ["Current Location", "Atlanta, GA"])
        XCTAssertEqual(context.recommendedFuelStops.first?.name, "Shell on I-20")
        XCTAssertEqual(context.recommendedFuelStops.first?.milesFromStart ?? 0, 90, accuracy: 0.01)
        XCTAssertEqual(context.selectedCategory, "Food")
        XCTAssertEqual(context.routeStyle, "Scenic")
        XCTAssertEqual(context.fuelRangeMiles, 100, accuracy: 0.01)

        let prompt = RideAssistantService.systemPrompt(for: context)
        XCTAssertFalse(prompt.contains("33.4735"))
        XCTAssertFalse(prompt.contains("-82.0105"))
        XCTAssertTrue(prompt.contains("Current Location → Atlanta, GA"))
        XCTAssertTrue(prompt.contains("Shell on I-20"))
        XCTAssertTrue(prompt.contains("Route style: Scenic"))
    }
}

private final class MockAssistantURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static func sessionConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockAssistantURLProtocol.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = MockAssistantURLProtocol.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
