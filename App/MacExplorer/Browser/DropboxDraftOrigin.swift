import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

/// The editor keeps its ordinary local draft and can explicitly replace the
/// checked Dropbox revision while that originating connection is still open.
@MainActor final class DropboxDraftOrigin {
    private weak var tab: DropboxTabController?
    private let folder: DropboxFolderLocation
    private let original: DropboxItem
    private let comparisonID = UUID()
    private var origin: DropboxTextEditOrigin?
    private var rememberedConfirmation: (visit: DropboxTabController.DraftSaveVisit, window: ObjectIdentifier)?
    let offersSave: Bool

    init(tab: DropboxTabController, folder: DropboxFolderLocation, original: DropboxItem, origin: DropboxTextEditOrigin?) {
        self.tab = tab
        self.folder = folder
        self.original = original
        self.origin = origin
        offersSave = origin != nil
    }

    var isAvailable: Bool { origin.map { tab?.canSaveDraft($0) == true } ?? false }
    func retire() {
        origin = nil
        rememberedConfirmation = nil
    }

    func originalComparison() -> EditorDraftOriginal {
        let unavailable = "Open the original folder in the connected Dropbox tab, refresh it and try again."
        return .init(reference: .connectedOriginal(comparisonID), name: original.name, unavailable: unavailable,
            isAvailable: { [self] in tab?.draftOriginalReader(original, in: folder) != nil },
            read: { [self] in
                guard let read = tab?.draftOriginalReader(original, in: folder) else {
                    throw EditorComparisonLoadFailure.unavailable(unavailable)
                }
                return try await read()
            })
    }

    func save(_ contents: TextDocumentValue, from window: NSWindow, whileCurrent current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> String? {
        let remembered = rememberedConfirmation
        rememberedConfirmation = nil
        guard let tab, let origin, let visit = tab.draftSaveVisit, tab.canSaveDraft(origin), current(), tab.canReviewDraft(in: window) else {
            throw DropboxFailure.changed
        }
        guard contents.encoded.count <= DropboxSession.maximumDraftTextBytes else { throw DropboxFailure.draftTooLarge }
        let windowID = ObjectIdentifier(window)
        let skipsConfirmation = remembered?.visit == visit && remembered?.window == windowID
        let rememberNext: Bool
        if skipsConfirmation {
            rememberNext = true
        } else {
            guard let choice = try await confirmSave(origin, from: window, tab: tab) else { return nil }
            rememberNext = choice
        }
        try Task.checkCancellation()
        guard current(), tab.draftSaveVisit == visit else { throw DropboxFailure.changed }
        switch try await tab.saveDraft(contents, to: origin, from: window, whileCurrent: current) {
        case .unchanged:
            if skipsConfirmation, current(), tab.draftSaveVisit == visit, tab.canSaveDraft(origin) {
                rememberedConfirmation = remembered
            }
            return "The Dropbox file already matches this draft."
        case .saved(let updated, let retained):
            self.origin = retained ? nil : updated
            if rememberNext, !retained, current(), tab.draftSaveVisit == visit, tab.canSaveDraft(updated) {
                rememberedConfirmation = (visit, windowID)
            }
            return retained ? "Saved the captured text to Dropbox. A local record remains in Dropbox Activity."
                : "Saved the captured text to Dropbox. Save keeps your local draft up to date."
        case .conflict:
            self.origin = nil
            return "Dropbox refused the save because the file changed. Your local draft is still here."
        case .needsReview:
            self.origin = nil
            return "Dropbox could not confirm the save. Check Dropbox Activity. Your local draft is still here."
        case .stoppedWithLocalRecord:
            self.origin = nil
            return "The Dropbox save stopped. Check the local record in Dropbox Activity. Your draft is still here."
        }
    }

    private func confirmSave(_ origin: DropboxTextEditOrigin, from window: NSWindow, tab: DropboxTabController) async throws -> Bool? {
        let alert = NSAlert()
        alert.messageText = "Save changes to Dropbox?"
        let destination = if !folder.isRoot { "“\(folder.name)” in Dropbox" }
            else if tab.page?.reconnectIdentity.access == .personalDropbox { "your Personal Dropbox" }
            else { "the Dropbox App Folder" }
        alert.informativeText = "Update “\(origin.name)” in \(destination). Dropbox will refuse the save if this revision changed. Your local draft stays available."
        alert.addButton(withTitle: "Save Changes")
        let cancel = alert.addButton(withTitle: "Cancel")
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Skip this confirmation for this draft"
        alert.suppressionButton?.state = .off
        alert.window.initialFirstResponder = cancel
        let response = await withTaskCancellationHandler {
            await alert.beginSheetModal(for: window)
        } onCancel: {
            Task { @MainActor [weak alert, weak window] in
                guard let alert, let window, alert.window.sheetParent === window else { return }
                window.endSheet(alert.window, returnCode: .cancel)
            }
        }
        try Task.checkCancellation()
        guard response == .alertFirstButtonReturn else { return nil }
        return alert.suppressionButton?.state == .on
    }
}
