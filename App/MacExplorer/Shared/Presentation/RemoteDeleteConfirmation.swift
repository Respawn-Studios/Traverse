import AppKit

@MainActor enum RemoteDeleteConfirmation {
    static func confirm(name: String, destination: String, emptyFolder: Bool = false, in window: NSWindow) async -> Bool {
        let alert = NSAlert(); alert.alertStyle = .warning
        alert.messageText = "Delete “\(name)” permanently?"
        let explanation = emptyFolder
            ? "This folder can be deleted only if it is empty. It will not go to Trash, and Traverse cannot Undo this deletion."
            : "This server file will not go to Trash. Traverse cannot Undo this deletion."
        alert.informativeText = "\(destination)\n\n\(explanation)"
        let delete = alert.addButton(withTitle: "Delete Permanently")
        delete.hasDestructiveAction = true
        delete.keyEquivalent = ""
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.initialFirstResponder = cancel
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }
}
