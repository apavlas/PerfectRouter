import Foundation

/// Accessibility identifiers for the ride planner. They are not visible and
/// exist so UI tests can find controls without depending on layout.
enum AccessibilityID {
    static let placeSearch = "placeSearch"
    static let selectRecommended = "selectRecommended"
    /// Shown only when Select recommended is still working after half a second.
    static let fuelSelectingSpinner = "fuel.selecting.spinner"
    static let applyStops = "applyStops"
    static let replanBanner = "replanBanner"
    /// Always mounted on the planning sheet. Value is `style|generation`
    /// for the last line that actually published. The banner itself is gone
    /// as soon as that publish finishes.
    static let lastCompletedReplanStyle = "lastCompletedReplanStyle"
    /// Waypoint names in ride order, joined by `|`, or `none` when the ride
    /// is empty. Mounted outside the lazy list, and updated when Apply
    /// commits the stop, before the replan publishes the new line.
    static let committedWaypoints = "committedWaypoints"
    static let routeStylePicker = "routeStylePicker"
    static let activeRouteStyle = "activeRouteStyle"
    static let tankRangeSlider = "tankRangeSlider"
    static let leaveLaterToggle = "leaveLaterToggle"
    static let noGasStations = "noGasStations"
    static let noLodging = "noLodging"
    static let hotelTarget = "hotelTarget"
    /// One line of evening-1 lodging state for UI-test attachments.
    static let hotelLodgingState = "hotelLodgingState"
    static let applyHotels = "applyHotels"

    static func noHotelPicked(_ day: Int) -> String { "noHotelPicked.\(day)" }
    static func chooseHotel(_ day: Int) -> String { "chooseHotel.\(day)" }
    static func rideDayLimit(_ day: Int) -> String { "rideDayLimit.\(day)" }
    static func rideDayOverLimit(_ day: Int) -> String { "rideDayOverLimit.\(day)" }
    static func hotelDay(_ day: Int) -> String { "hotelDay.\(day)" }
    static let navigate = "navigate"
    /// Plan Ride row that opens Ask PerfectRouter.
    static let askAssistant = "askAssistant"
    static let askAssistantInput = "askAssistant.input"
    static let askAssistantSend = "askAssistant.send"
    static let askAssistantError = "askAssistant.error"
    static let rideHighlights = "rideHighlights"
    /// Suggested Gas header. The label includes the count and expanded or collapsed.
    static let gasListHeader = "gasListHeader"
    static let foodListHeader = "foodListHeader"
    static let highlightsListHeader = "highlightsListHeader"

    static func gasDay(_ day: Int) -> String { "gasDay.\(day)" }
    static func gasLeg(_ leg: Int) -> String { "gasLeg.\(leg)" }
    static func overnightGasNotice(_ name: String) -> String { "overnightGasNotice.\(name)" }
    static func gasLegShowMore(_ leg: Int) -> String { "gasLegShowMore.\(leg)" }
    /// A gas candidate that is not already a `fuelStop.<name>` row.
    static func gasCandidate(_ name: String) -> String { "gasCandidate.\(name)" }
    /// Center of the ride the camera was fitted to, as "latitude,longitude".
    /// The camera itself sits south of this when the sheet covers the map.
    static let routeMapFrame = "routeMapFrame"

    static func categoryChip(_ name: String) -> String { "categoryChip.\(name)" }
    /// Edge padding from the last route fit, as "top,left,bottom,right".
    static let mapFitInsets = "mapFitInsets"
    /// How many times the camera has been fit to a route.
    static let mapFitGeneration = "mapFitGeneration"

    static func searchResult(_ name: String) -> String { "searchResult.\(name)" }
    static func waypoint(_ name: String) -> String { "waypoint.\(name)" }
    static func routeGeneration(_ generation: Int) -> String { "routeGeneration.\(generation)" }
    static func routeStyleOption(_ style: String) -> String { "routeStyleOption.\(style)" }

    /// Fuel-plan row. The suffix flips when the rider checks the stop.
    static func fuelStop(_ name: String, checked: Bool) -> String {
        "fuelStop.\(name).\(checked ? "checked" : "unchecked")"
    }

    /// FUEL-9: "Tight leg" warning under a fuel stop whose next leg rides
    /// into the reserve. Not under `fuelStop.` so row queries stay exact.
    static func fuelTightLeg(_ name: String) -> String {
        "fuelTightLeg.\(name)"
    }

    /// Hotel row. The suffix flips when the rider checks the stop.
    static func hotelStop(_ name: String, checked: Bool) -> String {
        "hotelStop.\(name).\(checked ? "checked" : "unchecked")"
    }

    /// The highlight row, excluding the Add button. Tapping it opens the
    /// description sheet when the place has one.
    static func rideHighlightRow(_ name: String) -> String { "highlight.\(name).row" }
    /// Detour line under a highlight: "on your route" or "X off route" (H-2).
    static func rideHighlightDetail(_ name: String) -> String { "highlight.\(name).detail" }
    /// The plus button that adds the highlight as a stop (H-3).
    static func rideHighlightAdd(_ name: String) -> String { "highlight.\(name).add" }

    static func rideHighlightName(_ name: String) -> String { "highlight.\(name).name" }
    /// Two-line clip under the place name.
    static func rideHighlightDescription(_ name: String) -> String { "highlight.\(name).description" }
    /// The same published text, unclipped, in the sheet.
    static func rideHighlightDescriptionFull(_ name: String) -> String { "highlight.\(name).description.full" }

    /// Nested food under a recommended fuel stop.
    static func foodNearFuel(_ name: String) -> String { "foodNearFuel.\(name)" }
    /// Honest empty state under a fuel stop with no nearby food (FP-2).
    static let noFoodNearby = "noFoodNearby"
    /// Quiet banner after a food stop is added (FP-3).
    static let foodUndoBanner = "foodUndoBanner"
    static let foodUndoButton = "foodUndoButton"
    /// Same quiet banner after a ride highlight is added (H-3).
    static let highlightUndoBanner = "highlightUndoBanner"
    static let highlightUndoButton = "highlightUndoButton"
    /// The star pin for a ride highlight on the map (H-2).
    static func highlightPin(_ name: String) -> String { "highlightPin.\(name)" }

    static let roadPickToast = "roadPickToast"
    static let roadPickUndo = "roadPickUndo"
    static func roadPickVia(_ id: UUID) -> String { "roadPickVia.\(id.uuidString)" }
}
