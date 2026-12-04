import Foundation
import MapKit

/// Central access point for rider preferences. Views bind to these keys with
/// `@AppStorage`; non-View types (e.g. the view model) read the typed
/// accessors. Keeping the keys and defaults in one place avoids drift.
///
/// Preferences are *stored* in miles (the original storage unit, so existing
/// riders' settings survive) but *displayed* in the rider's locale unit.
enum AppSettings {
    static let metersPerMile: CLLocationDistance = 1609.344
    static let kilometersPerMile = 1.609344

    /// Whether rider-facing distances are shown in kilometers. The UK measures
    /// road distances in miles, so only fully metric locales count.
    static let usesMetricUnits = Locale.current.measurementSystem == .metric

    /// Short unit label for rider-facing distance values ("mi" / "km").
    static var distanceUnitAbbreviation: String { usesMetricUnits ? "km" : "mi" }

    /// Converts a stored miles value to the display unit.
    static func displayDistance(fromMiles miles: Double) -> Double {
        usesMetricUnits ? miles * kilometersPerMile : miles
    }

    /// Converts a display-unit value back to stored miles.
    static func miles(fromDisplayDistance value: Double) -> Double {
        usesMetricUnits ? value / kilometersPerMile : value
    }

    enum Keys {
        static let defaultFuelRangeMiles = "settings.defaultFuelRangeMiles"
        static let searchIntervalMiles = "settings.searchIntervalMiles"
        static let routeStyle = "settings.routeStyle"
        /// Twisty keeps to roads Apple doesn't flag as unpaved. On by default.
        static let twistyPavedOnly = "settings.twistyPavedOnly"
        /// One-time post-splash first-run. Once true, the intro is never shown again.
        static let hasCompletedFirstRun = "settings.hasCompletedFirstRun"
        /// The `safetyNoticeVersion` the rider last acknowledged. 0: never.
        static let acknowledgedSafetyNoticeVersion = "settings.acknowledgedSafetyNoticeVersion"
        /// Optional OpenAI-compatible key for Ask PerfectRouter. Empty: on-device.
        static let assistantAPIKey = "settings.assistantAPIKey"
        static let assistantBaseURL = "settings.assistantBaseURL"
        static let assistantModel = "settings.assistantModel"
    }

    /// The safety notice's current wording. Raise it when the wording changes
    /// so every rider sees it once more.
    static let safetyNoticeVersion = 1

    /// Whether the safety notice still has to be shown on this launch.
    /// Tests pass a suite-named `UserDefaults` so leftover app data cannot
    /// decide the result; production call sites use `.standard`.
    static func needsSafetyNotice(defaults: UserDefaults = .standard) -> Bool {
        defaults.integer(forKey: Keys.acknowledgedSafetyNoticeVersion) < safetyNoticeVersion
    }

    static func acknowledgeSafetyNotice(defaults: UserDefaults = .standard) {
        defaults.set(safetyNoticeVersion, forKey: Keys.acknowledgedSafetyNoticeVersion)
    }

    static let defaultFuelRangeMilesDefault = 100.0
    static let searchIntervalMilesDefault = 25.0
    static let routeStyleDefault = RouteStyle.fastest
    static let twistyPavedOnlyDefault = true

    /// Registers default values so first-launch reads are sensible.
    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            Keys.defaultFuelRangeMiles: defaultFuelRangeMilesDefault,
            Keys.searchIntervalMiles: searchIntervalMilesDefault,
            Keys.routeStyle: routeStyleDefault.rawValue,
            Keys.twistyPavedOnly: twistyPavedOnlyDefault,
        ])
    }

    /// The rider's preferred route style, used to seed new sessions.
    static var defaultRouteStyle: RouteStyle {
        let raw = UserDefaults.standard.string(forKey: Keys.routeStyle)
        return raw.flatMap(RouteStyle.init(rawValue:)) ?? routeStyleDefault
    }

    /// Whether Twisty may only pick lines Apple doesn't flag as unpaved.
    static var twistyPavedOnly: Bool {
        UserDefaults.standard.object(forKey: Keys.twistyPavedOnly) as? Bool ?? twistyPavedOnlyDefault
    }

    static var defaultFuelRangeMeters: CLLocationDistance {
        let miles = UserDefaults.standard.object(forKey: Keys.defaultFuelRangeMiles) as? Double
            ?? defaultFuelRangeMilesDefault
        return miles * metersPerMile
    }

    static var searchIntervalMeters: CLLocationDistance {
        let miles = UserDefaults.standard.object(forKey: Keys.searchIntervalMiles) as? Double
            ?? searchIntervalMilesDefault
        return miles * metersPerMile
    }

    /// Whether the rider has already finished or skipped the first-run screen.
    static var hasCompletedFirstRun: Bool {
        UserDefaults.standard.bool(forKey: Keys.hasCompletedFirstRun)
    }

    /// Marks first-run done so it doesn't nag on later launches. When `miles`
    /// is provided (Start planning), writes `settings.defaultFuelRangeMiles`
    /// so Settings and the planner share the same tank. `nil` (Set up later)
    /// leaves the stored default as-is.
    static func completeFirstRun(savingTankMiles miles: Double? = nil, defaults: UserDefaults = .standard) {
        if let miles {
            defaults.set(miles, forKey: Keys.defaultFuelRangeMiles)
        }
        defaults.set(true, forKey: Keys.hasCompletedFirstRun)
    }
}

/// Shared distance string used across the app, in the rider's locale unit.
func formattedRideDistance(_ meters: CLLocationDistance) -> String {
    let formatter = MKDistanceFormatter()
    formatter.unitStyle = .abbreviated
    formatter.units = AppSettings.usesMetricUnits ? .metric : .imperial
    return formatter.string(fromDistance: meters)
}

/// "From start" on a suggested stop. Whole measured miles or kilometers, so
/// a station a short way down the road is "1 mi from start", never "400 ft".
func milesFromStartCaption(_ meters: CLLocationDistance) -> String {
    let distance = FuelStopRidingTime.formatDistance(
        meters,
        usesMetric: AppSettings.usesMetricUnits
    )
    return "\(distance) from start"
}
