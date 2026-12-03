# PerfectRouter

A SwiftUI + MapKit iOS app for planning motorcycle rides: multi-stop routing, fuel-range stops, corridor suggestions (gas, food, coffee, scenic), weather along the route, and save/share.

## Requirements

- Xcode 15 or later
- iOS 17.0+ deployment target

## Setup

1. Clone this repo and open **`PerfectRouter.xcodeproj`** at the repo root. Use the shared **PerfectRouter** scheme (included under `xcshareddata`).
2. Select an iOS Simulator or a signed-in development team for a device, then build and run. In the simulator, set a location via **Features → Location** if you want a GPS fix other than the built-in Augusta, GA default.

Do **not** create a new Xcode project or drag individual Swift files into a blank app — this repo already is the app target plus `PerfectRouterTests`.

## How it works

- **Multi-stop routing**: `RoutePlannerViewModel.recalculateRoute()` runs one `MKDirections` request per consecutive waypoint pair and stores each leg's `MKRoute`.
- **Stop recommendations**: `StopSuggestionService` samples the route corridor and runs `MKLocalSearch` for the selected category.
- **Fuel awareness**: rider-added gas fills (`Waypoint.isGasFill`) and suggested pumps feed `planFuelStops`. Fills persist through save, share, and import.
- **Navigate**: two-stop rides use `MKMapItem.openMaps`; three or more use Apple's unified `maps.apple.com/directions` URL (repeated `waypoint` parameters). Google Maps is used when installed.
- **Save & share**: rides serialize as `SharedRoute` (JSON + `perfectrouter://` link) and are stored locally via `SavedRouteStore`.

## Ask PerfectRouter

The Plan Ride sheet has **Ask PerfectRouter** (sparkles row after Saved Routes, and in the ••• menu). Questions are answered from a snapshot of the current ride — stop names, distance, duration, tank range, recommended fuel stops, weather warning, suggested stops, saved routes, and ride history — not as a generic chatbot.

### On-device (no key)

Leave the API key blank. Answers come from that ride snapshot and from how PerfectRouter itself works. This is the path to use when secrets aren't available.

### Live model

Settings → Ride Assistant, or an Xcode scheme environment variable / Info.plist key:

| Setting | Where | Default |
| --- | --- | --- |
| API key | Settings, `PERFECTROUTER_OPENAI_API_KEY`, or `OPENAI_API_KEY` | (empty → on-device) |
| Model | Settings or `PERFECTROUTER_OPENAI_MODEL` | `gpt-4o-mini` |
| Base URL | Settings or `PERFECTROUTER_OPENAI_BASE_URL` | `https://api.openai.com/v1` |

The key is stored on-device (`UserDefaults`) and is sent only as a Bearer token to the configured Chat Completions endpoint (`POST …/chat/completions`). The request body is the question, recent chat turns, and the ride snapshot above — not raw GPS coordinates.

Any OpenAI-compatible server works, including a local Ollama or LM Studio `/v1` endpoint. `Info.plist` allows local networking for that case.

To try the same prompt and API wiring without the iOS simulator:

```bash
python3 scripts/ride_assistant_selftest.py
OPENAI_API_KEY=sk-... python3 scripts/ride_assistant_selftest.py --live
```

## Tests

The **PerfectRouter** scheme includes `PerfectRouterTests` (unit) and `PerfectRouterUITests` (simulator). UI tests launch the app with `-UITestStubServices`, which injects canned directions and stop-search results so the suite does not call live MapKit. The same tests run on iPhone and iPad. In Xcode: **Product → Test**, or pass any simulator name:

```bash
scripts/run-tests.sh "iPhone 16"
scripts/run-tests.sh "iPad Pro 11-inch (M5)"
```

That runs both targets on the named simulator and prints a pass/fail summary. Quote names that contain spaces or parentheses. The same invocation without the script:

```bash
xcodebuild test -project PerfectRouter.xcodeproj -scheme PerfectRouter -destination 'platform=iOS Simulator,name=iPhone 16'
xcodebuild test -project PerfectRouter.xcodeproj -scheme PerfectRouter -destination 'platform=iOS Simulator,name=iPad Pro 11-inch (M5)'
```
