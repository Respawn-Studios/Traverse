import AppKit
import ExplorerCore

/// Review selected local files before sending them to a connected location.
@MainActor enum FileUploadGroupReview {
    enum Destination: Equatable { case server, iCloud, cloud, objectStorage, seafile, pCloud }

    static func choose(names: [String], bytes: UInt64, destination: String, in window: NSWindow?,
                       kind: Destination = .server) async -> Bool {
        guard let window, !names.isEmpty, !Task.isCancelled, window.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = switch kind {
        case .iCloud: "Copy \(names.count) Files to iCloud?"
        case .cloud, .objectStorage, .seafile, .pCloud: "Upload \(names.count) Files?"
        case .server: "Upload \(names.count) \(names.count == 1 ? "item" : "items")?"
        }
        let shown = names.prefix(8).map { "• " + $0 }.joined(separator: "\n")
        let rest = names.count > 8 ? "\n…and \(names.count - 8) more." : ""
        let detail = switch kind {
        case .iCloud: "Each copy needs an unused name. macOS manages sync."
        case .cloud: "Each copy needs an unused name. Anyone with access to the folder may see the uploads."
        case .objectStorage: "Each upload needs an unused key and uses the bucket’s access rules."
        case .seafile: "Anyone with access to the library may see the uploads. If a name becomes occupied, Seafile may number the copy. Traverse will stop and show that upload in Activity."
        case .pCloud: "Each file needs an unused name. If pCloud assigns a different name during upload, Traverse shows it and stops the remaining uploads."
        case .server: "Existing names are kept. Your local originals stay here."
        }
        alert.informativeText = "To \(destination)\n\n\(shown)\(rest)\n\n\(FileSizeText.string(Int64(bytes))) · \(detail)"
        alert.addButton(withTitle: kind == .iCloud ? "Create Copies" : "Upload"); alert.addButton(withTitle: "Cancel")
        return await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
        } onCancel: {
            Task { @MainActor in
                if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .alertSecondButtonReturn) }
            }
        }
    }
}
