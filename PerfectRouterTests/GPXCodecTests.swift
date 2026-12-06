import XCTest
import CoreLocation
import UIKit
import UniformTypeIdentifiers
@testable import PerfectRouter

/// Unit tests for GPX encode/decode: waypoints, optional track, filename, and
/// XML escaping. Import maps `<wpt>` into plan waypoints.
@MainActor
final class GPXCodecTests: XCTestCase {

    private func waypoint(_ name: String, lat: Double, lon: Double) -> Waypoint {
        Waypoint(name: name, coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon))
    }

    func testSuggestedFilenameFormat() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = cal.date(from: DateComponents(
            timeZone: TimeZone(secondsFromGMT: 0),
            year: 2026, month: 9, day: 29, hour: 16, minute: 5
        ))!
        let name = GPXCodec.suggestedFilename(
            date: date,
            calendar: cal,
            timeZone: TimeZone(secondsFromGMT: 0)!
        )
        XCTAssertEqual(name, "PerfectRouter-20260929-1605.gpx")
    }

    func testEncodeDecodeRoundTripWaypointsOnly() throws {
        let waypoints = [
            waypoint("Home", lat: 33.4735, lon: -82.0105),
            waypoint("Blue Ridge Café", lat: 34.87, lon: -83.4),
            waypoint("Overlook", lat: 35.05, lon: -83.19),
        ]
        let data = GPXCodec.encode(
            waypoints: waypoints,
            trackCoordinates: [],
            name: "Home → Overlook",
            date: Date(timeIntervalSince1970: 1_000_000)
        )
        let xml = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(xml.contains("<gpx "))
        XCTAssertTrue(xml.contains("<wpt lat=\"33.4735\" lon=\"-82.0105\">"))
        XCTAssertTrue(xml.contains("<name>Blue Ridge Café</name>") || xml.contains("Blue Ridge"))
        XCTAssertFalse(xml.contains("<trk>"), "waypoints-only export must omit track")

        let decoded = try GPXCodec.decode(data)
        XCTAssertEqual(decoded.waypoints.count, 3)
        XCTAssertEqual(decoded.waypoints[0].name, "Home")
        XCTAssertEqual(decoded.waypoints[0].coordinate.latitude, 33.4735, accuracy: 0.0001)
        XCTAssertEqual(decoded.waypoints[0].coordinate.longitude, -82.0105, accuracy: 0.0001)
        XCTAssertEqual(decoded.waypoints[1].name, "Blue Ridge Café")
        XCTAssertEqual(decoded.waypoints[2].name, "Overlook")
        XCTAssertTrue(decoded.trackCoordinates.isEmpty)
        XCTAssertEqual(decoded.name, "Home → Overlook")
    }

    func testEncodeIncludesTrackWhenProvided() throws {
        let waypoints = [
            waypoint("A", lat: 33.0, lon: -82.0),
            waypoint("B", lat: 34.0, lon: -81.0),
        ]
        // The middle point is well off the A→B line, so thinning keeps it.
        let track = [
            CLLocationCoordinate2D(latitude: 33.0, longitude: -82.0),
            CLLocationCoordinate2D(latitude: 33.8, longitude: -81.5),
            CLLocationCoordinate2D(latitude: 34.0, longitude: -81.0),
        ]
        let data = GPXCodec.encode(waypoints: waypoints, trackCoordinates: track, name: "Ride")
        let xml = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(xml.contains("<trk>"))
        XCTAssertTrue(xml.contains("<trkpt lat=\"33.8\" lon=\"-81.5\">"))

        let decoded = try GPXCodec.decode(data)
        XCTAssertEqual(decoded.waypoints.count, 2)
        XCTAssertEqual(decoded.trackCoordinates.count, 3)
        XCTAssertEqual(decoded.trackCoordinates[1].latitude, 33.8, accuracy: 0.0001)
    }

    func testEncodeEscapesXMLSpecialCharacters() {
        let waypoints = [
            waypoint("A & B <top>", lat: 33, lon: -82),
            waypoint("End", lat: 34, lon: -81),
        ]
        let xml = String(decoding: GPXCodec.encode(waypoints: waypoints), as: UTF8.self)
        XCTAssertTrue(xml.contains("A &amp; B &lt;top&gt;"))
        XCTAssertFalse(xml.contains("A & B <top>"))
    }

    func testDecodeTrackOnlyUsesStartAndEnd() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Other" xmlns="http://www.topografix.com/GPX/1/1">
          <trk>
            <trkseg>
              <trkpt lat="40.0" lon="-74.0"></trkpt>
              <trkpt lat="40.5" lon="-73.5"></trkpt>
              <trkpt lat="41.0" lon="-73.0"></trkpt>
            </trkseg>
          </trk>
        </gpx>
        """
        let decoded = try GPXCodec.decode(Data(xml.utf8))
        XCTAssertEqual(decoded.waypoints.count, 2)
        XCTAssertEqual(decoded.waypoints[0].name, "Start")
        XCTAssertEqual(decoded.waypoints[0].coordinate.latitude, 40.0, accuracy: 0.0001)
        XCTAssertEqual(decoded.waypoints[1].name, "End")
        XCTAssertEqual(decoded.waypoints[1].coordinate.latitude, 41.0, accuracy: 0.0001)
        XCTAssertEqual(decoded.trackCoordinates.count, 3)
    }

    func testDecodeRejectsEmptyAndNonGPX() {
        XCTAssertThrowsError(try GPXCodec.decode(Data())) { error in
            XCTAssertEqual(error as? GPXCodec.DecodeError, .empty)
        }
        XCTAssertThrowsError(try GPXCodec.decode(Data("<html></html>".utf8))) { error in
            XCTAssertEqual(error as? GPXCodec.DecodeError, .notGPX)
        }
        let bare = Data("<gpx version=\"1.1\"></gpx>".utf8)
        XCTAssertThrowsError(try GPXCodec.decode(bare)) { error in
            XCTAssertEqual(error as? GPXCodec.DecodeError, .noCoordinates)
        }
    }

    func testViewModelImportGPXReplacesWaypoints() {
        let viewModel = RoutePlannerViewModel()
        viewModel.addWaypoint(waypoint("Old", lat: 10, lon: 10))
        let data = GPXCodec.encode(waypoints: [
            waypoint("Start", lat: 33.4735, lon: -82.0105),
            waypoint("End", lat: 34.87, lon: -83.4),
        ])
        XCTAssertTrue(viewModel.importGPX(data: data))
        XCTAssertEqual(viewModel.waypoints.count, 2)
        XCTAssertEqual(viewModel.waypoints[0].name, "Start")
        XCTAssertEqual(viewModel.waypoints[1].name, "End")
        XCTAssertNil(viewModel.importNotice)
    }

    // MARK: - Size cap

    private func manyStops(_ count: Int) -> [Waypoint] {
        (0..<count).map { i in
            waypoint("Stop \(i)", lat: 33.0 + Double(i) * 0.001, lon: -82.0)
        }
    }

    func testDecodeKeepsAtMostMaxWaypointsWithStartAndDestination() throws {
        let data = GPXCodec.encode(waypoints: manyStops(400))
        let decoded = try GPXCodec.decode(data)
        XCTAssertEqual(decoded.waypoints.count, GPXCodec.maxWaypoints)
        XCTAssertEqual(decoded.originalWaypointCount, 400)
        XCTAssertTrue(decoded.wasTrimmed)
        XCTAssertEqual(decoded.waypoints.first?.name, "Stop 0")
        XCTAssertEqual(decoded.waypoints.last?.name, "Stop 399")
        // Ride order kept, no duplicates.
        let indices = decoded.waypoints.compactMap { Int($0.name.dropFirst(5)) }
        XCTAssertEqual(indices, indices.sorted())
        XCTAssertEqual(Set(indices).count, indices.count)
    }

    func testDecodeAtTheCapIsUntouched() throws {
        let decoded = try GPXCodec.decode(GPXCodec.encode(waypoints: manyStops(GPXCodec.maxWaypoints)))
        XCTAssertEqual(decoded.waypoints.count, GPXCodec.maxWaypoints)
        XCTAssertFalse(decoded.wasTrimmed)
    }

    func testDecodeRejectsOversizedFile() {
        let huge = Data(count: GPXCodec.maxFileBytes + 1)
        XCTAssertThrowsError(try GPXCodec.decode(huge)) { error in
            XCTAssertEqual(error as? GPXCodec.DecodeError, .tooLarge)
        }
    }

    func testViewModelImportTellsRiderWhenStopsWereLeftOut() {
        let viewModel = RoutePlannerViewModel()
        XCTAssertTrue(viewModel.importGPX(data: GPXCodec.encode(waypoints: manyStops(250))))
        XCTAssertEqual(viewModel.waypoints.count, GPXCodec.maxWaypoints)
        XCTAssertEqual(viewModel.importNotice,
                       RoutePlannerViewModel.gpxTrimmedNotice(kept: GPXCodec.maxWaypoints, of: 250))
        // A later normal import clears the old notice.
        XCTAssertTrue(viewModel.importGPX(data: GPXCodec.encode(waypoints: manyStops(3))))
        XCTAssertNil(viewModel.importNotice)
    }

    // MARK: - Route section and thinning

    func testEncodeWritesStopsAsAnOrderedRouteBeforeTheTrack() {
        let waypoints = [
            waypoint("Start", lat: 33.0, lon: -82.0),
            waypoint("Gas", lat: 33.5, lon: -81.6),
            waypoint("End", lat: 34.0, lon: -81.0),
        ]
        let track = [
            CLLocationCoordinate2D(latitude: 33.0, longitude: -82.0),
            CLLocationCoordinate2D(latitude: 33.8, longitude: -81.5),
            CLLocationCoordinate2D(latitude: 34.0, longitude: -81.0),
        ]
        let xml = String(decoding: GPXCodec.encode(waypoints: waypoints, trackCoordinates: track, name: "Ride"), as: UTF8.self)
        guard let lastWpt = xml.range(of: "</wpt>", options: .backwards),
              let rte = xml.range(of: "<rte>"),
              let trk = xml.range(of: "<trk>") else {
            return XCTFail("missing wpt, rte or trk")
        }
        // GPX 1.1 order: wpt*, rte*, trk*.
        XCTAssertLessThan(lastWpt.upperBound, rte.lowerBound)
        XCTAssertLessThan(rte.upperBound, trk.lowerBound)
        XCTAssertEqual(xml.components(separatedBy: "<rtept ").count - 1, 3)
        let start = xml.range(of: "<rtept lat=\"33.0\"")!
        let gas = xml.range(of: "<rtept lat=\"33.5\"")!
        let end = xml.range(of: "<rtept lat=\"34.0\"")!
        XCTAssertLessThan(start.lowerBound, gas.lowerBound)
        XCTAssertLessThan(gas.lowerBound, end.lowerBound)
    }

    func testDecodeFallsBackToRoutePoints() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Garmin" xmlns="http://www.topografix.com/GPX/1/1">
          <rte>
            <name>Loop</name>
            <rtept lat="40.0" lon="-74.0"><name>Home</name></rtept>
            <rtept lat="40.5" lon="-73.5"></rtept>
            <rtept lat="41.0" lon="-73.0"><name>Diner</name></rtept>
          </rte>
        </gpx>
        """
        let decoded = try GPXCodec.decode(Data(xml.utf8))
        XCTAssertEqual(decoded.waypoints.map(\.name), ["Home", "Stop 2", "Diner"])
        XCTAssertNil(decoded.name, "a route's name is not the file's metadata name")
    }

    func testThinningDropsPointsOnAStraightLine() {
        let line = (0...1_000).map { CLLocationCoordinate2D(latitude: 35, longitude: -100 + Double($0) * 0.001) }
        let thinned = GPXCodec.thinned(line)
        XCTAssertLessThanOrEqual(thinned.count, 3, "only the ends (and chunk joins) remain")
        XCTAssertEqual(thinned.first?.longitude, line.first?.longitude)
        XCTAssertEqual(thinned.last?.longitude, line.last?.longitude)
    }

    func testThinningKeepsCurves() {
        // A zigzag 200 m either side of the axis: every corner must stay.
        let zigzag = (0...20).map {
            CLLocationCoordinate2D(latitude: 35 + ($0 % 2 == 0 ? 0 : 0.0018), longitude: -100 + Double($0) * 0.01)
        }
        XCTAssertEqual(GPXCodec.thinned(zigzag).count, zigzag.count)
    }

    func testThinningRespectsThePointCap() {
        let zigzag = (0..<6_000).map {
            CLLocationCoordinate2D(latitude: 35 + ($0 % 2 == 0 ? 0 : 0.001), longitude: -100 + Double($0) * 0.0005)
        }
        let thinned = GPXCodec.thinned(zigzag, maxPoints: 1_000)
        XCTAssertLessThanOrEqual(thinned.count, 1_000)
        XCTAssertGreaterThanOrEqual(thinned.count, 2)
    }

    func testThinningReachesASmallCapOnALongLine() {
        let line = (0..<5_000).map { CLLocationCoordinate2D(latitude: 35, longitude: -100 + Double($0) * 0.0001) }
        XCTAssertLessThanOrEqual(GPXCodec.thinned(line, maxPoints: 2).count, 2)
    }

    func testThinningKeepsADetourAcrossTheDateline() {
        // ~107 m west of the start, then across 180°: the middle point is a
        // real corner and must stay.
        let track = [
            CLLocationCoordinate2D(latitude: -16.8, longitude: 179.999),
            CLLocationCoordinate2D(latitude: -16.8, longitude: 179.998),
            CLLocationCoordinate2D(latitude: -16.8, longitude: -179.999),
        ]
        XCTAssertEqual(GPXCodec.thinned(track).count, 3)
    }

    // MARK: - Share file

    func testSharePresenterUsesTheDeeperSheetWhenItIsNotTheKeyWindow() {
        let map = UIViewController()
        let shareRide = UIViewController()
        let chosen = GPXSharePresenter.preferredTarget([
            .init(controller: map, depth: 0, isKeyWindow: true),
            .init(controller: shareRide, depth: 2, isKeyWindow: false),
        ])
        XCTAssertTrue(chosen?.controller === shareRide)
    }

    func testSharePresenterStaysOnTheKeyWindowWhenNothingElseIsPresented() {
        let map = UIViewController()
        let other = UIViewController()
        let chosen = GPXSharePresenter.preferredTarget([
            .init(controller: other, depth: 0, isKeyWindow: false),
            .init(controller: map, depth: 0, isKeyWindow: true),
        ])
        XCTAssertTrue(chosen?.controller === map)
        XCTAssertNil(GPXSharePresenter.preferredTarget([]))
    }

    func testActivityItemHandsTheFileToTheShareSheet() {
        let url = URL(fileURLWithPath: "/tmp/PerfectRouter-20260929-1605.gpx")
        let item = GPXFileActivityItem(fileURL: url)
        let sheet = UIActivityViewController(activityItems: ["placeholder"], applicationActivities: nil)
        XCTAssertEqual(item.activityViewControllerPlaceholderItem(sheet) as? URL, url)
        XCTAssertEqual(item.activityViewController(sheet, itemForActivityType: nil) as? URL, url)
        XCTAssertEqual(
            item.activityViewController(sheet, dataTypeIdentifierForActivityType: .airDrop),
            GPXFileActivityItem.typeIdentifier
        )
        XCTAssertEqual(
            item.activityViewController(sheet, subjectForActivityType: nil),
            "PerfectRouter-20260929-1605"
        )
        XCTAssertTrue(
            GPXFileActivityItem.typeIdentifier == "com.topografix.gpx"
                || GPXFileActivityItem.typeIdentifier == UTType.xml.identifier
        )
    }

    func testMakeGPXFileURLWritesNamedWaypointsAndSkipsTrackWithoutAPolyline() throws {
        let viewModel = RoutePlannerViewModel()
        viewModel.waypoints = [
            waypoint("Home", lat: 33.4735, lon: -82.0105),
            waypoint("Overlook", lat: 35.05, lon: -83.19),
        ]
        let date = Date(timeIntervalSince1970: 1_000_000)
        let url = try XCTUnwrap(viewModel.makeGPXFileURL(date: date))
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(url.lastPathComponent, GPXCodec.suggestedFilename(date: date))
        let xml = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(xml.hasPrefix("<?xml"))
        XCTAssertTrue(xml.contains("</gpx>"))
        XCTAssertTrue(xml.contains("<wpt lat=\"33.4735\" lon=\"-82.0105\">"))
        XCTAssertTrue(xml.contains("<name>Home</name>"))
        XCTAssertTrue(xml.contains("<name>Overlook</name>"))
        XCTAssertFalse(xml.contains("<trk>"), "no calculated polyline means waypoints-only")
        let decoded = try GPXCodec.decode(Data(contentsOf: url))
        XCTAssertEqual(decoded.waypoints.map(\.name), ["Home", "Overlook"])
    }

    func testMakeGPXFileOmitsRoadPickVia() throws {
        let viewModel = RoutePlannerViewModel()
        viewModel.roadPickEnabledOverride = true
        viewModel.waypoints = [
            waypoint("Home", lat: 33.4735, lon: -82.0105),
            Waypoint(
                name: "US-129",
                coordinate: CLLocationCoordinate2D(latitude: 34.5, longitude: -83.0),
                isRoadPickVia: true
            ),
            waypoint("Overlook", lat: 35.05, lon: -83.19),
        ]
        let url = try XCTUnwrap(viewModel.makeGPXFileURL(date: Date(timeIntervalSince1970: 2_000_000)))
        defer { try? FileManager.default.removeItem(at: url) }
        let xml = try String(contentsOf: url, encoding: .utf8)
        XCTAssertFalse(xml.contains("US-129"))
        XCTAssertTrue(xml.contains("<name>Home</name>"))
        XCTAssertTrue(xml.contains("<name>Overlook</name>"))
    }
}
