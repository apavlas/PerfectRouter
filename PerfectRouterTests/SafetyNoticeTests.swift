import XCTest
@testable import PerfectRouter

/// The first-launch safety notice (LaunchPlan v1 scope) is shown once per
/// wording version, including to riders who finished first-run earlier.
final class SafetyNoticeTests: XCTestCase {

    private let suiteName = "PerfectRouterTests.SafetyNotice"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testFreshInstallNeedsTheNotice() {
        XCTAssertTrue(AppSettings.needsSafetyNotice(defaults: defaults))
    }

    func testAcknowledgingHidesItOnLaterLaunches() {
        AppSettings.acknowledgeSafetyNotice(defaults: defaults)
        XCTAssertFalse(AppSettings.needsSafetyNotice(defaults: defaults))
    }

    /// A rider who finished first-run on build 15 has never acknowledged.
    func testEarlierFirstRunDoesNotCountAsAcknowledged() {
        AppSettings.completeFirstRun(defaults: defaults)
        XCTAssertTrue(AppSettings.needsSafetyNotice(defaults: defaults))
    }

    /// New wording: an older acknowledgment no longer counts.
    func testOlderAcknowledgmentShowsItAgain() {
        defaults.set(AppSettings.safetyNoticeVersion - 1, forKey: AppSettings.Keys.acknowledgedSafetyNoticeVersion)
        XCTAssertTrue(AppSettings.needsSafetyNotice(defaults: defaults))
    }

    /// The three points the launch plan names.
    func testNoticeCoversTheLaunchPlanPoints() {
        let titles = SafetyNoticeView.points.map(\.title)
        XCTAssertEqual(titles, [
            "Plan before you ride",
            "Don't handle your phone while riding",
            "Fuel and lodging are estimates",
        ])
    }
}
