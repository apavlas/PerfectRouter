#!/usr/bin/env python3
"""Linux/dev checks for Ask PerfectRouter.

Mirrors the ride-grounded prompt, on-device answers, and OpenAI-compatible
Chat Completions request that the iOS app uses in RideAssistantService.swift.
Run from the PerfectRouter repo root:

    python3 scripts/ride_assistant_selftest.py
    OPENAI_API_KEY=sk-... python3 scripts/ride_assistant_selftest.py --live
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import threading
import unittest
from dataclasses import dataclass, field
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib import error, request

REPO = Path(__file__).resolve().parents[1]
APP = REPO / "PerfectRouter"
SWIFT = APP / "RideAssistantService.swift"
DEFAULT_BASE_URL = "https://api.openai.com/v1"
DEFAULT_MODEL = "gpt-4o-mini"
TEMPERATURE = 0.3
MAX_TOKENS = 600
KM_PER_MILE = 1.609344


@dataclass
class Stop:
    name: str
    miles_from_start: float | None = None
    category: str | None = None


@dataclass
class RideContext:
    waypoints: list[str] = field(default_factory=list)
    distance_miles: float | None = None
    duration_seconds: float | None = None
    is_calculating: bool = False
    is_searching_gas: bool = False
    fuel_range_miles: float = 100.0
    recommended_fuel_stops: list[Stop] = field(default_factory=list)
    has_fuel_gap: bool = False
    rain_warning: str | None = None
    is_checking_weather: bool = False
    selected_category: str = "Gas"
    suggested_stops: list[Stop] = field(default_factory=list)
    gas_station_count: int = 0
    saved_route_names: list[str] = field(default_factory=list)
    recent_ride_names: list[str] = field(default_factory=list)
    error_message: str | None = None
    route_style: str = "Fastest"
    uses_metric: bool = False

    @property
    def has_planned_ride(self) -> bool:
        return len(self.waypoints) >= 2


def format_distance(miles: float, uses_metric: bool = False) -> str:
    display = miles * KM_PER_MILE if uses_metric else miles
    unit = "km" if uses_metric else "mi"
    if display < 10:
        return f"{display:.1f} {unit}"
    return f"{int(round(display))} {unit}"


def format_miles(miles: float) -> str:
    return format_distance(miles, uses_metric=False)


def format_duration(seconds: float) -> str:
    total = max(0, int(round(seconds)))
    hours = total // 3600
    minutes = (total % 3600) // 60
    if hours > 0:
        return f"{hours}h {minutes}m"
    return f"{minutes} min"


def describe_stop(stop: Stop, uses_metric: bool = False) -> str:
    text = stop.name
    if stop.miles_from_start is not None:
        text += f" (~{format_distance(stop.miles_from_start, uses_metric)} in)"
    return text


def completions_endpoint(base_url: str) -> str:
    root = base_url.strip().strip("/")
    resolved = root or DEFAULT_BASE_URL
    if resolved.endswith("chat/completions"):
        return resolved
    return resolved + "/chat/completions"


def first_non_empty(*values: str) -> str:
    for value in values:
        trimmed = value.strip()
        if trimmed:
            return trimmed
    return ""


def current_config(
    stored_key: str = "",
    env: dict[str, str] | None = None,
    plist_key: str = "",
    stored_base: str = "",
    stored_model: str = "",
) -> dict[str, str]:
    env = env or {}
    return {
        "apiKey": first_non_empty(
            stored_key,
            env.get("PERFECTROUTER_OPENAI_API_KEY", ""),
            env.get("OPENAI_API_KEY", ""),
            plist_key,
        ),
        "baseURL": first_non_empty(
            stored_base,
            env.get("PERFECTROUTER_OPENAI_BASE_URL", ""),
            DEFAULT_BASE_URL,
        ),
        "model": first_non_empty(
            stored_model,
            env.get("PERFECTROUTER_OPENAI_MODEL", ""),
            DEFAULT_MODEL,
        ),
    }


def context_block(context: RideContext) -> str:
    lines: list[str] = []
    if not context.waypoints:
        lines.append("- Stops: none yet. The rider hasn't set a start and a destination.")
    else:
        joined = " → ".join(context.waypoints)
        lines.append(f"- Stops ({len(context.waypoints)}): {joined}")

    if context.is_calculating:
        lines.append("- Route: still calculating.")
    elif context.distance_miles is not None:
        route = f"- Route: {format_distance(context.distance_miles, context.uses_metric)}"
        if context.duration_seconds is not None:
            route += f", about {format_duration(context.duration_seconds)}"
        lines.append(route)
    elif context.has_planned_ride:
        lines.append("- Route: start and destination are set, but no polyline yet.")
    else:
        lines.append("- Route: not calculated. Need at least two stops.")

    lines.append(f"- Route style: {context.route_style}")
    lines.append(f"- Tank range: {format_distance(context.fuel_range_miles, context.uses_metric)}")

    if not context.recommended_fuel_stops and context.is_searching_gas:
        lines.append("- Recommended fuel stops: still searching along the route.")
    elif not context.recommended_fuel_stops:
        if context.distance_miles is not None and context.distance_miles <= context.fuel_range_miles:
            lines.append("- Recommended fuel stops: none needed; the ride fits in one tank.")
        elif context.has_planned_ride:
            lines.append("- Recommended fuel stops: none selected.")
        else:
            lines.append("- Recommended fuel stops: none (no route yet).")
    else:
        stops = "; ".join(
            describe_stop(s, context.uses_metric) for s in context.recommended_fuel_stops
        )
        lines.append(f"- Recommended fuel stops: {stops}")

    if context.has_fuel_gap:
        lines.append("- Fuel gap: yes — a stretch of this route has no gas station within tank range.")
    else:
        lines.append("- Fuel gap: no")

    lines.append(f"- Gas stations found on route: {context.gas_station_count}")

    if context.is_checking_weather:
        lines.append("- Weather: still checking.")
    elif context.rain_warning:
        lines.append(f"- Weather: {context.rain_warning}")
    elif context.has_planned_ride:
        lines.append("- Weather: no rain warning (either rain is unlikely or WeatherKit wasn't available).")
    else:
        lines.append("- Weather: unknown until a route is planned.")

    lines.append(f"- Stop category being browsed: {context.selected_category}")
    cat = context.selected_category.lower()
    if not context.suggested_stops:
        lines.append(f"- Suggested {cat} stops: none listed right now.")
    else:
        stops = "; ".join(
            describe_stop(s, context.uses_metric) for s in context.suggested_stops[:8]
        )
        lines.append(f"- Suggested {cat} stops: {stops}")

    if not context.saved_route_names:
        lines.append("- Saved routes on this device: none")
    else:
        lines.append("- Saved routes: " + ", ".join(context.saved_route_names[:8]))

    if not context.recent_ride_names:
        lines.append("- Recent rides opened in Maps: none")
    else:
        lines.append("- Recent rides: " + ", ".join(context.recent_ride_names[:8]))

    if context.error_message:
        lines.append(f"- Planner error: {context.error_message}")

    return "\n".join(lines)


def system_prompt(context: RideContext) -> str:
    return (
        "You are PerfectRouter's ride assistant — not a generic chatbot.\n"
        "\n"
        "PerfectRouter is a motorcycle trip planner. Riders plot multi-stop rides on a map, "
        "get fuel / food / coffee / scenic / sights suggestions along the route, plan fuel stops "
        "from their tank range, check rain along the ride, pick hotels for each Evening, save and "
        "share rides, and hand off to Apple or Google Maps for turn-by-turn.\n"
        "\n"
        "How the app works (use this when the rider asks how to do something):\n"
        "- Add a destination with the search field on Plan Ride, or long-press the map to drop a start.\n"
        "- Category chips on the map (Gas, Food, Coffee, Scenic, Sights) show suggested stops along the current route. Tap a pin or a row to add it. Recommended fuel stops and hotels are checked, then applied.\n"
        "- The Tank range slider sets tank range for this ride; green pump pins are the auto-recommended fuel stops (planned with a ~15% reserve).\n"
        "- Route style is Fastest, Avoid Highways, Scenic, or Twisty (Twisty is Pro).\n"
        "- Navigate sends the ride to Apple Maps, or Google Maps if it is installed. That also logs the ride in Ride History (Pro).\n"
        "- Bookmark saves the ride on this device; Share sends a perfectrouter:// link another rider can open.\n"
        "\n"
        "Answer using the current-ride snapshot below. If the snapshot doesn't have the fact, say so "
        "and tell the rider how to get it in the app. Stay concise — this is glanced at on a phone, "
        "often in gloves. Distances use the same unit as the rest of the app (miles or kilometers). "
        "Do not invent gas stations, weather, or mileages that are not in the snapshot. If asked something "
        "unrelated to riding or PerfectRouter, briefly decline and offer ride help instead.\n"
        "\n"
        f"Current ride snapshot:\n{context_block(context)}"
    )


def _matches(question: str, keywords: list[str]) -> bool:
    for keyword in keywords:
        if " " in keyword:
            if keyword in question:
                return True
            continue
        pattern = r"(?<![a-z0-9])" + re.escape(keyword) + r"[a-z]*(?![a-z0-9])"
        if re.search(pattern, question):
            return True
    return False


def local_answer(question: str, context: RideContext) -> str:
    q = question.lower()
    if _matches(q, ["fuel", "gas", "petrol", "tank", "refuel", "fill up"]):
        return fuel_answer(context)
    if _matches(q, ["rain", "weather", "wet", "storm"]):
        return weather_answer(context)
    if _matches(q, ["food", "coffee", "scenic", "sights", "restaurant", "eat", "lunch", "suggest", "stop along"]):
        return suggestions_answer(context)
    if _matches(q, ["saved", "bookmark", "history", "past ride", "last ride"]):
        return history_answer(context)
    if _matches(q, ["maps", "navigate", "navigation", "google maps", "apple maps", "share"]):
        return maps_answer(context)
    if _matches(q, ["summarize", "summary", "how far", "how long", "distance", "duration", "this ride", "this route", "my route", "my ride"]):
        return summary_answer(context)
    if _matches(q, ["how do i", "how to", "what can", "what does perfectrouter", "using the app", "plan a ride", "plan a trip"]):
        return help_answer()
    return default_answer(context)


def help_answer() -> str:
    return (
        "Plan a ride on the map sheet:\n"
        "\n"
        "1. Search for a destination (or long-press the map to drop a start if you don't have a GPS fix).\n"
        "2. PerfectRouter routes from your current location to that place. Add more stops from the suggested pins or search.\n"
        "3. Set tank range with the Tank range slider — green pumps are the recommended fill-ups. Check them, then Apply.\n"
        "4. Use the Gas / Food / Coffee / Scenic / Sights chips to browse stops along the route.\n"
        "5. Navigate when you're ready to ride. Bookmark saves it; Share sends a link.\n"
        "\n"
        "Ask me about this ride's distance, fuel, weather, or suggested stops once you've plotted one."
    )


def summary_answer(context: RideContext) -> str:
    if not context.has_planned_ride:
        return (
            "There's no ride to summarize yet. Search for a destination on Plan Ride — "
            "PerfectRouter will route from your current location (or drop a start with a long-press)."
        )
    parts = [f"This ride is {' → '.join(context.waypoints)}."]
    if context.is_calculating:
        parts.append("The route is still calculating.")
    elif context.distance_miles is not None:
        stats = f"That's {format_distance(context.distance_miles, context.uses_metric)}"
        if context.duration_seconds is not None:
            stats += f" and about {format_duration(context.duration_seconds)}"
        stats += "."
        parts.append(stats)
    return " ".join(parts)


def fuel_answer(context: RideContext) -> str:
    parts = [
        f"Your tank range for this ride is {format_distance(context.fuel_range_miles, context.uses_metric)}."
    ]
    if not context.has_planned_ride:
        parts.append(
            "Plot a start and destination and I'll recommend fill-ups along the route — "
            "green pump pins, one per tank with a small reserve."
        )
        return " ".join(parts)
    if context.is_calculating:
        parts.append("Waiting on the route before fuel stops can be planned.")
        return " ".join(parts)
    if context.distance_miles is not None and context.distance_miles <= context.fuel_range_miles:
        parts.append(
            f"This ride is {format_distance(context.distance_miles, context.uses_metric)}, so it fits in one tank — "
            "no fuel stop is required."
        )
        return " ".join(parts)
    if context.is_searching_gas and not context.recommended_fuel_stops:
        parts.append(
            "Still searching for gas along the route. Ask again in a moment for recommended fill-ups."
        )
        return " ".join(parts)
    if not context.recommended_fuel_stops:
        parts.append("No recommended fuel stop has been picked yet.")
    else:
        listed = ". ".join(
            f"Fuel stop {i + 1}: {describe_stop(stop, context.uses_metric)}"
            for i, stop in enumerate(context.recommended_fuel_stops)
        )
        parts.append(f"Recommended: {listed}.")
    if context.has_fuel_gap:
        parts.append(
            "There's a stretch with no gas station within range — consider another path, "
            "a shorter hop, or bumping tank range if that's realistic."
        )
    if context.gas_station_count > 0:
        parts.append(
            f"{context.gas_station_count} stations were found along the route; "
            "you can tap any of them on the map or in the Gas list."
        )
    return " ".join(parts)


def weather_answer(context: RideContext) -> str:
    if context.is_checking_weather:
        return (
            "Still checking WeatherKit along the route. Rain warnings show on Plan Ride "
            "when the chance is 30% or more at the time you'd be passing through."
        )
    if context.rain_warning:
        return context.rain_warning
    if context.has_planned_ride:
        return (
            "No rain warning on this ride — either the chance stays under 30% along your path, "
            "or weather data wasn't available. Packing a light rain layer is still reasonable on a motorcycle."
        )
    return (
        "Weather is checked along a calculated route. Add a destination first, then ask again — "
        "PerfectRouter samples the ride and flags rain at the time you'd pass through."
    )


def suggestions_answer(context: RideContext) -> str:
    if not context.has_planned_ride:
        return (
            "Suggested stops show up after you have a route. Add a destination, then use the "
            "Gas, Food, Coffee, Scenic, or Sights chips on the map. Tap a pin to add it before the destination."
        )
    if not context.suggested_stops:
        return (
            f"No {context.selected_category.lower()} stops are listed for this route right now. "
            "Try another category chip, or search for a specific place to add it by hand."
        )
    listed = "; ".join(describe_stop(s, context.uses_metric) for s in context.suggested_stops[:5])
    return (
        f"Browsing {context.selected_category.lower()} along this ride. Nearby picks: {listed}. "
        "Tap one on the map or in the list to add it as a stop."
    )


def history_answer(context: RideContext) -> str:
    parts: list[str] = []
    if not context.saved_route_names:
        parts.append("No saved routes on this device yet. Use the bookmark on Plan Ride to keep one.")
    else:
        names = ", ".join(context.saved_route_names[:8])
        parts.append(f"Saved routes: {names}. Tap one on Plan Ride to reload it.")
    if not context.recent_ride_names:
        parts.append("Ride History is empty until you Navigate.")
    else:
        names = ", ".join(context.recent_ride_names[:8])
        parts.append(f"Recent rides sent to Maps: {names}.")
    return " ".join(parts)


def maps_answer(context: RideContext) -> str:
    if not context.has_planned_ride:
        return (
            "Navigate is available once a route is plotted. PerfectRouter plans the ride; "
            "Apple Maps (or Google Maps, if installed) does turn-by-turn. Sharing a route sends "
            "a perfectrouter:// link another rider can open."
        )
    start = context.waypoints[0]
    end = context.waypoints[-1]
    return (
        f"This ride is ready to hand off. Navigate on Plan Ride sends {start} → {end} "
        "to Apple Maps, or Google Maps if you have it. That also logs the ride in History. "
        "Share Route sends a link that reloads these stops in PerfectRouter."
    )


def default_answer(context: RideContext) -> str:
    parts = [summary_answer(context)]
    if context.has_planned_ride:
        parts.append(
            f"I can also talk through fuel stops, weather, suggested {context.selected_category.lower()} "
            "stops, or how to open this in Maps."
        )
    else:
        parts.append("Ask how to plan a ride, or about fuel planning and stop types.")
    parts.append(
        "This is the on-device assistant (no API key in Settings). Add an OpenAI-compatible key "
        "under Settings → Ride Assistant for live model answers, still grounded in this same ride snapshot."
    )
    return " ".join(parts)


SAMPLE_RIDE = RideContext(
    waypoints=["Current Location", "Atlanta, GA"],
    distance_miles=145.0,
    duration_seconds=2.5 * 3600,
    fuel_range_miles=100.0,
    recommended_fuel_stops=[Stop("Shell on I-20", 90.0, "Gas")],
    has_fuel_gap=False,
    rain_warning="40% chance of rain along your route (around 80 mi from start). Pack rain gear.",
    selected_category="Food",
    suggested_stops=[
        Stop("The Varsity", 140.0, "Food"),
        Stop("Mary Mac's Tea Room", 142.0, "Food"),
    ],
    gas_station_count=12,
    saved_route_names=["Augusta → Savannah"],
    recent_ride_names=["Current Location → Atlanta, GA"],
)

EMPTY_RIDE = RideContext(fuel_range_miles=100.0)


def chat_body(question: str, context: RideContext, model: str = DEFAULT_MODEL) -> dict[str, Any]:
    return {
        "model": model,
        "temperature": TEMPERATURE,
        "max_tokens": MAX_TOKENS,
        "messages": [
            {"role": "system", "content": system_prompt(context)},
            {"role": "user", "content": question},
        ],
    }


def post_chat(url: str, api_key: str, body: dict[str, Any], timeout: int = 60) -> str:
    data = json.dumps(body).encode()
    req = request.Request(
        url,
        data=data,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Authorization": f"Bearer {api_key}",
        },
    )
    try:
        with request.urlopen(req, timeout=timeout) as resp:
            payload = json.loads(resp.read().decode())
    except error.HTTPError as exc:
        detail = exc.read().decode(errors="replace")
        raise RuntimeError(f"HTTP {exc.code}: {detail}") from exc
    choices = payload.get("choices") or []
    content = ((choices[0].get("message") or {}).get("content") or "").strip()
    if not content:
        raise RuntimeError("empty assistant reply")
    return content


class RideAssistantTests(unittest.TestCase):
    def test_swift_grounding_contract(self) -> None:
        source = SWIFT.read_text()
        for needle in (
            "not a generic chatbot",
            "Current ride snapshot",
            "chat/completions",
            "localAnswer",
            "PERFECTROUTER_OPENAI_API_KEY",
            "OPENAI_API_KEY",
            "gpt-4o-mini",
            "Do not invent gas stations",
            "perfectrouter://",
            r"\\b\(escaped)[a-z]*\\b",
        ):
            self.assertIn(needle, source, f"missing {needle!r} in RideAssistantService.swift")
        self.assertNotIn("MotoRoute", source)
        self.assertNotIn("MOTOROUTE_OPENAI_API_KEY", source)

        ui = (APP / "ContentView.swift").read_text()
        self.assertIn("Ask PerfectRouter", ui)
        self.assertIn("showingAssistant", ui)
        self.assertIn("RideAssistantView", ui)

        settings = (APP / "SettingsView.swift").read_text()
        self.assertIn("Ride Assistant", settings)
        self.assertIn("assistantAPIKey", settings)

        planner = (APP / "RoutePlannerViewModel.swift").read_text()
        self.assertIn("func rideContext()", planner)
        self.assertIn("coordinates stay on-device", planner)
        self.assertIn("isSearchingGas:", planner)

        context = (APP / "RideContext.swift").read_text()
        self.assertIn("isSearchingGas", context)

    def test_formatters(self) -> None:
        self.assertEqual(format_miles(9.4), "9.4 mi")
        self.assertEqual(format_miles(145.2), "145 mi")
        self.assertEqual(format_duration(2.5 * 3600), "2h 30m")
        self.assertEqual(format_duration(45 * 60), "45 min")

    def test_completions_endpoint(self) -> None:
        self.assertEqual(
            completions_endpoint(""),
            "https://api.openai.com/v1/chat/completions",
        )
        self.assertEqual(
            completions_endpoint("http://127.0.0.1:11434/v1"),
            "http://127.0.0.1:11434/v1/chat/completions",
        )
        self.assertEqual(
            completions_endpoint("https://example.com/v1/chat/completions"),
            "https://example.com/v1/chat/completions",
        )

    def test_config_priority(self) -> None:
        cfg = current_config(
            stored_key="sk-settings",
            env={"OPENAI_API_KEY": "sk-env", "PERFECTROUTER_OPENAI_API_KEY": "sk-pr"},
            plist_key="sk-plist",
        )
        self.assertEqual(cfg["apiKey"], "sk-settings")
        cfg = current_config(env={"OPENAI_API_KEY": "sk-env", "PERFECTROUTER_OPENAI_API_KEY": "sk-pr"})
        self.assertEqual(cfg["apiKey"], "sk-pr")
        cfg = current_config(env={"OPENAI_API_KEY": "sk-env"})
        self.assertEqual(cfg["apiKey"], "sk-env")
        cfg = current_config(plist_key="sk-plist")
        self.assertEqual(cfg["apiKey"], "sk-plist")
        cfg = current_config()
        self.assertEqual(cfg["apiKey"], "")
        self.assertEqual(cfg["model"], DEFAULT_MODEL)

    def test_context_mentions_ride_facts(self) -> None:
        block = context_block(SAMPLE_RIDE)
        self.assertIn("Current Location → Atlanta, GA", block)
        self.assertIn("145 mi", block)
        self.assertIn("Shell on I-20", block)
        self.assertIn("40% chance of rain", block)
        self.assertIn("The Varsity", block)
        self.assertIn("Augusta → Savannah", block)
        self.assertIn("Route style: Fastest", block)

    def test_system_prompt_is_perfectrouter_not_generic(self) -> None:
        prompt = system_prompt(SAMPLE_RIDE)
        self.assertIn("not a generic chatbot", prompt)
        self.assertIn("Tank range slider", prompt)
        self.assertIn("Current ride snapshot", prompt)
        self.assertIn("Shell on I-20", prompt)
        self.assertIn("Do not invent gas stations", prompt)
        self.assertNotIn("MotoRoute", prompt)

    def test_local_fuel_uses_recommended_stop(self) -> None:
        reply = local_answer("Where should I stop for fuel?", SAMPLE_RIDE)
        self.assertIn("Shell on I-20", reply)
        self.assertIn("100 mi", reply)
        self.assertNotIn("invent", reply.lower())

    def test_local_weather_uses_snapshot(self) -> None:
        reply = local_answer("Do I need rain gear?", SAMPLE_RIDE)
        self.assertIn("40%", reply)

    def test_local_help_explains_the_app(self) -> None:
        reply = local_answer("How do I plan a ride?", EMPTY_RIDE)
        self.assertIn("long-press", reply)
        self.assertIn("Tank range", reply)
        self.assertIn("Sights", reply)
        self.assertIn("Navigate", reply)
        self.assertNotIn("MotoRoute", reply)

    def test_empty_ride_does_not_invent_a_route(self) -> None:
        reply = local_answer("Summarize this ride", EMPTY_RIDE)
        self.assertIn("no ride to summarize", reply.lower())
        self.assertNotIn("Atlanta", reply)

    def test_unrelated_question_stays_on_the_ride(self) -> None:
        reply = local_answer("Write me a poem about taxes", SAMPLE_RIDE)
        self.assertIn("Current Location → Atlanta, GA", reply)
        self.assertIn("on-device assistant", reply)

    def test_substring_keywords_do_not_steal_the_topic(self) -> None:
        vegas = local_answer("Is Las Vegas nearby?", SAMPLE_RIDE)
        self.assertNotIn("Shell on I-20", vegas)
        self.assertFalse(_matches("las vegas", ["gas"]))
        self.assertTrue(_matches("where should i stop for fuel?", ["fuel", "gas"]))
        great = local_answer("Is this a great day?", SAMPLE_RIDE)
        self.assertNotIn("The Varsity", great)
        self.assertFalse(_matches("great day", ["eat"]))
        self.assertTrue(_matches("will it be raining?", ["rain"]))
        self.assertTrue(_matches("any restaurants nearby?", ["restaurant"]))
        self.assertTrue(_matches("need gasoline?", ["gas"]))
        self.assertTrue(_matches("any suggested stops?", ["suggest"]))
        self.assertTrue(_matches("any suggestions?", ["suggest"]))
        raining = local_answer("Will it be raining?", SAMPLE_RIDE)
        self.assertIn("40%", raining)
        restaurants = local_answer("Any restaurants along the way?", SAMPLE_RIDE)
        self.assertIn("The Varsity", restaurants)
        gasoline = local_answer("Do I need gasoline?", SAMPLE_RIDE)
        self.assertIn("Shell on I-20", gasoline)
        suggested = local_answer("Any suggested stops?", SAMPLE_RIDE)
        self.assertIn("The Varsity", suggested)

    def test_searching_gas_does_not_claim_no_fuel_stops(self) -> None:
        searching = RideContext(
            waypoints=["Current Location", "Atlanta, GA"],
            distance_miles=145.0,
            duration_seconds=2.5 * 3600,
            fuel_range_miles=100.0,
            is_searching_gas=True,
        )
        block = context_block(searching)
        self.assertIn("still searching along the route", block)
        self.assertNotIn("none selected", block)
        self.assertNotIn("none needed", block)
        reply = local_answer("Where should I stop for fuel?", searching)
        self.assertIn("Still searching for gas", reply)
        self.assertNotIn("No recommended fuel stop has been picked yet", reply)

    def test_mock_live_model_call(self) -> None:
        captured: dict[str, Any] = {}

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("Content-Length", "0"))
                captured["path"] = self.path
                captured["auth"] = self.headers.get("Authorization")
                captured["body"] = json.loads(self.rfile.read(length))
                payload = {
                    "choices": [
                        {
                            "message": {
                                "content": "Stop at Shell on I-20 about 90 mi in; pack rain gear for the 40% chance."
                            }
                        }
                    ]
                }
                raw = json.dumps(payload).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def log_message(self, fmt: str, *args: Any) -> None:
                return

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            host, port = server.server_address[:2]
            url = completions_endpoint(f"http://{host}:{port}/v1")
            reply = post_chat(url, "sk-test", chat_body("Where should I fuel?", SAMPLE_RIDE))
        finally:
            server.shutdown()
            server.server_close()

        self.assertIn("Shell on I-20", reply)
        self.assertEqual(captured["path"], "/v1/chat/completions")
        self.assertEqual(captured["auth"], "Bearer sk-test")
        body = captured["body"]
        self.assertEqual(body["model"], DEFAULT_MODEL)
        self.assertEqual(body["temperature"], TEMPERATURE)
        self.assertEqual(body["messages"][0]["role"], "system")
        self.assertIn("Current Location → Atlanta, GA", body["messages"][0]["content"])
        self.assertEqual(body["messages"][-1]["content"], "Where should I fuel?")


def run_live(api_key: str) -> str:
    base = os.environ.get("PERFECTROUTER_OPENAI_BASE_URL") or DEFAULT_BASE_URL
    model = os.environ.get("PERFECTROUTER_OPENAI_MODEL") or DEFAULT_MODEL
    url = completions_endpoint(base)
    question = "Where should I stop for fuel, and do I need rain gear?"
    reply = post_chat(url, api_key, chat_body(question, SAMPLE_RIDE, model=model))
    print("LIVE_MODEL", model, file=sys.stderr)
    print("LIVE_QUESTION", question, file=sys.stderr)
    print(reply)
    if "Shell" not in reply and "I-20" not in reply:
        print("warning: live reply did not mention the snapshot fuel stop", file=sys.stderr)
    return reply


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--live",
        action="store_true",
        help="Call a real Chat Completions endpoint using PERFECTROUTER_OPENAI_API_KEY or OPENAI_API_KEY",
    )
    args = parser.parse_args()

    suite = unittest.defaultTestLoader.loadTestsFromTestCase(RideAssistantTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    if not result.wasSuccessful():
        return 1

    print("\n--- sample on-device answers ---")
    for question in (
        "How do I plan a ride?",
        "Summarize this ride",
        "Where should I stop for fuel?",
        "Do I need rain gear?",
    ):
        print(f"Q: {question}")
        print(f"A: {local_answer(question, SAMPLE_RIDE)}")
        print()

    if args.live:
        key = first_non_empty(
            os.environ.get("PERFECTROUTER_OPENAI_API_KEY", ""),
            os.environ.get("OPENAI_API_KEY", ""),
        )
        if not key:
            print(
                "No PERFECTROUTER_OPENAI_API_KEY or OPENAI_API_KEY in the environment; "
                "skipping live model call (on-device path still passed).",
                file=sys.stderr,
            )
            return 0
        run_live(key)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
