/// Compile-time switches for rider-facing features.
enum FeatureFlags {
    /// O1 evening lodging ("Hotels between 5 and 7 PM").
    /// Off: the Hotels section, lodging search, and hotel Apply stay hidden.
    static let hotelsAlongRoute = true

    /// One road-snapped via once a route is on the map (v1: a single point,
    /// not a traced stretch). On: a long-press on the route's map picks a road.
    /// Off: the map long-press is still the start drop.
    static let roadPickVia = true

    /// The Pro paywall and every paid-tier mention.
    /// Off: every rider gets every Pro feature. The paywall never opens, the
    /// Settings "PerfectRouter Pro" section, upsell rows and lock rows are
    /// hidden, the trial-ending notification is never scheduled (and a pending
    /// one is removed), and ProStore starts no purchase or restore.
    /// On: Free/Pro behaves exactly as before. The store code (PaywallView,
    /// ProStore, product IDs) is kept either way, so flipping this back to
    /// true restores the paid tier.
    static let paywallEnabled = false
}
