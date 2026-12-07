/// Compile-time switches for rider-facing features.
enum FeatureFlags {
    /// O1 evening lodging ("Hotels between 5 and 7 PM").
    /// Off: the Hotels section, lodging search, and hotel Apply stay hidden.
    static let hotelsAlongRoute = true

    /// One road-snapped via once a route is on the map (v1: a single point,
    /// not a traced stretch). On: a long-press on the route's map picks a road.
    /// Off: the map long-press is still the start drop.
    static let roadPickVia = true
}
