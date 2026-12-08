import XCTest
@testable import PerfectRouter

/// Build 20: one switch, `FeatureFlags.paywallEnabled`, turns the paid tier
/// off for everyone. These tests inject the switch so both positions are
/// checked whatever the shipped value is.
@MainActor
final class PaywallSwitchTests: XCTestCase {

    /// The words a rider must never see while the paywall is off.
    private let paidTierWords = ["Pro", "Upgrade", "Subscribe", "Trial"]
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: The switch

    func testShippedSwitchIsOff() {
        XCTAssertFalse(FeatureFlags.paywallEnabled, "Build 20 ships with the paid tier off")
    }

    func testSwitchOffUnlocksEveryRider() {
        XCTAssertTrue(ProAccess.featuresUnlocked(isPro: false, paywallEnabled: false))
        XCTAssertTrue(ProAccess.featuresUnlocked(isPro: true, paywallEnabled: false))
        XCTAssertFalse(ProAccess.showsPaidTierUI(paywallEnabled: false))
    }

    func testSwitchOnKeepsTheOldGating() {
        XCTAssertFalse(ProAccess.featuresUnlocked(isPro: false, paywallEnabled: true))
        XCTAssertTrue(ProAccess.featuresUnlocked(isPro: true, paywallEnabled: true))
        XCTAssertTrue(ProAccess.showsPaidTierUI(paywallEnabled: true))
        // Free still keeps 3 saved rides, and "Twisty (Pro)" still reads that way.
        XCTAssertFalse(ProAccess.canSaveRoute(savedCount: 3, isPro: ProAccess.featuresUnlocked(isPro: false, paywallEnabled: true)))
        XCTAssertEqual(RouteStyle.label(.twisty, proUnlocked: ProAccess.featuresUnlocked(isPro: false, paywallEnabled: true)), "Twisty (Pro)")
    }

    func testStoreFollowsTheSwitch() {
        let free = ProStore(override: false, defaults: UserDefaults(suiteName: "paywall-switch-tests")!)
        XCTAssertFalse(free.isPro, "The StoreKit entitlement itself is untouched")
        XCTAssertEqual(free.featuresUnlocked, !FeatureFlags.paywallEnabled || free.isPro)
        XCTAssertEqual(free.showsPaidTierUI, FeatureFlags.paywallEnabled)
    }

    // MARK: Formerly gated features

    func testSwitchOffRemovesTheSavedRideLimit() {
        let unlocked = ProAccess.featuresUnlocked(isPro: false, paywallEnabled: false)
        XCTAssertTrue(ProAccess.canSaveRoute(savedCount: 3, isPro: unlocked))
        XCTAssertTrue(ProAccess.canSaveRoute(savedCount: 50, isPro: unlocked))
    }

    func testSwitchOffLetsAFreeRiderPickTwisty() {
        let unlocked = ProAccess.featuresUnlocked(isPro: false, paywallEnabled: false)
        XCTAssertEqual(RoutePlannerViewModel.allowedStyle(.twisty, proUnlocked: unlocked), .twisty)
    }

    // MARK: Trial notification

    func testSwitchOffSchedulesNoTrialEndingNotification() {
        let trial = BillingReminder.Renewal(
            productID: ProAccess.yearlyProductID,
            expirationDate: now.addingTimeInterval(7 * 86_400),
            isTrial: true,
            willAutoRenew: true
        )
        // ProStore.refreshEntitlements hands the notifier nil while the
        // paywall is off. The notifier removes the pending "pro.trial-ending"
        // request first, then only schedules when it has a fire date.
        let off = ProAccess.showsPaidTierUI(paywallEnabled: false) ? trial : nil
        XCTAssertNil(BillingReminder.trialNotificationDate(for: off, now: now))
        let on = ProAccess.showsPaidTierUI(paywallEnabled: true) ? trial : nil
        XCTAssertEqual(BillingReminder.trialNotificationDate(for: on, now: now), now.addingTimeInterval(5 * 86_400))
    }

    // MARK: Rider-facing copy

    /// Every paid-tier string the rider could be shown, built through the
    /// same functions the views call, for a rider with no subscription.
    /// Surfaces that only exist while `showsPaidTierUI` is true (the paywall
    /// sheet, the Settings "PerfectRouter Pro" section, the upsell and lock
    /// rows, billing reminder lines, the trial notification) are left out
    /// when that is false, because the views don't render them then.
    private func riderFacingPaidTierCopy(paywallEnabled: Bool) -> [String] {
        let unlocked = ProAccess.featuresUnlocked(isPro: false, paywallEnabled: paywallEnabled)
        var strings = RouteStyle.allCases.map { RouteStyle.label($0, proUnlocked: unlocked) }
        if !ProAccess.canSaveRoute(savedCount: ProAccess.freeSavedRouteLimit, isPro: unlocked) {
            strings.append("Free keeps \(ProAccess.freeSavedRouteLimit) saved rides. Save more with Pro.")
        }
        if ProAccess.showsPaidTierUI(paywallEnabled: paywallEnabled) {
            strings += ["PerfectRouter Pro", "Get Pro", "Pro is on", "Restore Purchases", "Try Pro free for 7 days"]
            strings += ProFeature.allCases.map(\.paywallHeadline)
            strings += ["Start Free Trial", "Subscribe"]
            let trial = BillingReminder.Renewal(
                productID: ProAccess.yearlyProductID,
                expirationDate: Date().addingTimeInterval(7 * 86_400),
                isTrial: true,
                willAutoRenew: true
            )
            strings.append(BillingReminder.text(for: trial, dateText: "Friday, Dec 4", price: "$29.99"))
            strings.append("Your Pro trial ends in \(BillingReminder.trialLeadDays) days")
        }
        return strings
    }

    private func paidTierHits(in strings: [String]) -> [String] {
        strings.filter { text in
            paidTierWords.contains { word in
                text.range(of: "\\b\(word)\\b", options: [.regularExpression, .caseInsensitive]) != nil
            }
        }
    }

    func testSwitchOffShowsNoPaidTierWords() {
        let shown = riderFacingPaidTierCopy(paywallEnabled: false)
        XCTAssertEqual(paidTierHits(in: shown), [], "Rider-facing copy with the paywall off: \(shown)")
        XCTAssertTrue(shown.contains("Twisty"))
    }

    func testSwitchOnStillShowsThePaidTier() {
        // Proves the scan above can catch these words.
        let shown = riderFacingPaidTierCopy(paywallEnabled: true)
        XCTAssertFalse(paidTierHits(in: shown).isEmpty)
        XCTAssertTrue(shown.contains("Twisty (Pro)"))
    }
}
