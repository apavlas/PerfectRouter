import MapKit
import SwiftUI
import UIKit

/// The hold that picks a road. One finger, 0.5 s, up to 10 pt of drift.
enum MapRoadPickHold {
    static let seconds: TimeInterval = 0.5
    /// A gloved thumb on a stopped bike is not steady. Past this the hold is
    /// a pan and the recognizer fails, so the pan owns the touch.
    static let driftPoints: CGFloat = 10
}

/// A long-press recognizer on the map's own `MKMapView`.
///
/// SwiftUI's `.gesture` on a `Map` never wins: MapKit's pan, zoom and tap
/// recognizers sit on the same view and take the touch first, so a
/// `LongPressGesture` sequenced before a `DragGesture` does not complete.
/// That sequence also reports only when the finger lifts. A UIKit recognizer
/// added to the map view itself runs alongside the map's recognizers, fires
/// the moment the hold is reached, and reads the press point from the map
/// view in its own coordinates.
struct MapRoadPickPress: UIViewRepresentable {
    var onHold: @MainActor (CLLocationCoordinate2D) -> Void

    func makeUIView(context: Context) -> MapRoadPickPressProbe {
        let view = MapRoadPickPressProbe()
        view.onHold = onHold
        return view
    }

    func updateUIView(_ uiView: MapRoadPickPressProbe, context: Context) {
        uiView.onHold = onHold
    }
}

@MainActor
final class MapRoadPickPressProbe: UIView, UIGestureRecognizerDelegate {
    var onHold: (@MainActor (CLLocationCoordinate2D) -> Void)?

    private let recognizer = UILongPressGestureRecognizer()
    private let haptic = UIImpactFeedbackGenerator(style: .medium)
    private var attachTask: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        configure()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        configure()
    }

    private func configure() {
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isAccessibilityElement = false
        recognizer.minimumPressDuration = MapRoadPickHold.seconds
        recognizer.allowableMovement = MapRoadPickHold.driftPoints
        recognizer.numberOfTouchesRequired = 1
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delegate = self
        recognizer.addTarget(self, action: #selector(held(_:)))
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        attachTask?.cancel()
        guard window != nil else {
            recognizer.view?.removeGestureRecognizer(recognizer)
            return
        }
        attachTask = Task { @MainActor [weak self] in
            // The map view can be built a pass after this probe.
            for _ in 0..<40 {
                guard let self, !Task.isCancelled, self.window != nil else { return }
                if self.attach() { return }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Adds the recognizer to the `MKMapView` that backs the SwiftUI map.
    /// Returns `false` until that view is in the hierarchy.
    private func attach() -> Bool {
        guard let map = findMap() else { return false }
        if recognizer.view !== map {
            recognizer.view?.removeGestureRecognizer(recognizer)
            map.addGestureRecognizer(recognizer)
        }
        return true
    }

    private func findMap() -> MKMapView? {
        var current: UIView? = self
        var hops = 0
        while let candidate = current, hops < 12 {
            if let map = Self.mapView(in: candidate, depth: 0) { return map }
            current = candidate.superview
            hops += 1
        }
        return nil
    }

    private static func mapView(in view: UIView, depth: Int) -> MKMapView? {
        if depth > 8 { return nil }
        if let map = view as? MKMapView { return map }
        for subview in view.subviews {
            if let map = mapView(in: subview, depth: depth + 1) { return map }
        }
        return nil
    }

    @objc private func held(_ press: UILongPressGestureRecognizer) {
        // `.began` is the moment the hold is reached, with the finger still down.
        guard press.state == .began, press.numberOfTouches == 1,
              let map = press.view as? MKMapView else { return }
        let coordinate = map.convert(press.location(in: map), toCoordinateFrom: map)
        guard coordinate.isValidLocation else { return }
        haptic.impactOccurred()
        onHold?(coordinate)
    }

    // MARK: - UIGestureRecognizerDelegate

    /// Runs alongside the map's pan, zoom and tap recognizers. They keep
    /// their touches; this one only fails if the finger moves too far.
    nonisolated func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }

    /// A pin is a control, not road. Holding one is not a pick. Also warms
    /// the haptic engine so the tap lands on the hold, not after it.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        var view = touch.view
        while let current = view {
            if current is MKAnnotationView { return false }
            view = current.superview
        }
        haptic.prepare()
        return true
    }
}
