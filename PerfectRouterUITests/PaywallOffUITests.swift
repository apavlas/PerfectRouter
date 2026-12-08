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

extension PaywallOffUITests {
    /// Plans the stub ride "Test Origin" → "Test Destination" through search.
    private func planStubRoute(in app: XCUIApplication) {
        for name in ["Test Origin", "Test Destination"] {
            let field = app.descendants(matching: .any)["placeSearch"].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 10), "Search field missing\n\(app.debugDescription)")
            PlaceSearchTyping.type(name, into: field, in: app)
            let result = app.buttons["searchResult.\(name)"]
            XCTAssertTrue(result.waitForExistence(timeout: 8), "Search result \(name) missing\n\(app.debugDescription)")
            result.tap()
            let hide = app.buttons["Hide keyboard"]
            if hide.exists && hide.isHittable { hide.tap() }
        }
    }

    func testToolbarSaveAndShareWorkForAFreeRider() {
        let app = launchAsFreeRider()
        planStubRoute(in: app)

        let save = app.buttons["Save Route"]
        XCTAssertTrue(save.waitForExistence(timeout: 15), "Save Route toolbar button missing\n\(app.debugDescription)")
        save.tap()
        XCTAssertFalse(app.descendants(matching: .any)["paywall.headline"].exists)
        let saveAlert = app.alerts["Save Route"]
        XCTAssertTrue(saveAlert.waitForExistence(timeout: 5), "Save dialog did not open\n\(app.debugDescription)")
        saveAlert.buttons["Save"].tap()

        // The saved ride is listed under Saved Routes, with no lock row.
        let savedSection = app.staticTexts["Saved Routes"]
        var swipes = 0
        while !(savedSection.exists && savedSection.isHittable), swipes < 16 {
            app.swipeUp()
            swipes += 1
        }
        XCTAssertTrue(savedSection.exists, "Saved Routes section missing\n\(app.debugDescription)")
        XCTAssertFalse(app.descendants(matching: .any)["savedRoutes.locked"].exists, "Saved-ride lock row shown")
        XCTAssertFalse(app.staticTexts["Save a ride with the bookmark button to find it here later."].exists,
                       "Saved Routes is still empty after Save")
        attach("paywall-off-saved-route", app)

        let share = app.buttons["Share Route"]
        XCTAssertTrue(share.waitForExistence(timeout: 5), "Share Route toolbar button missing\n\(app.debugDescription)")
        share.tap()
        XCTAssertTrue(app.navigationBars["Share Ride"].waitForExistence(timeout: 5), "Share Ride did not open\n\(app.debugDescription)")
        XCTAssertFalse(app.descendants(matching: .any)["paywall.headline"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["paywall.subscribe"].exists)
        attach("paywall-off-toolbar-save-share", app)
        XCTAssertEqual(paidTierElements(in: app), [], app.debugDescription)
    }
}
