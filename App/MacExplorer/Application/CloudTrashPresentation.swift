import AppKit
@_spi(ApplicationOwnership) import CloudStorage
@_spi(ApplicationOwnership) import LocalStorage

@MainActor enum CloudTrashPresentation {
    static func confirm(file: String, destination: String, includesContents: Bool = false,
                        from browser: BrowserViewController, in window: NSWindow) async -> Bool {
        guard !Task.isCancelled, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification, let confirm = browser.operationTrashPrompt { return await confirm(1) }
        #endif
        let alert = NSAlert()
        alert.messageText = "Move “\(file)” to \(destination)?"
        let detail = includesContents ? "This moves the folder and all its contents." : "The file leaves this folder."
        alert.informativeText = detail + " The provider sets how long it stays available for recovery."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Move")
        alert.buttons.last?.hasDestructiveAction = true
        return await confirm(alert, in: window)
    }

    static func confirmRestore(file: String, to destination: String, from browser: BrowserViewController,
                               in window: NSWindow) async -> Bool {
        guard !Task.isCancelled, window.attachedSheet == nil else { return false }
        #if DEBUG
        if browser.isControlledVerification, let confirm = browser.operationTrashPrompt { return await confirm(1) }
        #endif
        let alert = NSAlert()
        alert.messageText = "Restore “\(file)”?"
        alert.informativeText = "ownCloud will return the file to \(destination). If another item uses that name, the file stays in Trash."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Restore File")
        return await confirm(alert, in: window)
    }

    private static func confirm(_ alert: NSAlert, in window: NSWindow) async -> Bool {
        return await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window) == .alertSecondButtonReturn && !Task.isCancelled
        } onCancel: {
            Task { @MainActor in
                if window.attachedSheet === alert.window { window.endSheet(alert.window, returnCode: .cancel) }
            }
        }
    }

    static func message(_ outcome: CloudFileTrashOutcome, destination: String, provider: String, refreshed: Bool, isFolder: Bool = false)
        -> (text: String, review: Bool) {
        switch outcome {
        case .moved(let record):
            let next = if record { " A local record remains in \(provider) Activity." }
                else { refreshed ? "" : " Refresh to update this folder." }
            return ("Moved to \(destination)." + next, record)
        case .changed: return ("The \(isFolder ? "folder" : "file") changed before the move. Refresh and select it again.", false)
        case .needsReview: return ("Check \(provider) Activity to verify the move to \(destination).", true)
        case .stoppedWithLocalRecord: return ("The move stopped. A local record remains in \(provider) Activity.", true)
        }
    }
}
