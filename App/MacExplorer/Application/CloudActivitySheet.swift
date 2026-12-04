import AppKit

@MainActor enum CloudActivitySheet {
    enum Action { case check, clear }
    enum BackupAction { case check, clear, saveBackup }

    static func choose(title: String, names: [String],
                       message: String = "Check what currently uses the name on the server, or clear its local record.",
                       checkTitle: String = "Check Name", allowsClearing: Bool = true,
                       in window: NSWindow) async -> (index: Int, action: Action)? {
        guard let choice = await present(title: title, names: names, message: message, checkTitle: checkTitle,
                                         allowsClearing: allowsClearing, in: window)
        else { return nil }
        return switch choice.button {
        case .alertFirstButtonReturn: (choice.index, .check)
        case .alertSecondButtonReturn where allowsClearing: (choice.index, .clear)
        default: nil
        }
    }

    static func chooseWithBackup(title: String, names: [String], message: String, checkTitle: String, backupTitle: String,
                                 backupIndices: IndexSet? = nil,
                                 in window: NSWindow) async -> (index: Int, action: BackupAction)? {
        guard let choice = await present(title: title, names: names, message: message, checkTitle: checkTitle,
                                         backupTitle: backupTitle, backupIndices: backupIndices, in: window) else { return nil }
        return switch choice.button {
        case .alertFirstButtonReturn: (choice.index, .check)
        case .alertSecondButtonReturn: (choice.index, .clear)
        case .alertThirdButtonReturn where backupIndices?.contains(choice.index) != false: (choice.index, .saveBackup)
        default: nil
        }
    }

    private static func present(title: String, names: [String], message: String, checkTitle: String, backupTitle: String? = nil,
        backupIndices: IndexSet? = nil, allowsClearing: Bool = true, in window: NSWindow) async
        -> (index: Int, button: NSApplication.ModalResponse)? {
        guard !names.isEmpty, !Task.isCancelled else { return nil }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: checkTitle)
        if allowsClearing { alert.addButton(withTitle: "Clear Local Record") }
        let backup = backupTitle.map { alert.addButton(withTitle: $0) }
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        let choices = NSPopUpButton(frame: .init(x: 0, y: 0, width: 320, height: 26))
        for name in names { choices.addItem(withTitle: name) }
        let backupAvailability: BackupAvailability?
        if let backup, let backupIndices {
            let availability = BackupAvailability(button: backup, indices: backupIndices)
            choices.target = availability
            choices.action = #selector(BackupAvailability.update(_:))
            availability.update(choices)
            backupAvailability = availability
        } else { backupAvailability = nil }
        defer { withExtendedLifetime(backupAvailability) {} }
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
        return (index, result)
    }

    @MainActor private final class BackupAvailability: NSObject {
        let button: NSButton
        let indices: IndexSet

        init(button: NSButton, indices: IndexSet) {
            self.button = button
            self.indices = indices
        }

        @objc func update(_ choices: NSPopUpButton) {
            button.isEnabled = indices.contains(choices.indexOfSelectedItem)
        }
    }
}
