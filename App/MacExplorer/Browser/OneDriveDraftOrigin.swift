import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

/// A local editor draft can reread its original and may publish a new copy.
@MainActor final class OneDriveDraftOrigin {
    private weak var tab: OneDriveTabController?
    private let folder: OneDriveFolderLocation
    private let original: OneDriveItem
    private let comparisonID = UUID()
    private var replacementRetired = false

    let offersPublishing: Bool

    init(tab: OneDriveTabController, folder: OneDriveFolderLocation, original: OneDriveItem, offersPublishing: Bool) {
        self.tab = tab
        self.folder = folder
        self.original = original
        self.offersPublishing = offersPublishing
    }

    var folderName: String { folder.name }
    var isAvailable: Bool { offersPublishing && tab?.canPublishDraft(in: folder) == true }

    private var canReplaceOriginal: Bool {
        !replacementRetired && tab?.canReplaceDraft(original, in: folder) == true
    }

    var editorDraft: EditorConnectedDraft {
        let publication: EditorConnectedDraft.Publication? = if offersPublishing {
            .init(provider: .oneDrive, folderName: folderName, isAvailable: { [self] in isAvailable },
                publish: { [self] contents, window, suffix, current in
                    try await publish(contents, from: window, suggestedExtension: suffix, whileCurrent: current)
                })
        } else { nil }
        let replacement: EditorConnectedDraft.OriginalSave? = if canReplaceOriginal {
            .init(title: "Replace OneDrive File…", isAvailable: { [self] in
                canReplaceOriginal
            }, save: { [self] contents, window, current in
                try await replace(contents, from: window, confirming: current)
            })
        } else { nil }
        return .init(providerName: "OneDrive", original: originalComparison(), publication: publication, originalSave: replacement)
    }

    func originalComparison() -> EditorDraftOriginal {
        let unavailable = "Open the original folder in the connected OneDrive tab, refresh it and try again."
        return .init(reference: .connectedOriginal(comparisonID), name: original.name, unavailable: unavailable,
            isAvailable: { [self] in tab?.draftOriginalReader(original, in: folder) != nil },
            read: { [self] in
                guard let read = tab?.draftOriginalReader(original, in: folder) else {
                    throw EditorComparisonLoadFailure.unavailable(unavailable)
                }
                return try await read()
            })
    }

    func publish(_ contents: TextDocumentValue, from window: NSWindow, suggestedExtension: String? = nil,
                         whileCurrent current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> String? {
        guard let tab, isAvailable, window.isKeyWindow, window.attachedSheet == nil else {
            throw OneDriveFailure.changed
        }
        guard contents.encoded.count <= OneDriveSession.maximumTextBytes else { throw OneDriveFailure.invalidDraft }
        let file = original.name as NSString
        let ext = file.pathExtension.isEmpty ? suggestedExtension ?? "" : file.pathExtension
        let suggested = file.deletingPathExtension + " Copy" + (ext.isEmpty ? "" : "." + ext)
        let initial = OneDriveSession.acceptsName(suggested) ? suggested : "Draft Copy.txt"
        let name = await NativeTextInputSheet(title: "Publish New OneDrive Copy", confirmTitle: "Publish Copy",
            message: "Create a new file in “\(folderName)” from the current editor text. Your draft stays on this Mac.",
            initial: initial, fieldLabel: "File name") {
                OneDriveSession.acceptsName($0) ? nil : "Enter a valid OneDrive file name."
            }.choose(in: window)
        guard let name else { return nil }
        let outcome = try await tab.publishDraft(contents, named: name, in: folder) { [weak window] in
            current() && window?.isKeyWindow == true && window?.attachedSheet == nil && !Task.isCancelled
        }
        return switch outcome {
        case .created: "Published a new OneDrive copy. Your editor stays on the local draft."
        case .createdWithLocalRecord: "Published a new OneDrive copy. A local record remains in OneDrive Activity."
        case .nameInUse: OneDriveFailure.nameInUse.userMessage
        case .needsReview, .stoppedWithLocalRecord: "Check OneDrive Activity before publishing that name again. Your draft is still here."
        }
    }

    private func replace(_ contents: TextDocumentValue, from window: NSWindow,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard let tab, canReplaceOriginal, current(), tab.canPresentDraftReplacement(in: window) else {
            throw OneDriveFailure.changed
        }
        guard (1...OneDriveSession.maximumTextBytes).contains(contents.encoded.count) else { throw OneDriveFailure.invalidDraft }
        guard let temporary = tab.draftReplacementCopyName(for: original, in: folder) else { throw OneDriveFailure.nameInUse }
        let alert = NSAlert()
        alert.messageText = "Replace “\(original.name)” in OneDrive?"
        alert.informativeText = "Traverse verifies the edited text in “\(temporary)”, moves the previous file to the OneDrive Recycle Bin, and creates a new file at the original name. The separate edited copy and your local draft stay available. The new file starts its own OneDrive version history."
        alert.addButton(withTitle: "Replace File")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = alert.buttons.last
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
        guard canReplaceOriginal, current(), tab.canPresentDraftReplacement(in: window) else {
            throw OneDriveFailure.changed
        }
        let outcome = try await tab.replaceDraft(contents, original: original, temporaryName: temporary, in: folder) {
            [weak tab, weak window] in
            guard let tab, let window else { return false }
            return current() && tab.canPresentDraftReplacement(in: window)
        }
        // A submitted publication retires this editor's original selection.
        if outcome != .unchanged { replacementRetired = true }
        switch outcome {
        case .unchanged: return "Your draft already matches the OneDrive file."
        case .published: return "Published the edited text at the original name. The previous file is in the OneDrive Recycle Bin."
        case .publishedWithLocalRecord: return "Published at the original name. The previous file is in the Recycle Bin. A local record remains in OneDrive Activity."
        case .verifiedDraftLeft: return "The verified edited copy remains in OneDrive. Replacement stopped before Traverse requested the Recycle Bin move."
        case .editedCopyUnavailable: return "The edited copy couldn’t be checked. Replacement stopped before moving the original. Your local draft is still here."
        case .draftCopyUnconfirmed: return "Check the edited copy in OneDrive Activity. Your local draft is still here."
        case .needsReview: return "Check OneDrive Activity for the edited copy and original name. Your local draft is still here."
        }
    }
}
