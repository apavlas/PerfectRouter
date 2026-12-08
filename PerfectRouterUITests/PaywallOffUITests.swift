import XCTest

/// Build 20: with `FeatureFlags.paywallEnabled` off, a rider on the Free
/// tier (`-UITestFreeTier`) reaches formerly Pro features with no paywall,
/// and sees no paid-tier words in Settings or the route style picker.
final class PaywallOffUITests: XCTestCase {

    private let paidTierWords = ["Pro", "Upgrade", "Subscribe", "Trial"]

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    private func launchAsFreeRider() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-UITestStubServices", "-UITestFreeTier"]
        app.launch()
        return app
    }

    private func openMenu(_ app: XCUIApplication) {
        let more = app.navigationBars.buttons["More"]
        if more.waitForExistence(timeout: 5) {
            more.tap()
            return
        }
        let ellipsis = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'more'")).firstMatch
        XCTAssertTrue(ellipsis.waitForExistence(timeout: 5), "Menu button not found\n\(app.debugDescription)")
        ellipsis.tap()
    }

    /// Labels, values and identifiers in the app's accessibility tree that
    /// contain a paid-tier word. Reads the tree once as a string: walking
    /// every element one query at a time took minutes and could outlast an
    /// open menu.
    private func paidTierElements(in app: XCUIApplication) -> [String] {
        let tree = app.debugDescription
        var hits: [String] = []
        for line in tree.split(separator: "\n") {
            for word in paidTierWords {
                if line.range(of: "\\b\(word)\\b", options: [.regularExpression, .caseInsensitive]) != nil {
                    hits.append(String(line).trimmingCharacters(in: .whitespaces))
                    break
                }
            }
        }
        return hits
    }

    private func attach(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testRideHistoryOpensWithNoPaywall() {
        let app = launchAsFreeRider()
        openMenu(app)
        let history = app.buttons["Ride History"]
        XCTAssertTrue(history.waitForExistence(timeout: 5), app.debugDescription)
        history.tap()
        XCTAssertTrue(app.navigationBars["Ride History"].waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.descendants(matching: .any)["paywall.headline"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["paywall.subscribe"].exists)
    }

    func testSettingsHasNoPaidTierSection() {
        let app = launchAsFreeRider()
        openMenu(app)
        let settings = app.buttons["Settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5), app.debugDescription)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5), app.debugDescription)
        attach("paywall-off-settings", app)
        XCTAssertFalse(app.descendants(matching: .any)["settings.getPro"].exists)
        XCTAssertEqual(paidTierElements(in: app), [], app.debugDescription)
    }

    func testRouteStylePickerOffersTwistyWithNoProLabel() {
        let app = launchAsFreeRider()
        let picker = app.descendants(matching: .any)["routeStylePicker"]
        var swipes = 0
        while !(picker.exists && picker.isHittable), swipes < 20 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(picker.exists, "Route style picker not found\n\(app.debugDescription)")
        picker.tap()
        let twisty = app.descendants(matching: .any)["routeStyleOption.Twisty"]
        XCTAssertTrue(twisty.waitForExistence(timeout: 5), app.debugDescription)
        attach("paywall-off-route-style-picker", app)
        XCTAssertEqual(paidTierElements(in: app), [], app.debugDescription)
        // Tapping Twisty must select it, not open a paywall. `activeRouteStyle`
        // is the planner's current style (a hidden proof row).
        twisty.tap()
        XCTAssertFalse(app.descendants(matching: .any)["paywall.headline"].exists)
        let active = app.descendants(matching: .any)["activeRouteStyle"]
        let twistyActive = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == 'Twisty'"),
            object: active
        )
        XCTAssertEqual(XCTWaiter.wait(for: [twistyActive], timeout: 5), .completed,
                       "Twisty was not selected: active style=\(active.label)\n\(app.debugDescription)")
    }
}
