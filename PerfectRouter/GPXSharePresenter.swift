import UIKit
import UniformTypeIdentifiers

/// A `.gpx` file for the system share sheet.
///
/// `ShareLink` takes a `URL`, and `URL`'s `Transferable` conformance exports
/// the path as text. AirDrop and Mail then send `file://…` instead of the
/// GPX document. `UIActivityViewController` treats a file URL from this
/// source as the attachment, and keeps the `PerfectRouter-….gpx` name.
final class GPXFileActivityItem: NSObject, UIActivityItemSource {
    let fileURL: URL

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    /// UTI advertised to the share sheet. A declared `.gpx` type when the
    /// system has one, otherwise XML, which is what GPX 1.1 is.
    static var typeIdentifier: String {
        if let gpx = UTType(filenameExtension: "gpx") {
            return gpx.identifier
        }
        return UTType.xml.identifier
    }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        fileURL
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
        fileURL
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?
    ) -> String {
        Self.typeIdentifier
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        subjectForActivityType activityType: UIActivity.ActivityType?
    ) -> String {
        fileURL.deletingPathExtension().lastPathComponent
    }
}

/// Presents `UIActivityViewController` on the frontmost view controller.
///
/// On a 13-inch iPad the planning sheet, with Share Ride on top of it, can
/// live in a window that is not the key window. The share sheet is presented
/// from the deepest sheet in any visible window.
enum GPXSharePresenter {
    /// One on-screen controller that could host the share sheet.
    struct PresentationTarget {
        var controller: UIViewController
        /// How many sheets are stacked on this window's root. Share Ride on
        /// top of Plan Ride is deeper than the map window.
        var depth: Int
        var isKeyWindow: Bool
    }

    /// The sheet the rider is looking at. A deeper stack wins. Equal depth
    /// stays on the key window, which is the only window on iPhone.
    static func preferredTarget(_ targets: [PresentationTarget]) -> PresentationTarget? {
        targets.max { lhs, rhs in
            if lhs.depth != rhs.depth { return lhs.depth < rhs.depth }
            if lhs.isKeyWindow != rhs.isKeyWindow { return rhs.isKeyWindow }
            return false
        }
    }

    /// Root plus every sheet presented on it, skipping one that is already
    /// going away.
    static func deepestPresented(from root: UIViewController) -> (controller: UIViewController, depth: Int) {
        var top = root
        var depth = 0
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
            depth += 1
        }
        return (top, depth)
    }

    @MainActor
    static func present(fileURL: URL) {
        let item = GPXFileActivityItem(fileURL: fileURL)
        let sheet = UIActivityViewController(activityItems: [item], applicationActivities: nil)
        guard let presenter = topViewController() else { return }
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = presenter.view
            let bounds = presenter.view.bounds
            popover.sourceRect = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        presenter.present(sheet, animated: true)
    }

    @MainActor
    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.filter { $0.activationState == .foregroundActive }
        let scenesToSearch = active.isEmpty ? scenes : active
        var targets: [PresentationTarget] = []
        for scene in scenesToSearch {
            for window in scene.windows where !window.isHidden && window.windowLevel == .normal {
                guard let root = window.rootViewController else { continue }
                let (controller, depth) = deepestPresented(from: root)
                targets.append(PresentationTarget(
                    controller: controller,
                    depth: depth,
                    isKeyWindow: window.isKeyWindow
                ))
            }
        }
        return preferredTarget(targets)?.controller
    }
}
