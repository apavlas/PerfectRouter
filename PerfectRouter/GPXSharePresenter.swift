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

/// Presents `UIActivityViewController` on the frontmost view controller,
/// including when Share Ride is already a sheet.
enum GPXSharePresenter {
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
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let window = scene?.windows.first { $0.isKeyWindow } ?? scene?.windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        return top
    }
}
