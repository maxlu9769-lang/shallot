import UIKit
import UniformTypeIdentifiers

/// The system file picker. SwiftUI's `.fileImporter` sometimes did not call back on a real
/// iPad after "Open"; this one hands over a copy in the app's own folder.
final class DocumentPickerCoordinator: NSObject, UIDocumentPickerDelegate {
    static let shared = DocumentPickerCoordinator()
    private var onPick: (([URL]) -> Void)?
    private var onCancel: (() -> Void)?

    func present(allowsMultiple: Bool = true,
                 onPick: @escaping ([URL]) -> Void,
                 onCancel: (() -> Void)? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let top = Self.topViewController() else { return }
            self.onPick = onPick
            self.onCancel = onCancel
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [UTType.item], asCopy: true)
            picker.allowsMultipleSelection = allowsMultiple
            picker.delegate = self
            top.present(picker, animated: true)
        }
    }

    /// Lets the user choose a folder in the Files app and puts a copy there.
    func export(_ url: URL) { export([url]) }

    func export(_ urls: [URL]) {
        guard let top = Self.topViewController() else { return }
        onPick = nil
        onCancel = nil
        top.present(UIDocumentPickerViewController(forExporting: urls, asCopy: true), animated: true)
    }

    static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap { $0.windows }
        let window = windows.first(where: { $0.isKeyWindow }) ?? windows.first
        var top = window?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        let handler = onPick
        onPick = nil
        onCancel = nil
        handler?(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        let handler = onCancel
        onPick = nil
        onCancel = nil
        handler?()
    }
}
