import UIKit
import XCTest

/// Simulator coverage for the ride planner. The app is launched with
/// `-UITestStubServices`, so directions and stop search use canned data
/// instead of live MapKit.
///
/// Identifiers match `AccessibilityID` in the app target.
final class CoreJourneyUITests: XCTestCase {

    private let stubArgument = "-UITestStubServices"
    private let noGasCopy = "No gas stations found along this route."
    private let gasFailedCopy = "Couldn't load gas — tap to retry"
    /// While set, grabber drags inside the test are the only detent changes.
    /// Search must not pull the sheet back to large under a fit.
    private var locksPlanningDetent = false

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testLaunchShowsPlanRide() {
        let app = launch()
        assertPlannerVisible(app)
        XCTAssertTrue(waitForPlaceSearch(in: app).exists)
    }

    func testNoLodgingStateShowsTheWindowMessage() {
        let app = launch()
        planFixedRoute(in: app)
        let message = revealPlanningRow("noLodging", in: app)
        XCTAssertTrue(message.exists, diagnosticTree(app))
        XCTAssertEqual(
            message.label,
            "No lodging found between 5 and 7 PM",
            diagnosticTree(app)
        )
    }

    func testCheckingTwoHotelsOnTheSameEveningLeavesOneSelected() {
        let app = launch()
        planFixedRoute(in: app)

        let first = revealPlanningRow("hotelStop.Quality Inn.unchecked", in: app)
        XCTAssertTrue(first.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(first, in: app)
        tapHotelRadio(first)
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        attachPlanningDiagnostics("hotelTapPlus2s", of: app)

        let firstChecked = revealPlanningRow("hotelStop.Quality Inn.checked", in: app)
        if !firstChecked.exists {
            attachPlanningDiagnostics("hotelCheckedMissing", of: app)
        }
        XCTAssertTrue(firstChecked.exists, diagnosticTree(app))

        let second = revealPlanningRow("hotelStop.Holiday Inn Express.unchecked", in: app)
        XCTAssertTrue(second.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(second, in: app)
        tapHotelRadio(second)

        XCTAssertTrue(
            revealPlanningRow("hotelStop.Holiday Inn Express.checked", in: app).exists,
            diagnosticTree(app)
        )
        XCTAssertTrue(
            revealPlanningRow("hotelStop.Quality Inn.unchecked", in: app).exists,
            diagnosticTree(app)
        )
        XCTAssertFalse(
            identified("hotelStop.Quality Inn.checked", in: app).exists,
            diagnosticTree(app)
        )
    }

    func testApplyingOnlyTheSecondEveningKeepsEarlierDayBoundaries() {
        let app = launch()
        planFixedRoute(in: app)

        let hotel = revealPlanningRow("hotelStop.Weatherford Inn.unchecked", in: app)
        XCTAssertTrue(hotel.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(hotel, in: app)
        tapHotelRadio(hotel)
        XCTAssertTrue(
            revealPlanningRow("hotelStop.Weatherford Inn.checked", in: app).exists,
            diagnosticTree(app)
        )

        let apply = revealPlanningRow("applyHotels", in: app)
        XCTAssertTrue(apply.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(apply, in: app)
        apply.tap()
        waitForBannerToFinish(in: app)
        assertWaypointListed("Weatherford Inn", in: app)

        XCTAssertTrue(revealPlanningRow("rideDay.Day 1", in: app).exists, diagnosticTree(app))
        XCTAssertTrue(revealPlanningRow("rideDay.Day 2", in: app).exists, diagnosticTree(app))
        XCTAssertTrue(revealPlanningRow("rideDay.Day 3", in: app).exists, diagnosticTree(app))
        XCTAssertFalse(identified("rideDay.Day 4", in: app).exists, diagnosticTree(app))

        let missing = revealPlanningRow("noHotelPicked.1", in: app)
        XCTAssertTrue(missing.exists, diagnosticTree(app))
        XCTAssertEqual(missing.label, "No hotel picked", diagnosticTree(app))
        let choose = revealPlanningRow("chooseHotel.1", in: app)
        XCTAssertTrue(choose.exists, diagnosticTree(app))
        XCTAssertEqual(choose.label, "Choose", diagnosticTree(app))
        XCTAssertFalse(identified("noHotelPicked.2", in: app).exists, diagnosticTree(app))

        for day in 1...3 {
            let probe = revealPlanningRow("rideDayLimit.\(day)", in: app)
            XCTAssertTrue(probe.exists, diagnosticTree(app))
            if probe.label == "over" {
                XCTAssertTrue(
                    revealPlanningRow("rideDayOverLimit.\(day)", in: app).exists,
                    "Day \(day) is over the riding limit with no warning\n\(diagnosticTree(app))"
                )
            } else {
                XCTAssertEqual(probe.label, "ok", diagnosticTree(app))
                XCTAssertFalse(
                    identified("rideDayOverLimit.\(day)", in: app).exists,
                    diagnosticTree(app)
                )
            }
        }
    }

    func testPlanRouteBetweenTwoFixedPointsShowsFuelStops() {
        let app = launch()
        planFixedRoute(in: app)

        XCTAssertEqual(
            waypointNames(in: app),
            ["Test Origin", "Test Destination"],
            diagnosticTree(app)
        )
        let fuels = scanFuelRows(in: app)
        assertFuelRow("Pilot Madison", checked: false, in: fuels, app: app)
        assertFuelRow("On Route Fuel", checked: false, in: fuels, app: app)
        assertFuelRow("Shell Knoxville", checked: false, in: fuels, app: app)
        XCTAssertFalse(fuels.mentions("Quick Stop"), "Quick Stop was listed as a fuel row. \(fuels)\n\(diagnosticTree(app))")
        XCTAssertFalse(fuels.mentions("Home Fuel"), "Home Fuel was listed as a fuel row. \(fuels)\n\(diagnosticTree(app))")
        assertNoEmptyGasMessage(in: app)
    }


    /// Food nested under recommended fuel (FP-1 / FP-2 / FP-3). Pilot and
    /// On Route get a diner; Shell gets the honest empty row. Adding food
    /// keeps gas on the ride (Apply after the food add).
    func testFoodPairedUnderRecommendedFuelStops() {
        let app = launch()
        planFixedRoute(in: app)

        let pilotFood = revealPlanningRow("foodNearFuel.Pilot Diner", in: app)
        XCTAssertTrue(pilotFood.exists, diagnosticTree(app))
        XCTAssertTrue(pilotFood.label.contains("Pilot Diner"), pilotFood.label)
        XCTAssertTrue(pilotFood.label.contains("off route") || pilotFood.label.contains("at the pump"), pilotFood.label)

        let cafe = revealPlanningRow("foodNearFuel.On Route Cafe", in: app)
        XCTAssertTrue(cafe.exists, diagnosticTree(app))

        XCTAssertTrue(revealPlanningRow("fuelStop.Shell Knoxville.unchecked", in: app).exists, diagnosticTree(app))
        let none = revealPlanningRow("noFoodNearby", in: app)
        XCTAssertTrue(none.exists, diagnosticTree(app))
        XCTAssertTrue(none.label.contains("No food nearby"), none.label)

        snapFoodPair("01_food_nested", app)

        scrollUntilInsidePlanningList(pilotFood, in: app)
        pilotFood.tap()

        // Undo chip is published synchronously; check before the replan finishes
        // and before the 5s auto-clear.
        let undoBanner = identified("foodUndoBanner", in: app)
        XCTAssertTrue(undoBanner.waitForExistence(timeout: 3), diagnosticTree(app))
        XCTAssertTrue(undoBanner.label.contains("Pilot Diner"), undoBanner.label)
        snapFoodPair("02_food_added_undo", app)

        let committed = identified("committedWaypoints", in: app)
        XCTAssertTrue(committed.waitForExistence(timeout: 3), diagnosticTree(app))
        XCTAssertTrue(committed.label.contains("Pilot Diner"), committed.label)

        waitForBannerToFinish(in: app)
        XCTAssertTrue(waypointNames(in: app).contains("Pilot Diner"), diagnosticTree(app))

        // Add the recommended fills after food is on the ride — fuel joins,
        // food stays (FP-3 / FP-4). The replan may reshuffle which pumps are
        // recommended, so use Select Recommended rather than a fixed name.
        let gasBefore = waypointNames(in: app).count
        let select = revealPlanningRow("selectRecommended", in: app)
        XCTAssertTrue(select.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(select, in: app)
        select.tap()
        // Select Recommended inserts the fills itself (one replan, no Apply).
        waitForBannerToFinish(in: app)
        var names = waypointNames(in: app)
        for _ in 0..<20 where names.count <= gasBefore {
            sleep(1)
            waitForBannerToFinish(in: app)
            names = waypointNames(in: app)
        }
        XCTAssertGreaterThan(names.count, gasBefore, diagnosticTree(app))
        XCTAssertTrue(names.contains("Pilot Diner"), diagnosticTree(app))
        snapFoodPair("03_after_apply_fuel_kept", app)
    }

    /// Highlights polish (H-2 / H-3 / H-4). Counted header, detour copy, a
    /// row with no published text draws no description line, Add puts the
    /// sight on the ride with the quiet Undo banner, and fuel stops already
    /// on the ride stay when a highlight joins. Same flow on iPhone and iPad;
    /// iPad also captures the landscape sidebar.
    func testHighlightAddShowsUndoAndKeepsFuelStops() {
        let app = launch()
        let pad = UIDevice.current.userInterfaceIdiom == .pad
        if pad {
            addTeardownBlock { XCUIDevice.shared.orientation = .portrait }
        }
        planFixedRoute(in: app)

        let header = revealPlanningRow("highlightsListHeader", in: app)
        XCTAssertTrue(header.exists, diagnosticTree(app))
        XCTAssertTrue(header.label.contains("Highlights (2)"), header.label)
        let gorge = revealPlanningRow("highlight.Tallulah Gorge.name", in: app)
        XCTAssertTrue(gorge.exists, diagnosticTree(app))
        let detail = revealPlanningRow("highlight.Tallulah Gorge.detail", in: app)
        XCTAssertTrue(
            detail.label.contains("off route") || detail.label.contains("On route"),
            detail.label
        )
        XCTAssertFalse(detail.label.contains("~"), "Detour copy is measured, not approximate: \(detail.label)")
        XCTAssertTrue(revealPlanningRow("highlight.Bare Overlook.name", in: app).exists, diagnosticTree(app))
        XCTAssertFalse(
            identified("highlight.Bare Overlook.description", in: app).exists,
            "A highlight with no published text drew a description line.\n\(diagnosticTree(app))"
        )
        // Not drawn a second time in the generic Sights list or as a plain pin.
        XCTAssertEqual(
            app.descendants(matching: .any).matching(identifier: "highlight.Tallulah Gorge.name").count, 1,
            diagnosticTree(app)
        )
        snapHighlights("01_nested", app)

        // Add from the list: quiet banner, stop on the ride, Undo removes it.
        let add = revealPlanningRow("highlight.Tallulah Gorge.add", in: app)
        XCTAssertTrue(add.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(add, in: app)
        add.tap()
        let firstTap = Date()
        let banner = identified("highlightUndoBanner", in: app)
        XCTAssertTrue(banner.waitForExistence(timeout: 3), diagnosticTree(app))
        XCTAssertTrue(banner.label.contains("Tallulah Gorge"), banner.label)
        let committed = identified("committedWaypoints", in: app)
        XCTAssertTrue(committed.exists, diagnosticTree(app))
        XCTAssertTrue(committed.label.contains("Tallulah Gorge"), committed.label)
        snapHighlights("02_after_add_undo", app)
        // Still up, with a tappable Undo, 5 s after the add.
        assertUndoBannerVisible(naming: "Tallulah Gorge", forAtLeast: 5, since: firstTap, in: app)
        let undo = app.buttons["highlightUndoButton"].firstMatch
        XCTAssertTrue(undo.exists && undo.isHittable, "Undo not tappable at tap time frame=\(undo.frame)")
        undo.tap()
        var afterUndo = committed.label
        for _ in 0..<15 where afterUndo.contains("Tallulah Gorge") {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            afterUndo = committed.label
        }
        XCTAssertFalse(afterUndo.contains("Tallulah Gorge"), afterUndo)
        waitForBannerToFinish(in: app)

        // Fuel first, then a highlight: the fills stay and the sight lands
        // in ride order between them.
        let select = revealPlanningRow("selectRecommended", in: app)
        XCTAssertTrue(select.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(select, in: app)
        select.tap()
        waitForBannerToFinish(in: app)
        var before = waypointNames(in: app)
        for _ in 0..<20 where before.count <= 2 {
            sleep(1)
            waitForBannerToFinish(in: app)
            before = waypointNames(in: app)
        }
        XCTAssertGreaterThan(before.count, 2, diagnosticTree(app))

        let overlookAdd = revealPlanningRow("highlight.Bare Overlook.add", in: app)
        XCTAssertTrue(overlookAdd.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(overlookAdd, in: app)
        overlookAdd.tap()
        let secondTap = Date()
        // Tap twice: the second tap must not add a duplicate stop.
        if overlookAdd.exists, overlookAdd.isHittable { overlookAdd.tap() }
        // Second add in the ride: the banner floats above the list, so the
        // replan cannot unmount or scroll it away. Visible with Undo for 5 s.
        let overlookBanner = identified("highlightUndoBanner", in: app)
        XCTAssertTrue(overlookBanner.waitForExistence(timeout: 3), diagnosticTree(app))
        XCTAssertTrue(overlookBanner.label.contains("Bare Overlook"), overlookBanner.label)
        XCTAssertTrue(overlookBanner.isHittable, diagnosticTree(app))
        snapHighlights("05_second_add_banner", app)
        assertUndoBannerVisible(naming: "Bare Overlook", forAtLeast: 5, since: secondTap, in: app)
        snapHighlights("05b_second_add_banner_5s", app)
        waitForBannerToFinish(in: app)
        var after = waypointNames(in: app)
        for _ in 0..<10 where !after.contains("Bare Overlook") {
            sleep(1)
            after = waypointNames(in: app)
        }
        XCTAssertTrue(after.contains("Bare Overlook"), diagnosticTree(app))
        for stop in before {
            XCTAssertTrue(after.contains(stop), "\(stop) was dropped when a highlight was added: \(after)")
        }
        if let overlook = after.firstIndex(of: "Bare Overlook") {
            XCTAssertEqual(after.last, "Test Destination", "\(after)")
            if let shell = after.firstIndex(of: "Shell Knoxville") {
                XCTAssertLessThan(overlook, shell, "Bare Overlook (mile 180) should ride before Shell (mile 230): \(after)")
            }
            if let onRoute = after.firstIndex(of: "On Route Fuel") {
                XCTAssertGreaterThan(overlook, onRoute, "Bare Overlook (mile 180) should ride after On Route Fuel (mile 150): \(after)")
            }
        }
        XCTAssertEqual(after.filter { $0 == "Bare Overlook" }.count, 1, "Two taps added a duplicate: \(after)")
        // The ride itself, not the rows on screen: one Bare Overlook.
        let committedAfter = committed.label.split(separator: "|").map(String.init)
        XCTAssertEqual(committedAfter.filter { $0 == "Bare Overlook" }.count, 1, "Two taps added a duplicate stop: \(committedAfter)")
        XCTAssertEqual(after, committedAfter, "Route rows do not match the ride")
        snapHighlights("03_after_add_fuel_kept", app)

        // Added state: checkmark + "Added", and another tap adds nothing.
        let added = revealPlanningRow("highlight.Bare Overlook.add", in: app)
        XCTAssertTrue(added.exists, diagnosticTree(app))
        XCTAssertEqual(added.value as? String, "Added", "\(added.label) / \(String(describing: added.value))")
        scrollUntilInsidePlanningList(added, in: app)
        snapHighlights("06_added_row", app)
        added.tap()
        sleep(2)
        waitForBannerToFinish(in: app)
        let again = waypointNames(in: app)
        XCTAssertEqual(again.filter { $0 == "Bare Overlook" }.count, 1, "Tapping Added re-added the stop: \(again)")
        XCTAssertEqual(again.count, after.count, "\(again) vs \(after)")

        if pad {
            XCUIDevice.shared.orientation = .landscapeLeft
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, app.frame.width < app.frame.height {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            sleep(1)
            let sidebarHeader = revealPlanningRow("highlightsListHeader", in: app)
            XCTAssertTrue(sidebarHeader.exists, diagnosticTree(app))
            XCTAssertTrue(identified("routeSidebar", in: app).exists, diagnosticTree(app))
            // Frame the rows, not just the header: the added row with its
            // checkmark and the other highlight both in view.
            let addedRow = revealPlanningRow("highlight.Bare Overlook.add", in: app)
            XCTAssertTrue(addedRow.exists, diagnosticTree(app))
            scrollUntilInsidePlanningList(addedRow, in: app)
            let gorgeRow = identified("highlight.Tallulah Gorge.name", in: app)
            XCTAssertTrue(addedRow.isHittable, diagnosticTree(app))
            XCTAssertEqual(addedRow.value as? String, "Added")
            if !gorgeRow.isHittable {
                app.swipeDown()
                sleep(1)
            }
            snapHighlights("04_sidebar_nested_after_add", app)
        }
    }

    /// The highlight Undo banner and its button stay on screen and hittable
    /// until `seconds` have passed since the add.
    private func assertUndoBannerVisible(
        naming name: String,
        forAtLeast seconds: TimeInterval,
        since start: Date,
        in app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let banner = identified("highlightUndoBanner", in: app)
        // Prefer the Button query: a wrapping Other with the same id is not
        // hittable even when the control itself is.
        let undo = app.buttons["highlightUndoButton"].firstMatch.exists
            ? app.buttons["highlightUndoButton"].firstMatch
            : identified("highlightUndoButton", in: app)
        repeat {
            XCTAssertTrue(banner.exists && banner.label.contains(name),
                          "Undo banner gone \(String(format: "%.1f", Date().timeIntervalSince(start))) s after adding \(name)",
                          file: file, line: line)
            XCTAssertTrue(
                undo.exists && undo.isHittable,
                "Undo not tappable exists=\(undo.exists) hittable=\(undo.isHittable) frame=\(undo.frame)",
                file: file, line: line
            )
            if !banner.exists { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        } while Date().timeIntervalSince(start) < seconds
        XCTAssertTrue(banner.exists, "Undo banner gone before \(seconds) s", file: file, line: line)
    }

    private func snapHighlights(_ name: String, _ app: XCUIApplication) {
        let device = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        snapFoodPair("highlights_\(device)_\(name)", app)
    }

    private func snapFoodPair(_ name: String, _ app: XCUIApplication) {
        let shot = app.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        guard let dir = ProcessInfo.processInfo.environment["SMOKE_SHOTS_DIR"], !dir.isEmpty else { return }
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try? shot.pngRepresentation.write(to: url.appendingPathComponent("\(name).png"))
    }

    /// Suggested Gas starts open, groups the stub ride by the day a leg
    /// starts, and keeps a check when the rider closes the list. Apply does
    /// not open a section the rider closed, or close one they opened.
    func testSuggestedGasListCollapsesByDayAndLegWithoutLosingChecks() {
        let app = launch()
        planFixedRoute(in: app)

        let highlights = revealPlanningRow("highlightsListHeader", in: app)
        XCTAssertTrue(highlights.label.contains("Highlights"), highlights.label)
        XCTAssertTrue(highlights.label.contains("(2)"), highlights.label)
        XCTAssertTrue(highlights.label.contains("expanded"), highlights.label)
        XCTAssertTrue(revealPlanningRow("rideHighlights", in: app).exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(highlights, in: app)
        highlights.tap()
        XCTAssertTrue(revealPlanningRow("highlightsListHeader", in: app).label.contains("collapsed"))

        let header = revealPlanningRow("gasListHeader", in: app)
        XCTAssertTrue(header.label.contains("Suggested Gas Stops"), header.label)
        XCTAssertTrue(header.label.contains("("), header.label)
        XCTAssertTrue(header.label.contains("expanded"), header.label)
        XCTAssertTrue(revealPlanningRow("gasDay.1", in: app).exists, diagnosticTree(app))
        XCTAssertTrue(revealPlanningRow("gasDay.2", in: app).exists, diagnosticTree(app))
        assertPlanningRowAbsent("gasDay.3", in: app)
        XCTAssertTrue(revealPlanningRow("gasLeg.1", in: app).label.contains("Leg 1"), diagnosticTree(app))
        XCTAssertTrue(revealPlanningRow("gasLeg.2", in: app).exists, diagnosticTree(app))
        XCTAssertTrue(revealPlanningRow("gasLeg.3", in: app).label.contains("Leg 3"), diagnosticTree(app))
        // fuel-v2: Alt 15 sits in the first 20% of the 100 mi tank and is
        // dropped; Alt 25 is leg 1's overflow alternate.
        assertPlanningRowAbsent("gasCandidate.Alt 15", in: app)
        assertPlanningRowAbsent("gasCandidate.Alt 25", in: app)

        let more = revealPlanningRow("gasLegShowMore.1", in: app)
        scrollUntilInsidePlanningList(more, in: app)
        more.tap()
        XCTAssertTrue(revealPlanningRow("gasCandidate.Alt 25", in: app).exists, diagnosticTree(app))

        let dayTwo = revealPlanningRow("gasDay.2", in: app)
        scrollUntilInsidePlanningList(dayTwo, in: app)
        dayTwo.tap()
        XCTAssertTrue(revealPlanningRow("gasDay.2", in: app).label.contains("collapsed"))
        assertPlanningRowAbsent("gasLeg.3", in: app)
        XCTAssertTrue(revealPlanningRow("gasLeg.2", in: app).exists, diagnosticTree(app))

        let pilot = revealPlanningRow("fuelStop.Pilot Madison.unchecked", in: app)
        scrollUntilInsidePlanningList(pilot, in: app)
        pilot.tap()
        XCTAssertTrue(revealPlanningRow("fuelStop.Pilot Madison.checked", in: app).exists, diagnosticTree(app))

        let gasHeader = revealPlanningRow("gasListHeader", in: app)
        scrollUntilInsidePlanningList(gasHeader, in: app)
        gasHeader.tap()
        XCTAssertTrue(revealPlanningRow("gasListHeader", in: app).label.contains("collapsed"))
        XCTAssertTrue(revealPlanningRow("selectRecommended", in: app).exists, diagnosticTree(app))
        assertPlanningRowAbsent("gasLeg.1", in: app)
        XCTAssertTrue(revealPlanningRow("fuelStop.Pilot Madison.checked", in: app).exists, diagnosticTree(app))

        // A downward swipe at the top of the list can drop the iPhone sheet
        // to the collapsed detent. The header is still in the list; the
        // short sheet is what hides it.
        recoverCollapsedPhoneSheet(app)
        let closed = revealPlanningRow("gasListHeader", in: app)
        scrollUntilInsidePlanningList(closed, in: app)
        closed.tap()
        XCTAssertTrue(revealPlanningRow("gasListHeader", in: app).label.contains("expanded"))
        XCTAssertTrue(revealPlanningRow("fuelStop.Pilot Madison.checked", in: app).exists, diagnosticTree(app))
        XCTAssertTrue(revealPlanningRow("gasDay.2", in: app).label.contains("collapsed"))
        XCTAssertTrue(revealPlanningRow("gasCandidate.Alt 25", in: app).exists, diagnosticTree(app))

        let apply = revealPlanningRow("applyStops", in: app)
        XCTAssertTrue(apply.label.contains("Apply 1 stop"), apply.label)
        let before = completedReplanGeneration(in: app)
        tapApply(in: app)
        // Apply inserts the waypoint before the banner is drawn. Two quiet
        // polls used to return while that banner was still idle, and the
        // next grabber drag then waited out the replan. Success is the
        // committed marker plus a published line.
        assertStopCommitted("Pilot Madison", replanned: "Fastest", since: before, in: app)
        assertWaypointListed("Pilot Madison", in: app, expandSheet: false)
        XCTAssertFalse(
            waypointNames(in: app, expandSheet: false).contains("Shell Knoxville"),
            diagnosticTree(app)
        )
        let gasAfter = reveal("gasListHeader", in: app)
        XCTAssertTrue(gasAfter.exists, diagnosticTree(app))
        XCTAssertTrue(gasAfter.label.contains("expanded"), gasAfter.label)
        let dayAfter = reveal("gasDay.2", in: app)
        XCTAssertTrue(dayAfter.exists, diagnosticTree(app))
        XCTAssertTrue(dayAfter.label.contains("collapsed"), dayAfter.label)
        let highlightsAfter = reveal("highlightsListHeader", in: app)
        XCTAssertTrue(highlightsAfter.exists, diagnosticTree(app))
        XCTAssertTrue(highlightsAfter.label.contains("collapsed"), highlightsAfter.label)
    }

    /// Food and Highlights use the same counted header. Food starts open
    /// until a food stop is on the ride. Highlights start open.
    func testFoodAndHighlightsHeadersCollapse() {
        let app = launch()
        planFixedRoute(in: app)

        let highlights = revealPlanningRow("highlightsListHeader", in: app)
        XCTAssertTrue(highlights.label.contains("Highlights (2)"), highlights.label)
        XCTAssertTrue(highlights.label.contains("expanded"), highlights.label)
        XCTAssertTrue(revealPlanningRow("rideHighlights", in: app).exists)
        XCTAssertTrue(revealPlanningRow("highlight.Tallulah Gorge.name", in: app).exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(highlights, in: app)
        highlights.tap()
        assertPlanningRowAbsent("highlight.Tallulah Gorge.name", in: app)
        let closedHighlights = revealPlanningRow("highlightsListHeader", in: app)
        XCTAssertTrue(closedHighlights.label.contains("collapsed"), closedHighlights.label)
        scrollUntilInsidePlanningList(closedHighlights, in: app)
        closedHighlights.tap()
        XCTAssertTrue(revealPlanningRow("highlight.Tallulah Gorge.name", in: app).exists, diagnosticTree(app))

        selectCategory("Food", in: app)
        // Food is the suggestions section under Highlights. On iPhone the
        // expanded highlight cards fill the sheet, so the food header and the
        // empty-state line are below the fold and absent from the lazy list
        // until scrolled. The header exists only after the Food chip sets the
        // category, which is how this confirms the tap.
        let food = revealPlanningRow("foodListHeader", in: app)
        XCTAssertTrue(food.exists, diagnosticTree(app))
        XCTAssertTrue(food.label.contains("Food"), food.label)
        XCTAssertTrue(food.label.contains("expanded"), food.label)
        scrollUntilInsidePlanningList(food, in: app)
        food.tap()
        let collapsedFood = revealPlanningRow("foodListHeader", in: app)
        XCTAssertTrue(collapsedFood.exists, diagnosticTree(app))
        XCTAssertTrue(collapsedFood.label.contains("collapsed"), collapsedFood.label)
    }

    func testRideHighlightDescriptionIsClippedUnderTheNameAndExpands() {
        let app = launch()
        planFixedRoute(in: app)

        let header = reveal("rideHighlights", in: app)
        XCTAssertTrue(header.exists, diagnosticTree(app))

        let name = reveal("highlight.Tallulah Gorge.name", in: app)
        let description = reveal("highlight.Tallulah Gorge.description", in: app)
        XCTAssertTrue(name.exists, diagnosticTree(app))
        XCTAssertTrue(description.exists, diagnosticTree(app))
        scrollUntilHittable(description, in: app)

        XCTAssertGreaterThanOrEqual(
            description.frame.minY,
            name.frame.maxY - 4,
            "Description was not under the name. name=\(name.frame) description=\(description.frame)\n\(diagnosticTree(app))"
        )
        let clippedLabel = description.label
        XCTAssertTrue(
            clippedLabel.hasPrefix("UI test fixture sentence one"),
            clippedLabel
        )
        XCTAssertFalse(
            clippedLabel.contains("UI test fixture sentence three"),
            "The row showed more than the first two sentences: \(clippedLabel)"
        )
        // The label is the first two sentences. The frame is those sentences
        // clipped to two lines of subheadline.
        XCTAssertGreaterThan(description.frame.height, 12, "Description had no height")
        XCTAssertLessThan(
            description.frame.height,
            110,
            "Description was not clipped to two lines. height=\(description.frame.height) labelCount=\(description.label.count)"
        )
        attachScreenshot("Ride highlight description clipped", of: app)

        let plainName = reveal("highlight.Bare Overlook.name", in: app)
        XCTAssertTrue(plainName.exists, diagnosticTree(app))
        XCTAssertFalse(
            identified("highlight.Bare Overlook.description", in: app).exists,
            "A highlight with no published text showed a description.\n\(diagnosticTree(app))"
        )

        let clipped = reveal("highlight.Tallulah Gorge.description", in: app)
        scrollUntilHittable(clipped, in: app)
        let rowHeight = clipped.frame.height
        clipped.tap()

        let full = identified("highlight.Tallulah Gorge.description.full", in: app)
        XCTAssertTrue(
            full.waitForExistence(timeout: 5),
            "Tapping the clipped description did not open the full text.\n\(diagnosticTree(app))"
        )
        XCTAssertTrue(full.label.hasPrefix("UI test fixture sentence one"), full.label)
        XCTAssertTrue(
            full.label.contains("UI test fixture sentence two is also on the row"),
            full.label
        )
        XCTAssertFalse(
            full.label.contains("UI test fixture sentence three"),
            "The sheet showed a sentence past the two-sentence cap: \(full.label)"
        )
        XCTAssertGreaterThan(
            full.frame.height,
            rowHeight,
            "The sheet clipped the two sentences instead of showing them in full. sheet=\(full.frame) rowHeight=\(rowHeight)"
        )
        attachScreenshot("Ride highlight description expanded", of: app)
    }

    /// The camera leaves the device location and fits the stub ride. The
    /// label is that ride's center ("lat,lon"), which stays over the stub
    /// when the sheet shifts the camera south of it. Ontario is north of 42°.
    func testRouteMapFramesTheStubRide() {
        let app = launch()
        planFixedRoute(in: app)

        let marker = app.descendants(matching: .any)["routeMapFrame"]
        XCTAssertTrue(
            marker.waitForExistence(timeout: 8),
            "The map did not publish a framed camera.\n\(diagnosticTree(app))"
        )
        let parts = marker.label.split(separator: ",").compactMap { Double(String($0)) }
        XCTAssertEqual(parts.count, 2, marker.label)
        XCTAssertGreaterThan(parts[0], 30, "Camera latitude was not the stub ride: \(marker.label)")
        XCTAssertLessThan(parts[0], 42, "Camera latitude was not the stub ride: \(marker.label)")
        XCTAssertGreaterThan(parts[1], -84, "Camera longitude was not the stub ride: \(marker.label)")
        XCTAssertLessThan(parts[1], -80, "Camera longitude was not the stub ride: \(marker.label)")
    }

    /// Long stub ride, phone sheet at the medium detent. The fit advances,
    /// the route sits above the grabber and below the chips, and a later
    /// drag does not fit again.
    func testPhoneMapFitInsetsMatchTheSheet() throws {
        guard UIDevice.current.userInterfaceIdiom == .phone else {
            throw XCTSkip("iPhone sheet fit runs on iPhone")
        }
        try assertPlannedRouteFitsAboveTheSheet()
    }

    /// Long stub ride, iPad portrait floating sheet.
    func testPadPortraitMapFitInsetsMatchTheSheet() throws {
        guard UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("iPad portrait sheet fit runs on iPad")
        }
        XCUIDevice.shared.orientation = .portrait
        try assertPlannedRouteFitsAboveTheSheet(requirePortrait: true)
    }

    func testSelectRecommendedChecksInRangeStopsAndSkipsOnRoute() {
        let app = launch()
        planFixedRoute(in: app)
        addOnRouteFuel(in: app)

        let before = routeGeneration(in: app)
        tapSelectRecommended(in: app)

        XCTAssertEqual(routeGeneration(in: app), before + 1)
        XCTAssertFalse(identified("routeGeneration.\(before + 2)", in: app).exists)
        XCTAssertEqual(
            waypointNames(in: app),
            ["Test Origin", "Pilot Madison", "On Route Fuel", "Shell Knoxville", "Test Destination"]
        )
        XCTAssertEqual(waypointNames(in: app).filter { $0 == "On Route Fuel" }.count, 1)
        XCTAssertFalse(fuel("Pilot Madison", checked: true, in: app).exists)
        XCTAssertFalse(fuel("Pilot Madison", checked: false, in: app).exists)
        XCTAssertFalse(fuel("Shell Knoxville", checked: true, in: app).exists)
        XCTAssertFalse(fuel("Shell Knoxville", checked: false, in: app).exists)
        XCTAssertFalse(fuel("Quick Stop", checked: false, in: app).exists)
        XCTAssertFalse(fuel("Home Fuel", checked: false, in: app).exists)
        XCTAssertFalse(app.buttons["applyStops"].firstMatch.exists, diagnosticTree(app))
        assertNoEmptyGasMessage(in: app)
    }

    func testApplyReplansOnceWithStopsInRideOrder() {
        let app = launch()
        planFixedRoute(in: app)
        addOnRouteFuel(in: app)
        let before = routeGeneration(in: app)
        tapSelectRecommended(in: app)

        assertWaypointListed("Pilot Madison", in: app)
        XCTAssertEqual(routeGeneration(in: app), before + 1)
        XCTAssertFalse(identified("routeGeneration.\(before + 2)", in: app).exists)
        XCTAssertEqual(
            waypointNames(in: app),
            ["Test Origin", "Pilot Madison", "On Route Fuel", "Shell Knoxville", "Test Destination"]
        )
        // Select recommended stays above the gas corridor after Apply
        // (0818c5d, GasListGroupingTests), so whether it is in the tree
        // only says how tall the sheet is: a 13-inch iPad builds that row,
        // a phone does not. What Apply must leave is nothing to apply:
        // both picks are waypoints, not open recommendations, and Apply
        // is gone.
        for name in ["Pilot Madison", "Shell Knoxville"] {
            XCTAssertFalse(fuel(name, checked: false, in: app).exists, "\(name) still recommended\n\n\(diagnosticTree(app))")
            XCTAssertFalse(fuel(name, checked: true, in: app).exists, "\(name) still a checked row\n\n\(diagnosticTree(app))")
        }
        XCTAssertFalse(app.buttons["applyStops"].firstMatch.exists, diagnosticTree(app))
        assertNoEmptyGasMessage(in: app)
    }

    func testSelectRecommendedAgainAddsNoDuplicates() {
        let app = launch()
        planFixedRoute(in: app)
        addOnRouteFuel(in: app)
        tapSelectRecommended(in: app)
        assertWaypointListed("Pilot Madison", in: app)

        let afterApply = waypointNames(in: app)
        let select = app.buttons["selectRecommended"]
        if select.waitForExistence(timeout: 2) {
            scrollUntilHittable(select, in: app)
            select.tap()
            if app.buttons["applyStops"].waitForExistence(timeout: 1) {
                tapApply(in: app)
                waitForBannerToFinish(in: app)
                assertWaypointListed("Pilot Madison", in: app)
            }
        }

        let names = waypointNames(in: app)
        XCTAssertEqual(names, afterApply, "Waypoint rows changed: \(names)")
        XCTAssertEqual(
            Set(names).count,
            names.count,
            "Duplicate waypoints: \(names)"
        )
        XCTAssertEqual(
            names,
            ["Test Origin", "Pilot Madison", "On Route Fuel", "Shell Knoxville", "Test Destination"],
            "Waypoint rows: \(names)"
        )
        for name in ["Pilot Madison", "On Route Fuel", "Shell Knoxville"] {
            XCTAssertEqual(names.filter { $0 == name }.count, 1, name)
        }
    }

    func testRouteStyleChangesShowReplanBannerAndFinish() {
        let app = launch()
        planFixedRoute(in: app)

        for style in ["Avoid Highways", "Scenic", "Twisty", "Fastest"] {
            let before = selectRouteStyle(style, in: app)
            assertReplanBanner(contains: style, since: before, in: app)
            waitForBannerToFinish(in: app)
            waitForNavigate(in: app)
            // A bowed style can recommend a different pump. Wait for the
            // stations the planner published, not a name that is only a pin.
            _ = waitForPublishedRecommendations(in: app)
            assertNoEmptyGasMessage(in: app)
            XCTAssertFalse(
                app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Routing failed'")).firstMatch.exists
            )
            XCTAssertFalse(
                app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'No route found'")).firstMatch.exists
            )
        }
    }

    func testTankRangeAndLeaveLaterReplanWithoutFalseEmptyGas() {
        let app = launch()
        planFixedRoute(in: app)

        _ = revealPlanningRow("tankRangeSlider", in: app)
        let slider = app.sliders["tankRangeSlider"]
        XCTAssertTrue(slider.waitForExistence(timeout: 3), diagnosticTree(app))
        scrollUntilHittable(slider, in: app)
        slider.adjust(toNormalizedSliderPosition: 0.55)
        assertReplanDoesNotClaimTheRoadIsEmpty(in: app)

        // The slider is already on screen. Leave later is the next section,
        // and a tall iPad list does not create that switch until it is
        // scrolled into view. reveal() goes back to the top and nudges, which
        // runs out before the row exists.
        let leaveLater = scrollPlanningListUntilExists("leaveLaterToggle", in: app, maxSwipes: 16)
        XCTAssertTrue(leaveLater.waitForExistence(timeout: 3), diagnosticTree(app))
        scrollUntilHittable(leaveLater, in: app)
        leaveLater.tap()
        assertReplanDoesNotClaimTheRoadIsEmpty(in: app)
        waitForNavigate(in: app)
    }

    // MARK: - Launch and search

    private func launch(extraArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = [stubArgument] + extraArguments
        addUIInterruptionMonitor(withDescription: "System alert") { alert in
            let allow = alert.buttons["Allow While Using App"]
            if allow.exists {
                allow.tap()
                return true
            }
            let once = alert.buttons["Allow Once"]
            if once.exists {
                once.tap()
                return true
            }
            return false
        }
        app.launch()
        assertPlannerVisible(app, timeout: 8)
        expandPlanningSheet(app)
        return app
    }

    /// The title lives in the sheet's navigation bar on iPhone and iPad.
    /// A regular-width sheet can expose it as a static text instead of the bar's label.
    private func assertPlannerVisible(_ app: XCUIApplication, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if app.navigationBars["Plan Ride"].exists || app.staticTexts["Plan Ride"].exists {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTFail("Plan Ride did not appear")
    }

    private func planFixedRoute(in app: XCUIApplication) {
        search("Test Origin", in: app)
        search("Test Destination", in: app)
        expandPlanningSheet(app)
        let names = waitForPublishedRecommendations(in: app)
        XCTAssertEqual(
            names,
            ["Pilot Madison", "On Route Fuel", "Shell Knoxville"],
            "The 100-mile stub plan did not match the fixture.\n\n\(diagnosticTree(app))"
        )
        assertNoEmptyGasMessage(in: app)
    }

    private func addOnRouteFuel(in app: XCUIApplication) {
        let before = completedReplanGeneration(in: app)
        search("On Route Fuel", in: app)
        XCTAssertTrue(identified("waypoint.On Route Fuel", in: app).waitForExistence(timeout: 5))
        assertReplanBanner(contains: "Fastest", since: before, in: app)
        waitForBannerToFinish(in: app)
        let names = waitForPublishedRecommendations(in: app)
        XCTAssertFalse(
            names.contains("On Route Fuel"),
            "On Route Fuel stayed a recommendation after it was a waypoint: \(names)\n\n\(diagnosticTree(app))"
        )
        XCTAssertFalse(fuel("On Route Fuel", checked: false, in: app).exists)
        XCTAssertFalse(fuel("On Route Fuel", checked: true, in: app).exists)
    }

    private func search(_ name: String, in app: XCUIApplication) {
        dismissKeyboard(app)
        expandPlanningSheet(app)
        let field = waitForPlaceSearch(in: app)
        scrollUntilHittable(field, in: app)
        // A field tucked under the sheet's navigation bar is still "hittable",
        // but typeText's tap lands on the bar and the field never takes focus.
        scrollSearchFieldBelowChrome(field, in: app)
        PlaceSearchTyping.type(name, into: field, in: app, avoidFocus: locksPlanningDetent)
        let result = app.buttons["searchResult.\(name)"]
        XCTAssertTrue(
            result.waitForExistence(timeout: 6),
            "Search result \(name) did not appear.\n\n\(diagnosticTree(app))"
        )
        scrollUntilHittable(result, in: app)
        result.tap()
        dismissKeyboard(app)
        expandPlanningSheet(app)
    }

    /// `isHittable` stays true while the field still sits under the sheet
    /// bar. `typeText` taps that overlap and the field never becomes first
    /// responder, which is the iPhone "no keyboard focus" failure.
    private func scrollSearchFieldBelowChrome(_ field: XCUIElement, in app: XCUIApplication) {
        let bar = app.navigationBars["Plan Ride"]
        let chromeBottom = (bar.exists ? bar.frame.maxY : 0) + 28
        let lowerBand = app.frame.height * 0.5
        var nudges = 0
        while nudges < 8 {
            guard field.exists, field.frame.height > 1 else { return }
            let midY = field.frame.midY
            // A medium card does not reach the top half of the screen. The
            // field only has to clear the navigation bar.
            if midY > chromeBottom, locksPlanningDetent || midY < lowerBand { return }
            nudgePlanningList(in: app, up: midY >= lowerBand)
            nudges += 1
        }
    }

    /// Tap the text itself, then wait for the keyboard that tap summoned.
    /// A keyboard left up by the previous search does not count.
    private func focusPlaceSearch(_ field: XCUIElement, in app: XCUIApplication) {
        dismissKeyboard(app)
        PlaceSearchTyping.focus(field, in: app)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
    }

    /// The planner uses a text field. iPhone exposes it as a text field;
    /// iPad's regular-width sheet can expose the same identifier on a search
    /// field or a plain descendant, and a prior scroll drops it out of the
    /// lazy list until the sheet is back at the top.
    private func waitForPlaceSearch(in app: XCUIApplication, timeout: TimeInterval = 12) -> XCUIElement {
        if locksPlanningDetent {
            // The sheet is already at medium. Expanding would make the fit
            // check the large detent, and scrolling to the top half of the
            // screen pulls the field out of a card that starts lower.
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if let field = placeSearchOnMediumSheet(in: app) {
                    return field
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            }
            XCTFail("Place search was not on the medium sheet\n\n\(diagnosticTree(app))")
            return app.textFields["placeSearch"]
        }
        expandPlanningSheet(app)
        scrollToTop(app)
        let deadline = Date().addingTimeInterval(timeout)
        var nudges = 0
        while Date() < deadline {
            if let field = placeSearchField(in: app) {
                return field
            }
            swipePlanningList(in: app, up: false)
            nudges += 1
            if nudges % 4 == 0 {
                expandPlanningSheet(app)
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        }
        XCTFail("Place search did not appear\n\n\(diagnosticTree(app))")
        return app.textFields["placeSearch"]
    }

    /// Any element carrying `placeSearch`, including the placeholder the
    /// iPad sheet uses when the identifier is not on a text field.
    private func placeSearchField(in app: XCUIApplication) -> XCUIElement? {
        let identified = [
            app.textFields["placeSearch"],
            app.searchFields["placeSearch"],
            app.textViews["placeSearch"],
            app.otherElements["placeSearch"],
            app.descendants(matching: .any).matching(identifier: "placeSearch").firstMatch
        ]
        for field in identified where field.exists {
            return field
        }
        let byPlaceholder = app.descendants(matching: .any).matching(
            NSPredicate(format: "placeholderValue CONTAINS[c] 'destination' OR label == 'Add a destination or stop'")
        ).firstMatch
        if byPlaceholder.exists {
            return byPlaceholder
        }
        return nil
    }

    /// Navigate stays in the summary for as long as the route has legs. It is
    /// not removed by a replan. A half-list fling jumps over that one row, so
    /// walk down from the search field in short steps.
    private func waitForNavigate(in app: XCUIApplication, timeout: TimeInterval = 20) {
        expandPlanningSheet(app)
        scrollToTop(app)
        let deadline = Date().addingTimeInterval(timeout)
        var down = 0
        while Date() < deadline {
            if navigateButton(in: app).exists { return }
            if down >= 10 {
                scrollToTop(app)
                down = 0
            } else {
                nudgePlanningList(in: app, up: true)
                down += 1
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        }
        let labeled = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'Navigate'"))
            .firstMatch
        XCTFail(
            "Navigate did not appear. id=\(identified("navigate", in: app).exists) label=\(labeled.exists) '\(labeled.label)'\n\n\(diagnosticTree(app))"
        )
    }

    /// The summary hand-off. Identifier first: the symbol on the button can
    /// change the accessibility label without changing the control.
    private func navigateButton(in app: XCUIApplication) -> XCUIElement {
        let byID = identified("navigate", in: app)
        if byID.exists { return byID }
        let button = app.buttons["Navigate"].firstMatch
        if button.exists { return button }
        return app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Navigate' OR label BEGINSWITH 'Navigate,'"))
            .firstMatch
    }

    /// A short, slow drag. The planning-list swipe is half the sheet and
    /// keeps going after the finger lifts, which skips the Navigate row.
    private func nudgePlanningList(in app: XCUIApplication, up: Bool) {
        let list = planningList(in: app)
        guard list.elementType != .application, list.exists, list.frame.width > 40, list.frame.height > 40 else {
            swipePlanningList(in: app, up: up)
            return
        }
        let startY: CGFloat = up ? 0.58 : 0.42
        let endY: CGFloat = up ? 0.42 : 0.58
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: startY))
        let end = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: endY))
        start.press(forDuration: 0.25, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.2)
    }

    private func tapApply(in app: XCUIApplication) {
        let buttons = app.buttons.matching(identifier: "applyStops")
        XCTAssertTrue(buttons.firstMatch.waitForExistence(timeout: 3))
        // The summary Apply sits under the Plan Ride bar. XCTest still calls
        // that frame hittable, and a center tap lands on the bar. The checked
        // stop stays checked and the waypoint marker never changes.
        var previousFrames = ""
        var stuck = 0
        for _ in 0..<16 {
            recoverCollapsedPhoneSheet(app)
            if let button = uncoveredApplyButton(in: app) {
                button.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                return
            }
            let frames = applyButtonFrameDescription(in: app)
            if frames == previousFrames {
                stuck += 1
            } else {
                stuck = 0
                previousFrames = frames
            }
            let chrome = planningChromeBottom(in: app)
            let onScreen = onScreenApplyButtons(in: app)
            let overlapped = !onScreen.isEmpty && onScreen.allSatisfy { $0.frame.minY < chrome }
            swipePlanningList(in: app, up: onScreen.isEmpty || !overlapped || stuck >= 2)
        }
        XCTFail("Apply was not on screen\n\n\(diagnosticTree(app))")
    }

    /// Bottom of the Plan Ride bar. Rows drawn underneath it are not tappable.
    private func planningChromeBottom(in app: XCUIApplication) -> CGFloat {
        let bar = app.navigationBars["Plan Ride"]
        guard bar.exists else { return 0 }
        return bar.frame.maxY
    }

    /// An Apply button whose whole frame is below the navigation bar, so the
    /// center tap hits the button.
    private func uncoveredApplyButton(in app: XCUIApplication) -> XCUIElement? {
        let chrome = planningChromeBottom(in: app)
        let list = planningList(in: app)
        var match: XCUIElement?
        for button in onScreenApplyButtons(in: app) {
            guard button.frame.minY >= chrome + 1 else { continue }
            guard button.frame.maxY <= app.frame.maxY - 4 else { continue }
            if list.exists, list.frame.height > 40 {
                guard button.frame.midY > list.frame.minY, button.frame.midY < list.frame.maxY - 4 else { continue }
            }
            if match == nil || button.frame.minY > (match?.frame.minY ?? 0) {
                match = button
            }
        }
        return match
    }

    private func onScreenApplyButtons(in app: XCUIApplication) -> [XCUIElement] {
        let buttons = app.buttons.matching(identifier: "applyStops")
        var onScreen: [XCUIElement] = []
        for index in 0..<buttons.count {
            let button = buttons.element(boundBy: index)
            guard button.exists, button.frame.height > 20, button.frame.width > 40 else { continue }
            guard app.frame.intersects(button.frame) else { continue }
            onScreen.append(button)
        }
        return onScreen
    }

    private func applyButtonFrameDescription(in app: XCUIApplication) -> String {
        onScreenApplyButtons(in: app)
            .map { "\(Int($0.frame.minY)):\(Int($0.frame.height))" }
            .joined(separator: ",")
    }

    private func tapSelectRecommended(in app: XCUIApplication) {
        let select = reveal("selectRecommended", in: app)
        scrollUntilHittable(select, in: app)
        let before = completedReplanGeneration(in: app)
        select.tap()
        assertReplanBanner(contains: "Fastest", since: before, in: app)
        waitForBannerToFinish(in: app)
        assertWaypointListed("Pilot Madison", in: app)
    }

    // MARK: - Route style

    private func selectRouteStyle(_ style: String, in app: XCUIApplication) -> Int {
        expandPlanningSheet(app)
        // Suggested Gas starts open, above this picker, until a fuel stop is
        // applied. A 20s clock ran out on iPad after a handful of swipes,
        // one drag short of the row.
        var picker = routeStyleControl(in: app)
        if picker == nil {
            picker = scrollDownToRouteStyle(in: app)
        }
        if picker == nil {
            scrollToTop(app, expandSheet: false)
            picker = routeStyleControl(in: app) ?? scrollDownToRouteStyle(in: app)
        }
        guard let picker else {
            XCTFail("Route style control did not appear.\n\n\(diagnosticTree(app))")
            return completedReplanGeneration(in: app)
        }
        let before = completedReplanGeneration(in: app)
        scrollUntilHittable(picker, in: app)
        // The open gas list and the highlights put this picker at the bottom
        // edge. An iPad menu opened from there sits off the sheet and Twisty
        // exists but is not hittable. Lift the anchor into the upper half.
        var lifts = 0
        while picker.exists, picker.frame.midY > app.frame.height * 0.45, lifts < 8 {
            nudgePlanningList(in: app, up: true)
            lifts += 1
        }
        if !picker.isHittable {
            scrollUntilHittable(picker, in: app)
        }
        picker.tap()

        let started = Date()
        let optionDeadline = started.addingTimeInterval(5)
        while Date() < optionDeadline {
            // Give the menu a moment to become hittable. A coordinate tap
            // before that can hit the closed picker instead of Twisty.
            let allowCoordinate = Date().timeIntervalSince(started) > 1.5
            if tapRouteStyleOption(style, in: app, allowCoordinate: allowCoordinate) { return before }
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTFail("Route style \(style) was not hittable")
        return before
    }

    private func routeStyleControl(in app: XCUIApplication) -> XCUIElement? {
        let byID = identified("routeStylePicker", in: app)
        if byID.exists { return byID }
        let byLabel = app.buttons["Route style"]
        if byLabel.exists { return byLabel }
        return nil
    }

    /// One downward pass. Stops when the picker is in the tree, or when the
    /// lowest list button stops changing, which is the end of the list.
    private func scrollDownToRouteStyle(in app: XCUIApplication) -> XCUIElement? {
        var lastProbe = ""
        var stalled = 0
        for _ in 0..<24 {
            swipePlanningList(in: app, up: true)
            if let found = routeStyleControl(in: app) { return found }
            let probe = lowestPlanningButton(in: app)
            if !probe.isEmpty, probe == lastProbe {
                stalled += 1
                if stalled >= 2 { return nil }
            } else {
                stalled = 0
            }
            lastProbe = probe
        }
        return routeStyleControl(in: app)
    }

    /// Identifier and position of the lowest button currently inside the list.
    /// Unchanged across two drags means the list did not move.
    private func lowestPlanningButton(in app: XCUIApplication) -> String {
        let list = planningList(in: app)
        guard list.exists, list.frame.height > 40 else { return "" }
        let visible = list.frame.insetBy(dx: 4, dy: 12)
        var bestY = -CGFloat.greatestFiniteMagnitude
        var best = ""
        for element in list.buttons.allElementsBoundByIndex where element.exists {
            let frame = element.frame
            guard frame.height > 8, visible.intersects(frame), frame.minY >= bestY else { continue }
            bestY = frame.minY
            let id = element.identifier
            best = id.isEmpty ? element.label : "\(id)@\(Int(frame.minY))"
        }
        return best
    }

    /// Menu row for `style`. Prefer a hittable control. A visible iPad popover
    /// row can report not hittable while its center is still on screen; a
    /// coordinate tap hits that point.
    private func tapRouteStyleOption(
        _ style: String,
        in app: XCUIApplication,
        allowCoordinate: Bool
    ) -> Bool {
        var candidates = [identified("routeStyleOption.\(style)", in: app)]
        let labeled = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", style))
        for index in 0..<labeled.count {
            let element = labeled.element(boundBy: index)
            // The sheet keeps the current style mounted even when the menu
            // is open. That label is the style name, and it is not a choice.
            if element.identifier == "activeRouteStyle" { continue }
            candidates.append(element)
        }
        let visible = candidates.filter { option in
            guard option.exists, option.frame.width > 8, option.frame.height > 8 else { return false }
            return app.frame.contains(CGPoint(x: option.frame.midX, y: option.frame.midY))
        }
        if let hittable = visible.first(where: \.isHittable) {
            hittable.tap()
            return true
        }
        if allowCoordinate, let option = visible.first {
            option.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
            return true
        }
        return false
    }

    // MARK: - Assertions

    private func assertReplanBanner(contains style: String, since before: Int, in app: XCUIApplication) {
        // The stub is still calculating when this starts. Look immediately.
        // Scrolling the sheet to the top first used to burn the whole
        // request, and the banner is only up while that request runs.
        // `before` is the publish count sampled before the tap. A cached
        // Fastest leg can publish before the next poll, so the banner text
        // is gone and the sheet marker is the proof it landed.
        if bannerShows(style, in: app) { return }
        if replanDidComplete(style, since: before, in: app) { return }
        let deadline = Date().addingTimeInterval(20)
        var lastLabel = ""
        while Date() < deadline {
            if bannerShows(style, in: app, lastLabel: &lastLabel) { return }
            if replanDidComplete(style, since: before, in: app) { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        }
        if bannerShows(style, in: app, lastLabel: &lastLabel) { return }
        if replanDidComplete(style, since: before, in: app) { return }
        let bannerIDs = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier CONTAINS 'replan' OR identifier == 'activeRouteStyle' OR identifier == 'lastCompletedReplanStyle'"))
            .allElementsBoundByIndex
            .map { "\($0.identifier) label=\($0.label) value=\($0.value ?? "")" }
            .joined(separator: "\n")
        XCTFail("Replanning banner for \(style) did not appear (last label: \(lastLabel), since \(before))\nBanner ids:\n\(bannerIDs)\n\n\(diagnosticTree(app))")
    }

    /// True once this action's line has published and the banner is down.
    /// The generation has to move, so a Fastest plan already on screen does
    /// not count. A failed route does not publish, so it does not count either.
    private func replanDidComplete(_ style: String, since before: Int, in app: XCUIApplication) -> Bool {
        if replanBannerIsUp(in: app) { return false }
        let failed = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Routing failed'")).firstMatch.exists
            || app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'No route found'")).firstMatch.exists
        if failed { return false }
        guard let done = completedReplan(in: app) else { return false }
        guard done.generation > before else { return false }
        return done.style == style || done.style.hasPrefix(style)
    }

    /// `style|generation` from the sheet marker. Nil before the first publish
    /// and when the element is not in the tree yet.
    private func completedReplan(in app: XCUIApplication) -> (style: String, generation: Int)? {
        let marker = identified("lastCompletedReplanStyle", in: app)
        guard marker.exists else { return nil }
        let fromValue = marker.value as? String
        let raw: String
        if let fromValue, fromValue.contains("|") {
            raw = fromValue
        } else {
            raw = marker.label
        }
        let parts = raw.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, let generation = Int(parts[1]) else { return nil }
        return (parts[0], generation)
    }

    private func completedReplanGeneration(in app: XCUIApplication) -> Int {
        completedReplan(in: app)?.generation ?? 0
    }

    /// Names from the sheet marker that tracks `waypoints`. Nil when that
    /// element is not in the tree yet. Does not scroll or drag the grabber.
    private func committedWaypointNames(in app: XCUIApplication) -> [String]? {
        let marker = identified("committedWaypoints", in: app)
        guard marker.exists else { return nil }
        let fromValue = marker.value as? String
        let raw: String
        if let fromValue, !fromValue.isEmpty {
            raw = fromValue
        } else {
            raw = marker.label
        }
        guard !raw.isEmpty else { return nil }
        if raw == "none" { return [] }
        return raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
    }

    /// Apply has put `name` on the ride, and that ride's line has published.
    /// The deadline only fails the test. A quiet banner is not success.
    private func assertStopCommitted(
        _ name: String,
        replanned style: String,
        since before: Int,
        in app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(30)
        var lastNames: [String]?
        while Date() < deadline {
            if let names = committedWaypointNames(in: app) {
                lastNames = names
            }
            let committed = lastNames?.contains(name) ?? false
            let published = replanDidComplete(style, since: before, in: app)
            if committed && published { return }
            if published, lastNames != nil, !committed { break }
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        }
        let shown = lastNames?.joined(separator: "|") ?? "missing"
        let committed = lastNames?.contains(name) ?? false
        if !committed {
            XCTFail(
                """
                Apply did not commit \(name) into route waypoints.
                Committed: \(shown)
                \(diagnosticTree(app))
                """,
                file: file,
                line: line
            )
            return
        }
        XCTFail(
            """
            \(name) was committed but the replan did not publish.
            Committed: \(shown)
            Since generation: \(before)
            \(diagnosticTree(app))
            """,
            file: file,
            line: line
        )
    }

    private func waitForBannerToFinish(in app: XCUIApplication) {
        let deadline = Date().addingTimeInterval(25)
        var quiet = 0
        while Date() < deadline {
            if !replanBannerIsUp(in: app) {
                quiet += 1
                if quiet >= 2 { return }
            } else {
                quiet = 0
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        XCTFail("Replanning banner did not finish\n\n\(diagnosticTree(app))")
    }

    /// True when some on-screen banner names `style`. Map chip and sheet
    /// copy can both exist on iPad; `firstMatch` may be the idle placeholder.
    private func bannerShows(
        _ style: String,
        in app: XCUIApplication,
        lastLabel: inout String
    ) -> Bool {
        // One predicate query per check. Reading `count`, then
        // `element(boundBy:)`, then `.label` raced the banner: on a long
        // route it can come down between those reads, and XCUITest then
        // fails the test with "No matches found for replanBanner" instead of
        // returning false (build 11, line 1130). `exists` on a resolved
        // query never fails the test.
        let styled = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'replanBanner' AND label CONTAINS[c] %@", style
        )).firstMatch
        if styled.exists {
            lastLabel = style
            return true
        }
        let status = app.descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@", "Replanning for \(style)")
        ).firstMatch
        if status.exists {
            lastLabel = "Replanning for \(style)"
            return true
        }
        let other = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'replanBanner' AND label CONTAINS[c] 'Replanning'"
        )).firstMatch
        if other.exists {
            lastLabel = "Replanning (other style)"
        }
        return false
    }

    private func bannerShows(_ style: String, in app: XCUIApplication) -> Bool {
        var unused = ""
        return bannerShows(style, in: app, lastLabel: &unused)
    }

    /// True only while some element is actually saying "Replanning". An idle
    /// placeholder that still carries `replanBanner` does not count, which is
    /// what left the iPad style test waiting after the line had landed.
    /// Predicate queries only, so a banner that disappears mid-check reads
    /// as down instead of failing the test.
    private func replanBannerIsUp(in app: XCUIApplication) -> Bool {
        let banner = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'replanBanner' AND label CONTAINS[c] 'Replanning'"
        )).firstMatch
        if banner.exists { return true }
        return app.staticTexts.matching(
            NSPredicate(format: "label BEGINSWITH 'Replanning for'")
        ).firstMatch.exists
    }

    /// Names the summary is currently recommending, in ride order. Empty
    /// while a replan has cleared the rows and not published the next plan.
    private func publishedFuelNames(in app: XCUIApplication) -> [String] {
        let element = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'recommendedFuelPlan.'"))
            .firstMatch
        guard element.exists else { return [] }
        let suffix = String(element.identifier.dropFirst("recommendedFuelPlan.".count))
        guard !suffix.isEmpty else { return [] }
        return suffix.split(separator: "|").map(String.init)
    }

    /// Scrolls until every station the planner published is a fuel row or,
    /// after Apply, a waypoint. A map pin alone does not count. The plan id
    /// and a lower row do not have to be on screen in the same frame.
    private func waitForPublishedRecommendations(
        in app: XCUIApplication,
        timeout: TimeInterval = 25
    ) -> [String] {
        expandPlanningSheet(app)
        scrollToTop(app)
        let deadline = Date().addingTimeInterval(timeout)
        var down = 0
        var latest: [String] = []
        var confirmed = Set<String>()
        while Date() < deadline {
            let published = publishedFuelNames(in: app)
            if !published.isEmpty && published != latest {
                latest = published
                confirmed = confirmed.filter { published.contains($0) }
            }
            for name in latest where fuelStopOrWaypoint(name, in: app) {
                confirmed.insert(name)
            }
            if !latest.isEmpty, latest.allSatisfy({ confirmed.contains($0) }) {
                return latest
            }
            if down >= 4 {
                scrollToTop(app)
                down = 0
            } else {
                swipePlanningList(in: app, up: true)
                down += 1
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.12))
        }
        let detail = latest.map { name -> String in
            let row = fuelListed(name, in: app) || fuelRowLabel(name, in: app).exists
            let waypoint = identified("waypoint.\(name)", in: app).exists
            let pin = mapShowsStation(name, in: app)
            let seen = confirmed.contains(name)
            return "\(name) row=\(row) waypoint=\(waypoint) pin=\(pin) seen=\(seen)"
        }.joined(separator: "\n")
        XCTFail("Published fuel plan did not appear as rows.\nplan=\(latest)\n\(detail)\n\n\(diagnosticTree(app))")
        return latest
    }

    /// A recommended stop leaves the fuel list once Apply makes it a waypoint.
    private func fuelStopOrWaypoint(_ name: String, in app: XCUIApplication) -> Bool {
        fuelListed(name, in: app)
            || fuelRowLabel(name, in: app).exists
            || identified("waypoint.\(name)", in: app).exists
    }

    /// List rows read "Fuel stop N: Name …". Map pins use the bare name, so
    /// this does not treat a pin as the fuel row.
    private func fuelRowLabel(_ name: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'Fuel stop' AND label CONTAINS %@", name))
            .firstMatch
    }

    private func assertReplanDoesNotClaimTheRoadIsEmpty(in app: XCUIApplication) {
        let deadline = Date().addingTimeInterval(20)
        var settled = false
        var swipes = 0
        while Date() < deadline {
            assertNoEmptyGasMessage(in: app)
            let searching = app.staticTexts["Searching for gas along the route…"].exists
                || app.staticTexts["Searching along your route…"].exists
                || replanBannerIsUp(in: app)
            let station = ["Pilot Madison", "On Route Fuel", "Shell Knoxville", "Quick Stop", "Home Fuel"]
                .contains { name in
                    fuelListed(name, in: app)
                        || fuelRowLabel(name, in: app).exists
                        || mapShowsStation(name, in: app)
                }
            if !searching && station {
                settled = true
                break
            }
            if swipes >= 12 {
                scrollToTop(app)
                swipes = 0
            } else {
                swipePlanningList(in: app, up: true)
                swipes += 1
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        assertNoEmptyGasMessage(in: app)
        XCTAssertTrue(settled, "Tank or departure change did not finish with gas still listed\n\n\(diagnosticTree(app))")
    }

    /// Fuel rows are buttons whose label includes the mile marker. Match the
    /// identifier, which stays on the row whether or not it is checked.
    private func fuelListed(_ name: String, in app: XCUIApplication) -> Bool {
        fuel(name, checked: false, in: app).exists || fuel(name, checked: true, in: app).exists
    }

    private func assertNoEmptyGasMessage(in app: XCUIApplication) {
        XCTAssertFalse(app.staticTexts[noGasCopy].exists)
        XCTAssertFalse(identified("noGasStations", in: app).exists)
        XCTAssertFalse(app.staticTexts[gasFailedCopy].exists)
    }

    private func routeGeneration(in app: XCUIApplication) -> Int {
        scrollToTop(app)
        var element = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'routeGeneration.'"))
            .firstMatch
        var swipes = 0
        while !element.exists && swipes < 6 {
            swipePlanningList(in: app, up: true)
            element = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'routeGeneration.'"))
                .firstMatch
            swipes += 1
        }
        XCTAssertTrue(element.exists, "Route generation was not exposed.\n\n\(diagnosticTree(app))")
        let suffix = element.identifier.split(separator: ".").last.map(String.init) ?? ""
        return Int(suffix) ?? -1
    }

    /// `waypoint.<name>` only. Highlight identifiers start with `highlight.`
    /// and must not be read as another stop of the same name.
    private func waypointName(from identifier: String) -> String? {
        let prefix = "waypoint."
        guard identifier.hasPrefix(prefix) else { return nil }
        let name = String(identifier.dropFirst(prefix.count))
        guard !name.isEmpty else { return nil }
        return name
    }

    /// True when `names` can be found in `ordered` from left to right.
    /// A repeated name has to occur again later in `ordered`; one earlier
    /// copy does not hide a second stop.
    private func namesAreOrderedSubset(_ names: [String], of ordered: [String]) -> Bool {
        var cursor = ordered.startIndex
        for name in names {
            guard let found = ordered[cursor...].firstIndex(of: name) else { return false }
            cursor = ordered.index(after: found)
        }
        return true
    }

    private func waypointNames(in app: XCUIApplication, expandSheet: Bool = true) -> [String] {
        dismissKeyboard(app)
        if expandSheet { expandPlanningSheet(app) }
        scrollToTop(app, expandSheet: expandSheet)
        var ordered: [String] = []
        func visibleNames() -> [String] {
            let elements = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'waypoint.'"))
                .allElementsBoundByIndex
                // On screen only. The lazy list keeps some cells it has
                // scrolled past and has not built others yet: on iPad the
                // destination row sat below the sheet (not hittable) while
                // Shell Knoxville above it had no cell, so this screen read
                // [.., Bare Overlook, Test Destination] and the next one
                // appended the real tail again.
                .filter { $0.exists && $0.frame.height > 1 && $0.isHittable }
                .sorted { $0.frame.minY < $1.frame.minY }
            var names: [String] = []
            var lastFrame: CGRect = .null
            for element in elements {
                // Ride Highlight ids (`highlight.<name>.…`) are not stops on
                // the ride. Only the waypoint prefix counts, even when a
                // highlight row is on screen beside the route list.
                guard let name = waypointName(from: element.identifier) else { continue }
                // The row, its representation, and the title text share one
                // id. Overlapping frames are that one stop. A second stop
                // with the same name is the next row down and does not overlap.
                let slop = lastFrame.insetBy(dx: 0, dy: -2)
                if names.last == name, slop.intersects(element.frame) {
                    lastFrame = lastFrame.union(element.frame)
                    continue
                }
                names.append(name)
                lastFrame = element.frame
            }
            return names
        }
        func absorb(_ names: [String]) {
            guard !names.isEmpty else { return }
            if ordered.isEmpty {
                ordered = names
                return
            }
            // Scrolling past highlights brings the same route rows back.
            // Appending that screen again is how one stop was counted twice.
            if namesAreOrderedSubset(names, of: ordered) { return }
            let limit = min(ordered.count, names.count)
            for overlap in stride(from: limit, through: 0, by: -1) {
                if Array(ordered.suffix(overlap)) == Array(names.prefix(overlap)) {
                    ordered.append(contentsOf: names.dropFirst(overlap))
                    return
                }
            }
            ordered.append(contentsOf: names)
        }
        absorb(visibleNames())
        for _ in 0..<12 {
            swipePlanningList(in: app, up: true)
            absorb(visibleNames())
        }
        return ordered
    }

    private func fuel(_ name: String, checked: Bool, in app: XCUIApplication) -> XCUIElement {
        identified("fuelStop.\(name).\(checked ? "checked" : "unchecked")", in: app)
    }

    private func identified(_ id: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func scrollUntilHittable(_ element: XCUIElement, in app: XCUIApplication, maxSwipes: Int = 8) {
        expandPlanningSheet(app)
        var swipes = 0
        while !element.isHittable && swipes < maxSwipes {
            swipePlanningList(in: app, up: !element.exists || element.frame.minY > app.frame.midY)
            swipes += 1
        }
        XCTAssertTrue(element.isHittable, "Control was not on screen.\n\n\(diagnosticTree(app))")
    }

    /// Route rows only. Map pins use the bare station name and are not stops
    /// on the ride. The failure names the rows that were found so a pin dump
    /// is not read as a duplicate list.
    private func assertWaypointListed(
        _ name: String,
        in app: XCUIApplication,
        expandSheet: Bool = true,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if expandSheet { expandPlanningSheet(app) }
        scrollToTop(app, expandSheet: expandSheet)
        var names = waypointNames(in: app, expandSheet: expandSheet)
        if !names.contains(name) {
            scrollToTop(app, expandSheet: expandSheet)
            names = waypointNames(in: app, expandSheet: expandSheet)
        }
        let pins = ["Pilot Madison", "On Route Fuel", "Shell Knoxville", "Quick Stop", "Home Fuel"]
            .filter { mapShowsStation($0, in: app) }
        let committed = committedWaypointNames(in: app)?.joined(separator: "|") ?? "missing"
        XCTAssertTrue(
            names.contains(name),
            """
            \(name) was not a route row.
            Route rows: \(names)
            Committed waypoints: \(committed)
            Map pins: \(pins)
            \(diagnosticTree(app))
            """,
            file: file,
            line: line
        )
    }

    /// The row never appeared, including after a pass down the list and back.
    private func assertPlanningRowAbsent(
        _ id: String,
        in app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        scrollToTop(app, expandSheet: false)
        let probe = scrollPlanningListUntilExists(id, in: app, maxSwipes: 10, expandSheet: false)
        XCTAssertFalse(
            probe.exists,
            "\(id) was on the planning list\n\(diagnosticTree(app))",
            file: file,
            line: line
        )
    }

    /// Map chips sit above the sheet. A large detent covers them on iPhone,
    /// so the sheet is lowered before the tap and opened again after.
    private func selectCategory(_ name: String, in app: XCUIApplication) {
        let chip = app.buttons[name].firstMatch
        if !chip.exists || !chip.isHittable {
            let grabber = app.buttons["Sheet Grabber"]
            if grabber.exists {
                let start = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                let bottom = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9))
                start.press(forDuration: 0.05, thenDragTo: bottom)
                RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            }
        }
        XCTAssertTrue(chip.waitForExistence(timeout: 3), diagnosticTree(app))
        if chip.isHittable {
            chip.tap()
        } else {
            chip.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        }
        expandPlanningSheet(app)
    }

    /// Brings a planning-list row into the accessibility tree.
    ///
    /// Scrolls `planningList` only on iPad. Dragging that floating sheet's
    /// grabber resizes it and the hotel rows leave the list. On iPhone a
    /// downward swipe at the top of the list collapses the sheet, and the
    /// row is simply off the short detent — reopen that sheet, then scroll.
    /// A check replaces the identifier on the row that was just tapped, so
    /// this waits at the current offset before any drag.
    private func revealPlanningRow(_ id: String, in app: XCUIApplication) -> XCUIElement {
        recoverCollapsedPhoneSheet(app)
        if let found = waitForControl(id, in: app, timeout: 1.5) { return found }
        let nearby = scrollPlanningListUntilExists(id, in: app, maxSwipes: 12, expandSheet: false)
        if nearby.exists { return nearby }
        recoverCollapsedPhoneSheet(app)
        scrollToTop(app, expandSheet: false)
        let fromTop = scrollPlanningListUntilExists(id, in: app, maxSwipes: 16, expandSheet: false)
        if fromTop.exists { return fromTop }
        let revealed = reveal(id, in: app, expandSheet: false)
        if revealed.exists { return revealed }
        recoverCollapsedPhoneSheet(app)
        if let found = waitForControl(id, in: app, timeout: 1.5) { return found }
        let afterOpen = scrollPlanningListUntilExists(id, in: app, maxSwipes: 12, expandSheet: false)
        return afterOpen.exists ? afterOpen : revealed
    }

    /// The row's frame sits fully inside the list, not merely overlapping it.
    /// A hotel clipped on the iPad sheet's bottom edge reports hittable while
    /// the tap lands outside the list.
    private func scrollUntilInsidePlanningList(
        _ element: XCUIElement,
        in app: XCUIApplication
    ) {
        var nudges = 0
        while nudges < 10 {
            recoverCollapsedPhoneSheet(app)
            let list = planningList(in: app)
            if element.exists, element.isHittable, rowFrame(element, isInside: list) {
                return
            }
            let listFrame = list.frame
            let frame = element.exists ? element.frame : .zero
            let clippedBelow = frame.maxY > listFrame.maxY - 12
            let clippedAbove = frame.minY < listFrame.minY + 12
            let up = !element.exists || frame.height < 2 || clippedBelow || (!clippedAbove && frame.midY > listFrame.midY)
            nudgePlanningList(in: app, up: up)
            nudges += 1
        }
        recoverCollapsedPhoneSheet(app)
        let list = planningList(in: app)
        let rowFrameText = element.exists ? "\(element.frame)" : "missing"
        XCTAssertTrue(
            element.exists && element.isHittable && rowFrame(element, isInside: list),
            "Row was clipped by the planning list.\nrow=\(rowFrameText) list=\(list.frame)\n\(diagnosticTree(app))"
        )
    }

    private func rowFrame(_ element: XCUIElement, isInside list: XCUIElement) -> Bool {
        guard element.exists, list.exists, element.frame.width > 2, element.frame.height > 2 else { return false }
        guard list.frame.width > 40, list.frame.height > 40 else { return false }
        return list.frame.insetBy(dx: 4, dy: 12).contains(element.frame)
    }

    /// The circle sits on the trailing edge of the hotel button. The button's
    /// center is the title, and on a short iPad sheet that point can fall on
    /// the clip even when the circle is on screen.
    private func tapHotelRadio(_ row: XCUIElement) {
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.26)).tap()
    }

    /// Scrolls `planningList` from its current offset until `identifier` exists.
    /// Swipes down first (Leave later sits below the tank slider), then back
    /// up in case a drag passed the row. The count is bounded.
    private func scrollPlanningListUntilExists(
        _ identifier: String,
        in app: XCUIApplication,
        maxSwipes: Int,
        expandSheet: Bool = true
    ) -> XCUIElement {
        if expandSheet { expandPlanningSheet(app) }
        recoverCollapsedPhoneSheet(app)
        if let found = control(identifier, in: app) { return found }
        for pass in 0..<2 {
            let up = pass == 0
            for _ in 0..<maxSwipes {
                dragPlanningList(in: app, up: up)
                // Finger moving down at the top of the list collapses the
                // iPhone sheet instead of scrolling. Reopen before the next poll.
                if !up { recoverCollapsedPhoneSheet(app) }
                if let found = waitForControl(identifier, in: app, timeout: 0.6) { return found }
            }
        }
        recoverCollapsedPhoneSheet(app)
        return identified(identifier, in: app)
    }

    private func control(_ identifier: String, in app: XCUIApplication) -> XCUIElement? {
        let any = identified(identifier, in: app)
        if any.exists { return any }
        let toggle = app.switches[identifier]
        if toggle.exists { return toggle }
        return nil
    }

    private func waitForControl(
        _ identifier: String,
        in app: XCUIApplication,
        timeout: TimeInterval
    ) -> XCUIElement? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let found = control(identifier, in: app) { return found }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return control(identifier, in: app)
    }

    /// A planning-list drag of about a third of the sheet. Slow, and held at
    /// the end, so the lazy row is created instead of flung past the poll.
    private func dragPlanningList(in app: XCUIApplication, up: Bool) {
        let list = planningList(in: app)
        guard list.elementType != .application, list.exists, list.frame.width > 40, list.frame.height > 40 else {
            swipePlanningList(in: app, up: up)
            return
        }
        let startY: CGFloat = up ? 0.78 : 0.32
        let endY: CGFloat = up ? 0.42 : 0.68
        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: startY))
        let end = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: endY))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.15)
    }

    /// Brings `id` on screen. Does not fail; callers assert and attach the tree.
    ///
    /// Walks down by nudge until the row exists or the list stops moving.
    /// A wall-clock limit expired on iPad while the open gas list was still
    /// above the row: each nudge takes longer than the clock allowed for.
    private func reveal(_ id: String, in app: XCUIApplication, expandSheet: Bool = true) -> XCUIElement {
        revealEither([id], in: app, expandSheet: expandSheet)
    }

    private func revealEither(_ ids: [String], in app: XCUIApplication, expandSheet: Bool = true) -> XCUIElement {
        if expandSheet { expandPlanningSheet(app) }
        scrollToTop(app, expandSheet: expandSheet)
        if let found = firstExisting(ids, in: app) { return found }
        if let found = nudgeUntilListed(ids, in: app) { return found }
        scrollToTop(app, expandSheet: expandSheet)
        if let found = firstExisting(ids, in: app) { return found }
        if let found = nudgeUntilListed(ids, in: app) { return found }
        return identified(ids[0], in: app)
    }

    private func firstExisting(_ ids: [String], in app: XCUIApplication) -> XCUIElement? {
        for id in ids {
            let element = identified(id, in: app)
            if element.exists { return element }
        }
        return nil
    }

    /// Short nudges, not half-list swipes: a long drag jumps the highlight rows.
    /// Stops at the list end, when the lowest button stops moving.
    private func nudgeUntilListed(_ ids: [String], in app: XCUIApplication) -> XCUIElement? {
        var lastProbe = ""
        var stalled = 0
        for _ in 0..<48 {
            nudgePlanningList(in: app, up: true)
            if let found = firstExisting(ids, in: app) { return found }
            let probe = lowestPlanningButton(in: app)
            if !probe.isEmpty, probe == lastProbe {
                stalled += 1
                if stalled >= 2 { return nil }
            } else {
                stalled = 0
            }
            lastProbe = probe
        }
        return firstExisting(ids, in: app)
    }

    private struct FuelScan: CustomStringConvertible {
        var identifiers: [String]
        var labels: [String]

        func mentions(_ name: String) -> Bool {
            identifiers.contains { $0.contains(name) } || labels.contains { $0.contains(name) }
        }

        /// Checked state lives on the identifier. A "Fuel stop" label still
        /// counts as unchecked, which is how a List cell exposes the row when
        /// it does not forward the button's identifier.
        func shows(_ name: String, checked: Bool) -> Bool {
            let suffix = checked ? "checked" : "unchecked"
            if identifiers.contains("fuelStop.\(name).\(suffix)") { return true }
            if checked { return false }
            return labels.contains { $0.contains("Fuel stop") && $0.contains(name) }
        }

        var description: String {
            "ids=\(identifiers) labels=\(labels)"
        }
    }

    private func assertFuelRow(
        _ name: String,
        checked: Bool,
        in scan: FuelScan,
        app: XCUIApplication,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(
            scan.shows(name, checked: checked),
            "\(name) checked=\(checked) was not in the fuel list. \(scan)\n\(diagnosticTree(app))",
            file: file,
            line: line
        )
    }

    private func scanFuelRows(in app: XCUIApplication) -> FuelScan {
        dismissKeyboard(app)
        expandPlanningSheet(app)
        scrollToTop(app)
        var identifiers: [String] = []
        var labels: [String] = []
        var seenIDs = Set<String>()
        var seenLabels = Set<String>()
        func collect() {
            let idElements = app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH 'fuelStop.'"))
                .allElementsBoundByIndex
            for element in idElements where element.exists && seenIDs.insert(element.identifier).inserted {
                identifiers.append(element.identifier)
            }
            let labelElements = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS 'Fuel stop'"))
                .allElementsBoundByIndex
            for element in labelElements where element.exists && seenLabels.insert(element.label).inserted {
                labels.append(element.label)
            }
        }
        collect()
        for _ in 0..<8 {
            swipePlanningList(in: app, up: true)
            collect()
        }
        return FuelScan(identifiers: identifiers, labels: labels)
    }

    /// Full accessibility hierarchy. The first lines are the map, so a prefix
    /// clip hid the planning list and made a missing fuel row look like the
    /// whole failure.
    private func diagnosticTree(_ app: XCUIApplication) -> String {
        let full = app.debugDescription
        let keywords = [
            "fuelStop", "Fuel stop", "recommendedFuelPlan", "Pilot", "Madison", "Shell", "On Route",
            "Quick Stop", "Home Fuel", "selectRecommended", "tankRange",
            "leaveLater", "routeStyle", "waypoint.", "noGas", "replan",
            "Plan Ride", "gas station", "Navigate", "Apply", "placeSearch",
            "rideHighlights", "Ride Highlights", "highlight.", "Tallulah", "Bare Overlook",
            "gasListHeader", "gasDay", "gasLeg", "gasCandidate", "foodListHeader", "highlightsListHeader",
            "Suggested Gas", "Alt ",
            "routeMapFrame", "mapFitInsets", "mapFitGeneration", "lastCompleted", "activeRouteStyle", "committedWaypoints",
            "noLodging", "hotelStop", "hotelLodgingState", "hotelDay", "Quality Inn", "Holiday Inn", "No lodging",
            "noHotelPicked", "chooseHotel", "rideDay", "Weatherford", "No hotel"
        ]
        let highlights = full.split(separator: "\n").filter { line in
            keywords.contains { line.localizedCaseInsensitiveContains($0) }
        }
        return """
        Matching lines (\(highlights.count)):
        \(highlights.joined(separator: "\n"))

        Accessibility tree (\(full.count) chars):
        \(full)
        """
    }

    private func scrollToTop(_ app: XCUIApplication, expandSheet: Bool = true) {
        if expandSheet { expandPlanningSheet(app) }
        recoverCollapsedPhoneSheet(app)
        var stalled = 0
        var lastProbe = ""
        for _ in 0..<8 {
            recoverCollapsedPhoneSheet(app)
            if placeSearchIsAtListTop(in: app) { return }
            let probe = topPlanningProbe(in: app)
            swipePlanningList(in: app, up: false)
            // At the top of the list this swipe drags the iPhone sheet to
            // Collapsed instead of scrolling. Reopen. Stop once the search
            // field is back; otherwise the swipe resized a mid-list sheet
            // and the walk toward the top still has to finish.
            if planningSheetCollapsed(app) {
                recoverCollapsedPhoneSheet(app)
                if placeSearchIsAtListTop(in: app) { return }
                stalled = 0
                lastProbe = ""
                continue
            }
            if !probe.isEmpty, probe == lastProbe {
                stalled += 1
                if stalled >= 2 { return }
            } else {
                stalled = 0
            }
            lastProbe = probe
        }
        if expandSheet { expandPlanningSheet(app) }
        recoverCollapsedPhoneSheet(app)
    }

    /// The search field is the first planning row. Once it sits inside the
    /// list, further downward swipes do not scroll — on iPhone they collapse
    /// the sheet.
    private func placeSearchIsAtListTop(in app: XCUIApplication) -> Bool {
        guard let field = placeSearchField(in: app), field.frame.height > 1 else { return false }
        let list = planningList(in: app)
        guard list.exists, list.frame.height > 40 else {
            return field.frame.minY < app.frame.height * 0.55
        }
        return list.frame.insetBy(dx: -4, dy: 20).intersects(field.frame)
    }

    private func topPlanningProbe(in app: XCUIApplication) -> String {
        let list = planningList(in: app)
        guard list.exists, list.frame.height > 40 else { return "" }
        let visible = list.frame.insetBy(dx: 4, dy: 12)
        var bestY = CGFloat.greatestFiniteMagnitude
        var best = ""
        for element in list.buttons.allElementsBoundByIndex where element.exists {
            let frame = element.frame
            guard frame.height > 8, visible.intersects(frame), frame.minY <= bestY else { continue }
            bestY = frame.minY
            let id = element.identifier
            best = id.isEmpty ? element.label : "\(id)@\(Int(frame.minY))"
        }
        return best
    }

    /// iPad portrait is a floating sheet. Dragging its grabber resizes that
    /// sheet and hotel rows leave the list, so this never runs there. iPhone
    /// is the full-width sheet under 600pt wide.
    private func isPhonePlanningSheet(_ app: XCUIApplication) -> Bool {
        app.frame.width < 600 && app.buttons["Sheet Grabber"].exists
    }

    /// Grabber value "Collapsed", or the short fraction detent parked at the
    /// bottom of the phone.
    private func planningSheetCollapsed(_ app: XCUIApplication) -> Bool {
        guard isPhonePlanningSheet(app) else { return false }
        let grabber = app.buttons["Sheet Grabber"]
        let value = (grabber.value as? String) ?? ""
        if value.localizedCaseInsensitiveContains("collapsed") { return true }
        let list = planningList(in: app)
        guard list.exists, list.frame.height > 40 else { return false }
        return list.frame.height < 220 && list.frame.minY > app.frame.height * 0.65
    }

    /// Drags the phone grabber back to the large detent after a list swipe
    /// collapsed it. No-op on iPad and when the sheet is already open.
    private func recoverCollapsedPhoneSheet(_ app: XCUIApplication) {
        guard planningSheetCollapsed(app) else { return }
        expandPlanningSheet(app)
    }

    /// Drags the sheet grabber to the large detent. A half-height sheet only
    /// exposes the first list rows, so fuel stops and the destination never
    /// appear in the accessibility tree.
    private func expandPlanningSheet(_ app: XCUIApplication) {
        if locksPlanningDetent { return }
        let grabber = app.buttons["Sheet Grabber"]
        guard grabber.exists else { return }
        for _ in 0..<3 {
            let value = (grabber.value as? String) ?? ""
            let nearTop = grabber.frame.minY < app.frame.height * 0.22
            if nearTop || value.localizedCaseInsensitiveContains("full") { return }
            let start = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            let top = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08))
            start.press(forDuration: 0.05, thenDragTo: top)
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        }
    }

    private func attachScreenshot(_ name: String, of app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Screenshot and the full accessibility tree, kept in the xcresult.
    private func attachPlanningDiagnostics(_ name: String, of app: XCUIApplication) {
        attachScreenshot(name, of: app)
        let tree = XCTAttachment(string: app.debugDescription)
        tree.name = "\(name)-tree"
        tree.lifetime = .keepAlways
        add(tree)
    }

    private func dismissKeyboard(_ app: XCUIApplication) {
        let hide = app.buttons["Hide keyboard"]
        if hide.exists && hide.isHittable {
            hide.tap()
        } else if app.keyboards.firstMatch.exists {
            let search = app.keyboards.buttons["Search"]
            if search.exists && search.isHittable {
                search.tap()
            }
        }
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, app.keyboards.firstMatch.exists {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
    }

    /// Map pins stay up when the fuel list is scrolled off the sheet.
    private func mapShowsStation(_ name: String, in app: XCUIApplication) -> Bool {
        let pin = app.otherElements.matching(
            NSPredicate(format: "identifier == 'VKPointFeature' AND label CONTAINS %@", name)
        ).firstMatch
        if pin.exists { return true }
        return app.otherElements.matching(NSPredicate(format: "label == %@", name)).firstMatch.exists
    }

    /// Scrolls the planning sheet's list by about a third of its height.
    /// A full-screen swipe can skip a row, and a window swipe hits the map
    /// beside the sheet on a regular-width iPad.
    private func swipePlanningList(in app: XCUIApplication, up: Bool) {
        let list = planningList(in: app)
        // iPad can report the sheet list as not hittable while a drag inside
        // its frame still scrolls it. Require a real frame, not isHittable.
        if list.elementType != .application, list.exists, list.frame.width > 40, list.frame.height > 40 {
            let startY: CGFloat = up ? 0.8 : 0.3
            let endY: CGFloat = up ? 0.3 : 0.8
            let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: startY))
            let end = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: endY))
            start.press(forDuration: 0.05, thenDragTo: end)
            return
        }
        // No list query yet. Drag under the sheet's navigation bar so the
        // gesture stays in the sheet on a wide iPad.
        let bar = app.navigationBars["Plan Ride"]
        guard bar.exists else {
            if up { app.swipeUp() } else { app.swipeDown() }
            return
        }
        let start = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 8 : 3))
        let end = bar.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: up ? 3 : 8))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    /// The sheet's list contains the search field. On iOS 17 that list is a
    /// table; later systems use a collection view. Either way it is not the map.
    private func planningList(in app: XCUIApplication) -> XCUIElement {
        for candidate in [
            app.collectionViews["planningList"],
            app.tables["planningList"],
            app.scrollViews["planningList"]
        ] where candidate.exists {
            return candidate
        }
        let tables = app.tables.containing(.textField, identifier: "placeSearch")
        if tables.count > 0 {
            return tables.element(boundBy: tables.count - 1)
        }
        let searchFields = app.tables.containing(.searchField, identifier: "placeSearch")
        if searchFields.count > 0 {
            return searchFields.element(boundBy: searchFields.count - 1)
        }
        let collections = app.collectionViews.containing(.textField, identifier: "placeSearch")
        if collections.count > 0 {
            return collections.element(boundBy: collections.count - 1)
        }
        let collectionSearch = app.collectionViews.containing(.searchField, identifier: "placeSearch")
        if collectionSearch.count > 0 {
            return collectionSearch.element(boundBy: collectionSearch.count - 1)
        }
        let scrolls = app.scrollViews.containing(.textField, identifier: "placeSearch")
        if scrolls.count > 0 {
            return scrolls.element(boundBy: scrolls.count - 1)
        }
        return app
    }

    /// Plans the long stub ride at the medium detent and checks the route
    /// landed in the visible map. Dragging the grabber afterwards must leave
    /// the generation and the pin frames alone.
    private func assertPlannedRouteFitsAboveTheSheet(requirePortrait: Bool = false) throws {
        let app = launch()
        if requirePortrait {
            XCUIDevice.shared.orientation = .portrait
            let deadline = Date().addingTimeInterval(4)
            while Date() < deadline, app.frame.width > app.frame.height {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            XCTAssertLessThan(
                app.frame.width,
                app.frame.height,
                "iPad did not reach portrait before the route was planned"
            )
        }

        let before = mapFitGeneration(in: app)
        // One place does not publish a line. Collapse to the medium card
        // before the destination, which is the fit the gate screenshots.
        search("Test Origin", in: app)
        collapsePlanningSheet(app)
        locksPlanningDetent = true
        search("Test Destination", in: app)
        locksPlanningDetent = false
        let after = waitForMapFitGeneration(above: before, in: app)
        // The camera animation is 0.6s. Read pins after it settles.
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))

        let sheetTop = planningSheetTop(in: app)
        XCTAssertGreaterThan(
            sheetTop,
            app.frame.height * 0.22,
            "The sheet was still at the large detent, so the fit was not the medium card\n\(diagnosticTree(app))"
        )
        XCTAssertLessThan(
            sheetTop,
            app.frame.height * 0.64,
            "The sheet is the compact card (grabber \(sheetTop) of \(app.frame.height)), so the fit is not the medium detent\n\(diagnosticTree(app))"
        )
        let chipBottom = chipBarBottom(in: app)
        let origin = routePinFrame("Test Origin", in: app, above: sheetTop)
        let destination = routePinFrame("Test Destination", in: app, above: sheetTop)
        assertPin(
            origin,
            name: "Test Origin",
            above: sheetTop,
            belowChips: chipBottom,
            in: app
        )
        assertPin(
            destination,
            name: "Test Destination",
            above: sheetTop,
            belowChips: chipBottom,
            in: app
        )

        var insets = mapFitInsets(in: app)
        if insets.bottom < 40 {
            RunLoop.current.run(until: Date().addingTimeInterval(1.2))
            insets = mapFitInsets(in: app)
        }
        // 16 matches MapFitInsets.margin. The bottom edge is the grabber,
        // not the hosting view's off-screen height.
        let expectedBottom = app.frame.maxY - sheetTop + 16
        XCTAssertEqual(
            insets.bottom,
            expectedBottom,
            accuracy: 48,
            "mapFitInsets \(insets.label) bottom should be the gap under the grabber (\(expectedBottom)), not the sheet view's height. generation \(after)\n\(diagnosticTree(app))"
        )
        XCTAssertGreaterThanOrEqual(
            insets.top,
            16,
            "mapFitInsets \(insets.label) did not pad the top of the map"
        )
        XCTAssertLessThan(
            insets.top + insets.bottom,
            app.frame.height,
            "mapFitInsets \(insets.label) are taller than the \(app.frame.height)pt screen\n\(diagnosticTree(app))"
        )
        XCTAssertLessThan(
            insets.left + insets.right,
            app.frame.width,
            "mapFitInsets \(insets.label) are wider than the \(app.frame.width)pt screen\n\(diagnosticTree(app))"
        )
        let bandTop = insets.top
        let bandBottom = app.frame.height - insets.bottom
        assertInBand(origin, name: "Test Origin", from: bandTop, to: bandBottom, in: app)
        assertInBand(destination, name: "Test Destination", from: bandTop, to: bandBottom, in: app)
        let settled = mapFitGeneration(in: app)
        dragPlanningSheetDown(app)
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        XCTAssertEqual(
            mapFitGeneration(in: app),
            settled,
            "Dragging the sheet refit the map. insets \(mapFitInsets(in: app).label)\n\(diagnosticTree(app))"
        )
        let originAfter = routePinFrame("Test Origin", in: app, above: sheetTop)
        let destinationAfter = routePinFrame("Test Destination", in: app, above: sheetTop)
        XCTAssertEqual(originAfter.midX, origin.midX, accuracy: 24, "The drag moved Test Origin\n\(diagnosticTree(app))")
        XCTAssertEqual(originAfter.midY, origin.midY, accuracy: 24, "The drag moved Test Origin\n\(diagnosticTree(app))")
        XCTAssertEqual(destinationAfter.midX, destination.midX, accuracy: 24, "The drag moved Test Destination\n\(diagnosticTree(app))")
        XCTAssertEqual(destinationAfter.midY, destination.midY, accuracy: 24, "The drag moved Test Destination\n\(diagnosticTree(app))")
    }

    /// The pin is the route endpoint. Its frame has to sit in the band the
    /// published insets describe, not only somewhere above the grabber.
    private func assertInBand(
        _ frame: CGRect,
        name: String,
        from bandTop: CGFloat,
        to bandBottom: CGFloat,
        in app: XCUIApplication
    ) {
        XCTAssertGreaterThanOrEqual(
            frame.minY,
            bandTop - 28,
            "\(name) is above the fitted band. pin \(frame) band \(bandTop)...\(bandBottom)\n\(diagnosticTree(app))"
        )
        XCTAssertLessThanOrEqual(
            frame.maxY,
            bandBottom + 12,
            "\(name) is below the fitted band. pin \(frame) band \(bandTop)...\(bandBottom)\n\(diagnosticTree(app))"
        )
    }

    private func assertPin(
        _ frame: CGRect,
        name: String,
        above sheetTop: CGFloat,
        belowChips chipBottom: CGFloat,
        in app: XCUIApplication
    ) {
        XCTAssertLessThanOrEqual(
            frame.maxY,
            sheetTop + 12,
            "\(name) sits under the sheet. pin \(frame) sheet top \(sheetTop)\n\(diagnosticTree(app))"
        )
        XCTAssertGreaterThanOrEqual(
            frame.minY,
            chipBottom - 36,
            "\(name) sits under the chip bar. pin \(frame) chips \(chipBottom)\n\(diagnosticTree(app))"
        )
    }

    private func mapFitGeneration(in app: XCUIApplication) -> Int {
        let marker = app.descendants(matching: .any)["mapFitGeneration"]
        XCTAssertTrue(
            marker.waitForExistence(timeout: 5),
            "mapFitGeneration was not in the tree\n\(diagnosticTree(app))"
        )
        return Int(marker.label) ?? -1
    }

    private func waitForMapFitGeneration(above previous: Int, in app: XCUIApplication) -> Int {
        let deadline = Date().addingTimeInterval(8)
        var value = mapFitGeneration(in: app)
        while Date() < deadline, value <= previous {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            value = mapFitGeneration(in: app)
        }
        XCTAssertGreaterThan(
            value,
            previous,
            "The route fit did not advance from \(previous)\n\(diagnosticTree(app))"
        )
        return value
    }

    private struct MapFitInsetReading {
        var top: CGFloat
        var left: CGFloat
        var bottom: CGFloat
        var right: CGFloat

        var label: String { "\(top),\(left),\(bottom),\(right)" }
    }

    private func mapFitInsets(in app: XCUIApplication) -> MapFitInsetReading {
        let marker = app.descendants(matching: .any)["mapFitInsets"]
        XCTAssertTrue(
            marker.waitForExistence(timeout: 5),
            "mapFitInsets was not in the tree\n\(diagnosticTree(app))"
        )
        let parts = marker.label.split(separator: ",").compactMap { Double(String($0)) }
        XCTAssertEqual(parts.count, 4, "mapFitInsets label \(marker.label)\n\(diagnosticTree(app))")
        return MapFitInsetReading(
            top: CGFloat(parts[0]),
            left: CGFloat(parts[1]),
            bottom: CGFloat(parts[2]),
            right: CGFloat(parts[3])
        )
    }

    /// Pulls a large sheet down to the medium card before the route is fitted.
    ///
    /// A fast drag toward mid-screen keeps its velocity. On iPad portrait that
    /// skips medium and snaps to the smallest card (grabber near 0.68 of a
    /// 1210pt screen), which unloads `placeSearch`. The same overshoot happens
    /// on iPhone, where the grabber starts at the large detent. A slow release
    /// at 0.46 of the height settles on medium (between 0.22 and 0.64). A
    /// compact landing, grabber below 0.60, is dragged back up to 0.42.
    private func collapsePlanningSheet(_ app: XCUIApplication) {
        let grabber = app.buttons["Sheet Grabber"]
        XCTAssertTrue(
            grabber.waitForExistence(timeout: 2),
            "The sheet grabber was missing, so the fit could not run at the medium detent\n\(diagnosticTree(app))"
        )
        for _ in 0..<5 {
            if mediumSheetShowsSearch(in: app) { return }
            let fraction = grabber.frame.minY / max(app.frame.height, 1)
            let target: CGFloat
            if fraction > 0.60 || planningListIsCompact(in: app) {
                target = 0.42
            } else {
                target = 0.46
            }
            dragPlanningGrabber(in: app, toNormalizedY: target)
        }
        XCTAssertTrue(
            mediumSheetShowsSearch(in: app),
            "The medium sheet does not show the place search. grabber \(grabber.frame)\n\(diagnosticTree(app))"
        )
    }

    /// Medium, with the search field on the card. Large still says "full" or
    /// sits above 22% of the screen. The compact card sits below 64%.
    private func mediumSheetShowsSearch(in app: XCUIApplication) -> Bool {
        let grabber = app.buttons["Sheet Grabber"]
        guard grabber.exists, grabber.frame.minY > 1 else { return false }
        if sheetIsLarge(grabber, in: app) || sheetIsCompact(grabber, in: app) { return false }
        return placeSearchOnMediumSheet(in: app) != nil
    }

    private func placeSearchOnMediumSheet(in app: XCUIApplication) -> XCUIElement? {
        let grabber = app.buttons["Sheet Grabber"]
        guard grabber.exists, let field = placeSearchField(in: app) else { return nil }
        let frame = field.frame
        guard frame.height > 20, frame.width > 40 else { return nil }
        guard frame.minY >= grabber.frame.minY - 8 else { return nil }
        guard frame.maxY <= app.frame.maxY + 2 else { return nil }
        guard field.isHittable else { return nil }
        return field
    }

    private func sheetIsLarge(_ grabber: XCUIElement, in app: XCUIApplication) -> Bool {
        if grabber.frame.minY < app.frame.height * 0.22 { return true }
        let value = ((grabber.value as? String) ?? "").lowercased()
        return value.contains("full") && grabber.frame.minY < app.frame.height * 0.35
    }

    private func sheetIsCompact(_ grabber: XCUIElement, in app: XCUIApplication) -> Bool {
        if grabber.frame.minY > app.frame.height * 0.64 { return true }
        return planningListIsCompact(in: app)
    }

    private func planningListIsCompact(in app: XCUIApplication) -> Bool {
        let list = planningList(in: app)
        return list.elementType != .application && list.frame.height > 1 && list.frame.height < 110
    }

    private func dragPlanningGrabber(in app: XCUIApplication, toNormalizedY: CGFloat) {
        let grabber = app.buttons["Sheet Grabber"]
        let start = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: toNormalizedY))
        start.press(forDuration: 0.3, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.35)
        RunLoop.current.run(until: Date().addingTimeInterval(0.45))
    }

    /// Map pin for a waypoint. List rows share the name and sit inside the
    /// sheet, so a hit has to be the small marker above `sheetTop`.
    private func routePinFrame(
        _ name: String,
        in app: XCUIApplication,
        above sheetTop: CGFloat
    ) -> CGRect {
        let deadline = Date().addingTimeInterval(6)
        while Date() < deadline {
            if let frame = visibleRoutePin(name, in: app, above: sheetTop) {
                return frame
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
        }
        XCTFail("\(name) had no map pin above the sheet\n\(diagnosticTree(app))")
        return .zero
    }

    private func visibleRoutePin(
        _ name: String,
        in app: XCUIApplication,
        above sheetTop: CGFloat
    ) -> CGRect? {
        let features = app.otherElements.matching(
            NSPredicate(format: "identifier == 'VKPointFeature' AND label CONTAINS %@", name)
        )
        if let frame = firstPinFrame(in: features, above: sheetTop) {
            return frame
        }
        let labeled = app.descendants(matching: .any).matching(
            NSPredicate(format: "label == %@ OR label BEGINSWITH %@", name, name + ",")
        )
        return firstPinFrame(in: labeled, above: sheetTop, maximumHeight: 80)
    }

    private func firstPinFrame(
        in query: XCUIElementQuery,
        above sheetTop: CGFloat,
        maximumHeight: CGFloat = 120
    ) -> CGRect? {
        for index in 0..<query.count {
            let element = query.element(boundBy: index)
            guard element.exists else { continue }
            let frame = element.frame
            guard frame.width > 1, frame.height > 1, frame.height <= maximumHeight else { continue }
            guard frame.midY < sheetTop else { continue }
            return frame
        }
        return nil
    }

    private func chipBarBottom(in app: XCUIApplication) -> CGFloat {
        var bottom: CGFloat = 0
        for name in ["Gas", "Food", "Coffee", "Scenic", "Sights"] {
            let button = app.buttons[name].firstMatch
            if button.exists {
                bottom = max(bottom, button.frame.maxY)
            }
        }
        XCTAssertGreaterThan(bottom, 1, "The chip bar was not on screen\n\(diagnosticTree(app))")
        return bottom
    }

    private func planningSheetTop(in app: XCUIApplication) -> CGFloat {
        let grabber = app.buttons["Sheet Grabber"]
        if grabber.exists, grabber.frame.minY > 1 {
            return grabber.frame.minY
        }
        let bar = app.navigationBars["Plan Ride"]
        if bar.exists, bar.frame.minY > 1 {
            return bar.frame.minY
        }
        XCTFail("The sheet grabber was not on screen\n\(diagnosticTree(app))")
        return 0
    }

    // MARK: - Long-press road pick

    /// A real press-and-hold on the map with a route showing must pick a road.
    /// The pick replans through the stub (3 s per request), then the toast
    /// reports the extra distance and offers Undo.
    func testHoldOnTheMapWithARoutePicksARoad() throws {
        let app = launch()
        planFixedRoute(in: app)
        lowerSheetToExposeTheMap(app)
        let spot = roadPickPressPoint(in: app)

        spot.press(forDuration: 0.8)

        let toast = identified("roadPickToast", in: app)
        XCTAssertTrue(
            toast.waitForExistence(timeout: 30),
            "Holding the map for 0.8 s did nothing.\n\(diagnosticTree(app))"
        )
        attachScreenshot("Road pick toast after hold", of: app)
        XCTAssertNotEqual(toast.label, "Plan a route first to pick a road.")
        XCTAssertNotEqual(toast.label, "No road here.")
        XCTAssertTrue(
            identified("roadPickUndo", in: app).waitForExistence(timeout: 5),
            "The pick had no Undo.\n\(diagnosticTree(app))"
        )
    }

    /// A thumb that drifts a few points during the hold still counts.
    func testHoldWithSmallDriftStillPicksARoad() throws {
        let app = launch()
        planFixedRoute(in: app)
        lowerSheetToExposeTheMap(app)
        let spot = roadPickPressPoint(in: app)
        let drifted = spot.withOffset(CGVector(dx: 6, dy: 4))

        spot.press(forDuration: 0.3, thenDragTo: drifted, withVelocity: .slow, thenHoldForDuration: 0.7)

        XCTAssertTrue(
            identified("roadPickToast", in: app).waitForExistence(timeout: 30),
            "A hold with 7 pt of drift did nothing.\n\(diagnosticTree(app))"
        )
    }

    /// A hold that drifts a few points picks the road and leaves the map
    /// where it was. The stub replan takes 3 s, so the map is read before
    /// any refit.
    func testHoldWithSmallDriftDoesNotSlideTheMap() throws {
        let app = launch()
        planFixedRoute(in: app)
        lowerSheetToExposeTheMap(app)
        let map = app.maps.firstMatch
        let spot = roadPickPressPoint(in: app)
        // Let the sheet and the fit settle so the first frame is the resting map.
        RunLoop.current.run(until: Date().addingTimeInterval(2.5))
        attachScreenshot("Map before hold", of: app)
        let before = map.screenshot().pngRepresentation

        spot.press(forDuration: 0.3, thenDragTo: spot.withOffset(CGVector(dx: 6, dy: 4)), withVelocity: .slow, thenHoldForDuration: 0.7)

        attachScreenshot("Map after hold", of: app)
        // A slid map changes the picture by tens of KB. A few bytes is the
        // clock or a spinner redrawing.
        let after = map.screenshot().pngRepresentation
        XCTAssertLessThan(
            abs(before.count - after.count),
            before.count / 100,
            "The map slid during a hold (\(before.count) vs \(after.count) bytes)."
        )
    }

    /// An empty plan: the hold still sets the start, as the empty-state copy
    /// promises. No "Plan a route first" toast.
    func testHoldOnAnEmptyPlanDropsTheStart() throws {
        let app = launch()
        lowerSheetToExposeTheMap(app)
        let spot = roadPickPressPoint(in: app)

        spot.press(forDuration: 0.8)

        // The start is named by reverse geocoding (best effort), so look for
        // any route row rather than a fixed name.
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'waypoint.'"))
            .firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 25), "The hold on an empty plan set no start.\n\(diagnosticTree(app))")
        attachScreenshot("Start dropped on empty plan", of: app)
        XCTAssertFalse(identified("roadPickToast", in: app).exists, "The empty-plan hold showed a road-pick toast.")
    }

    /// One waypoint but no route yet: the hold says plan first and adds
    /// nothing. The start came from a hold on the empty plan.
    func testHoldWithAWaypointButNoRouteSaysPlanARouteFirst() throws {
        let app = launch()
        lowerSheetToExposeTheMap(app)
        let spot = roadPickPressPoint(in: app)
        let rows = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'waypoint.'"))

        spot.press(forDuration: 0.8)
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 25), "No start from the first hold.\n\(diagnosticTree(app))")
        let countBefore = rows.count
        RunLoop.current.run(until: Date().addingTimeInterval(1))

        spot.press(forDuration: 0.8)

        let toast = identified("roadPickToast", in: app)
        XCTAssertTrue(
            toast.waitForExistence(timeout: 5),
            "A hold with a waypoint but no route said nothing.\n\(diagnosticTree(app))"
        )
        XCTAssertEqual(toast.label, "Plan a route first to pick a road.")
        attachScreenshot("Plan a route first toast", of: app)
        XCTAssertEqual(rows.count, countBefore, "The hold added a waypoint.")
    }

    func testHoldFarFromAnyRoadSaysNoRoadHereAndKeepsTheRoute() throws {
        let app = launch(extraArguments: ["-UITestNoRoadNearPress"])
        planFixedRoute(in: app)
        let before = routeGeneration(in: app)
        lowerSheetToExposeTheMap(app)
        let spot = roadPickPressPoint(in: app)

        spot.press(forDuration: 0.8)

        let toast = identified("roadPickToast", in: app)
        XCTAssertTrue(
            toast.waitForExistence(timeout: 15),
            "A hold away from any road said nothing.\n\(diagnosticTree(app))"
        )
        XCTAssertEqual(toast.label, "No road here.")
        attachScreenshot("No road here toast", of: app)
        expandPlanningSheet(app)
        XCTAssertEqual(routeGeneration(in: app), before, "A press with no road replanned the route.")
    }

    /// Panning and pinching the map never drop a via, and still move the map.
    func testPanAndPinchNeverPickARoadAndStillMoveTheMap() throws {
        let app = launch()
        planFixedRoute(in: app)
        lowerSheetToExposeTheMap(app)
        let map = app.maps.firstMatch
        XCTAssertTrue(map.exists, diagnosticTree(app))
        let spot = roadPickPressPoint(in: app)
        let start = map.screenshot().pngRepresentation

        spot.press(forDuration: 0.05, thenDragTo: spot.withOffset(CGVector(dx: 0, dy: 120)))
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        let panned = map.screenshot().pngRepresentation
        XCTAssertNotEqual(start, panned, "A one-finger drag did not move the map.")

        // The pinch centers on the map element, which the medium sheet covers.
        dragPlanningGrabber(in: app, toNormalizedY: 0.92)
        map.pinch(withScale: 2.0, velocity: 1.5)
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        XCTAssertNotEqual(panned, map.screenshot().pngRepresentation, "A pinch did not zoom the map.")
        map.pinch(withScale: 0.5, velocity: -1.5)

        XCTAssertFalse(
            identified("roadPickToast", in: app).waitForExistence(timeout: 8),
            "A pan or pinch picked a road.\n\(diagnosticTree(app))"
        )
    }

    /// Drags the sheet down so the top of the map is clear to press. The
    /// route list is not needed after the plan; only the map is.
    private func lowerSheetToExposeTheMap(_ app: XCUIApplication) {
        let grabber = app.buttons["Sheet Grabber"]
        XCTAssertTrue(grabber.waitForExistence(timeout: 2), diagnosticTree(app))
        for _ in 0..<4 {
            if grabber.frame.minY > app.frame.height * 0.40 { return }
            dragPlanningGrabber(in: app, toNormalizedY: 0.46)
        }
        XCTAssertGreaterThan(grabber.frame.minY, app.frame.height * 0.40, "The sheet did not come down.")
    }

    /// A point on the map above the medium sheet, clear of the chip row and
    /// of the pins. The stub ride runs straight up the middle of the screen
    /// with its pins on that line, so the point is off to one side. On iPad
    /// the floating sheet sits to one side, so the point is on the other.
    private func roadPickPressPoint(in app: XCUIApplication) -> XCUICoordinate {
        let grabber = app.buttons["Sheet Grabber"]
        let sheetOnLeft = grabber.exists && grabber.frame.midX < app.frame.midX
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let dx: CGFloat = isPad ? (sheetOnLeft ? 0.85 : 0.15) : 0.8
        return app.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: 0.3))
    }

    private func dragPlanningSheetDown(_ app: XCUIApplication) {
        let grabber = app.buttons["Sheet Grabber"]
        XCTAssertTrue(
            grabber.waitForExistence(timeout: 2),
            "The sheet grabber was missing, so the drag could not prove the camera stays put\n\(diagnosticTree(app))"
        )
        let start = grabber.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    /// Screenshot for the last-leg "no fuel needed" line (build 20). UI-test
    /// tank 400 mi on the 280 mi stub ride: the whole ride is the last leg and
    /// a full tank covers it with the reserve.
    func testLastLegNoFuelNeededScreenshot() {
        let app = launch(extraArguments: ["-RideSummaryProbe", "-RideTankMiles", "400"])
        search("Test Origin", in: app)
        search("Test Destination", in: app)
        expandPlanningSheet(app)
        let leg = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'no fuel needed'")).firstMatch
        var found = leg.waitForExistence(timeout: 5)
        // The stub ride is three days long; the last-leg line sits below the fold.
        for _ in 0..<6 where !found {
            dragPlanningList(in: app, up: true)
            found = leg.waitForExistence(timeout: 2)
        }
        if found { scrollUntilInsidePlanningList(leg, in: app) }
        snapFoodPair("lastleg_nofuel_\(UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")", app)
        XCTAssertTrue(found, "No 'no fuel needed' last-leg line.\n\n\(diagnosticTree(app))")
        // Ralph: no "Suggested Gas Stops (0)" header beside the no-fuel line.
        XCTAssertFalse(identified("gasListHeader", in: app).exists, diagnosticTree(app))
        XCTAssertFalse(
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Suggested Gas Stops'")).firstMatch.exists,
            diagnosticTree(app)
        )
    }

    /// Finds the "no fuel needed" last-leg line, scrolling the planning list.
    private func findNoFuelLine(in app: XCUIApplication) -> XCUIElement {
        let leg = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'no fuel needed'")).firstMatch
        scrollToTop(app)
        var found = leg.waitForExistence(timeout: 5)
        for _ in 0..<8 where !found {
            dragPlanningList(in: app, up: true)
            found = leg.waitForExistence(timeout: 2)
        }
        if found { scrollUntilInsidePlanningList(leg, in: app) }
        return leg
    }

    /// Review fix on #110 (Codex P2): the gas search finds no pumps and the
    /// tank covers the ride, so the "no fuel needed" line must still show.
    func testNoFuelLineWithEmptyPumpPoolScreenshot() {
        let app = launch(extraArguments: ["-RideSummaryProbe", "-RideTankMiles", "400", "-UITestNoGasStations"])
        search("Test Origin", in: app)
        search("Test Destination", in: app)
        expandPlanningSheet(app)
        let leg = findNoFuelLine(in: app)
        let found = leg.exists && leg.label.contains("no fuel needed")
        snapFoodPair("nofuel_empty_pool_\(UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")", app)
        XCTAssertTrue(found, "No 'no fuel needed' line with an empty pump pool.\n\n\(diagnosticTree(app))")
        XCTAssertFalse(identified("gasListHeader", in: app).exists, diagnosticTree(app))
    }

    /// Review fix on #110 (Bugbot): collapse Suggested Gas, then replan into
    /// a no-fuel last leg. Origin to On Route Fuel is 150 mi: on the 100 mi
    /// tank the list has pumps and its header; collapsed, then the tank
    /// slider goes to 300 mi, and the remembered collapse must not hide the
    /// "no fuel needed" line.
    func testNoFuelLineAfterCollapseScreenshot() {
        let app = launch()
        search("Test Origin", in: app)
        search("On Route Fuel", in: app)
        expandPlanningSheet(app)
        let header = revealPlanningRow("gasListHeader", in: app)
        XCTAssertTrue(header.waitForExistence(timeout: 10), diagnosticTree(app))
        scrollUntilInsidePlanningList(header, in: app)
        if header.label.contains("collapsed") {
            header.tap()
        }
        let open = revealPlanningRow("gasListHeader", in: app)
        XCTAssertTrue(open.label.contains("expanded"), open.label)
        scrollUntilInsidePlanningList(open, in: app)
        open.tap()
        XCTAssertTrue(revealPlanningRow("gasListHeader", in: app).label.contains("collapsed"), diagnosticTree(app))

        _ = revealPlanningRow("tankRangeSlider", in: app)
        let slider = app.sliders["tankRangeSlider"]
        XCTAssertTrue(slider.waitForExistence(timeout: 3), diagnosticTree(app))
        scrollUntilHittable(slider, in: app)
        slider.adjust(toNormalizedSliderPosition: 1.0)
        waitForBannerToFinish(in: app)

        let leg = findNoFuelLine(in: app)
        let found = leg.exists && leg.label.contains("no fuel needed")
        snapFoodPair("nofuel_after_collapse_\(UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone")", app)
        XCTAssertTrue(found, "No 'no fuel needed' line after collapse and replan. Slider: \(slider.value ?? "nil")\n\n\(diagnosticTree(app))")
        XCTAssertFalse(identified("gasListHeader", in: app).exists, diagnosticTree(app))
    }

    /// Screenshot of an Overnight row that names its fill-up, "Fill up:
    /// <station>, N mi from hotel" (Ralph, build 20). Stub: Weatherford Inn
    /// at mile 180, 2 mi east. The stub pump Shell Weatherford (mile 182,
    /// 2 mi east) sits beside it on the route through the hotel.
    func testOvernightFillUpNoticeScreenshot() {
        let app = launch()
        planFixedRoute(in: app)
        let hotel = revealPlanningRow("hotelStop.Weatherford Inn.unchecked", in: app)
        XCTAssertTrue(hotel.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(hotel, in: app)
        tapHotelRadio(hotel)
        let apply = revealPlanningRow("applyHotels", in: app)
        XCTAssertTrue(apply.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(apply, in: app)
        apply.tap()
        waitForBannerToFinish(in: app)
        assertWaypointListed("Weatherford Inn", in: app)
        // The row is one accessibility element (WaypointAccessibility), so the
        // fill-up line is read from the row's label. Start at the top of the
        // sheet, then walk down until the Overnight row is on screen.
        let row = identified("waypoint.Weatherford Inn", in: app)
        scrollToTop(app)
        func rowShowsFillUp() -> Bool { row.exists && row.label.contains("Fill up: ") }
        var found = rowShowsFillUp()
        for _ in 0..<10 where !found {
            if row.exists { break }
            dragPlanningList(in: app, up: true)
            found = rowShowsFillUp()
        }
        found = rowShowsFillUp()
        if row.exists { scrollUntilInsidePlanningList(row, in: app) }
        snapFoodPair("lastleg_overnight_fillup_iphone", app)
        XCTAssertTrue(row.exists, "Overnight row not on screen.\n\n\(diagnosticTree(app))")
        XCTAssertTrue(found, "No fill-up line on the Overnight row: \(row.label)\n\n\(diagnosticTree(app))")
        XCTAssertTrue(row.label.contains("from hotel"), row.label)
    }

    /// Screenshot for #112 (Ralph, build 20): a multi-day stub ride (280 mi,
    /// evenings at 90 and 180) with the evening-1 hotel Quality Inn (mile 90,
    /// 2 mi east) applied. No stub pump is within 5 mi of it along the route,
    /// so its row reads "No gas near this hotel". With the named-fill-up rule,
    /// day 1's Suggested Gas list recommends Pilot Madison (mile 80), before
    /// the hotel; the old any-hotel-is-a-Fill rule recommended On Route Fuel
    /// (mile 150), after it. Shot 1: the Overnight row. Shot 2: the Day 1 gas
    /// list with Pilot Madison.
    func testOvernightNoGasDayBeforeSuggestedStopScreenshot() {
        let app = launch()
        planFixedRoute(in: app)
        let hotel = revealPlanningRow("hotelStop.Quality Inn.unchecked", in: app)
        XCTAssertTrue(hotel.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(hotel, in: app)
        tapHotelRadio(hotel)
        let apply = revealPlanningRow("applyHotels", in: app)
        XCTAssertTrue(apply.exists, diagnosticTree(app))
        scrollUntilInsidePlanningList(apply, in: app)
        apply.tap()
        waitForBannerToFinish(in: app)
        assertWaypointListed("Quality Inn", in: app)

        let row = identified("waypoint.Quality Inn", in: app)
        scrollToTop(app)
        func rowShowsNoGas() -> Bool { row.exists && row.label.contains("No gas near this hotel") }
        var noGas = rowShowsNoGas()
        for _ in 0..<10 where !noGas {
            if row.exists { break }
            dragPlanningList(in: app, up: true)
            noGas = rowShowsNoGas()
        }
        noGas = rowShowsNoGas()
        if row.exists { scrollUntilInsidePlanningList(row, in: app) }
        snapFoodPair("overnight_nogas_route_iphone", app)
        XCTAssertTrue(noGas, "Overnight row does not say 'No gas near this hotel': \(row.label)\n\n\(diagnosticTree(app))")

        let pilot = revealPlanningRow("fuelStop.Pilot Madison.unchecked", in: app)
        XCTAssertTrue(pilot.exists, "No Pilot Madison suggested stop.\n\n\(diagnosticTree(app))")
        scrollUntilInsidePlanningList(pilot, in: app)
        snapFoodPair("overnight_nogas_day1_gas_iphone", app)
        XCTAssertTrue(revealPlanningRow("gasDay.1", in: app).exists, diagnosticTree(app))
        // Revealing Day 1 can scroll Pilot Madison off the top, where the list
        // drops it from the accessibility tree; bring it back before reading
        // its frame.
        let pilotAgain = revealPlanningRow("fuelStop.Pilot Madison.unchecked", in: app)
        XCTAssertTrue(pilotAgain.exists, "Pilot Madison row not reachable. " + diagnosticTree(app))
        let onRoute150 = identified("fuelStop.On Route Fuel.unchecked", in: app)
        XCTAssertFalse(
            onRoute150.exists && onRoute150.isHittable && onRoute150.frame.maxY < pilotAgain.frame.minY,
            "On Route Fuel is listed before Pilot Madison.\n\n\(diagnosticTree(app))"
        )
    }
}
