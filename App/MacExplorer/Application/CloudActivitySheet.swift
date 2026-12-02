import AppKit

@MainActor enum CloudActivitySheet {
    enum Action { case check, clear }

    static func choose(title: String, names: [String],
                       message: String = "Check what currently uses the name on the server, or clear its local record.",
                       checkTitle: String = "Check Name", in window: NSWindow) async -> (index: Int, action: Action)? {
        guard !names.isEmpty, !Task.isCancelled else { return nil }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: checkTitle)
        alert.addButton(withTitle: "Clear Local Record")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        let choices = NSPopUpButton(frame: .init(x: 0, y: 0, width: 320, height: 26))
        for name in names { choices.addItem(withTitle: name) }
        alert.accessoryView = choices
        let result = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor in
                if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
            }
        }
        let index = choices.indexOfSelectedItem
        guard !Task.isCancelled, names.indices.contains(index) else { return nil }
        switch result {
        case .alertFirstButtonReturn: return (index, .check)
        case .alertSecondButtonReturn: return (index, .clear)
        default: return nil
        }
    }
}
