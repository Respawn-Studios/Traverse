import AppKit
import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

/// A local editor draft can reread its original and may publish a new copy.
@MainActor final class OneDriveDraftOrigin {
    private weak var tab: OneDriveTabController?
    private let folder: OneDriveFolderLocation
    private let original: OneDriveItem
    private let comparisonID = UUID()

    let offersPublishing: Bool

    init(tab: OneDriveTabController, folder: OneDriveFolderLocation, original: OneDriveItem, offersPublishing: Bool) {
        self.tab = tab
        self.folder = folder
        self.original = original
        self.offersPublishing = offersPublishing
    }

    var folderName: String { folder.name }
    var isAvailable: Bool { offersPublishing && tab?.canPublishDraft(in: folder) == true }

    var editorDraft: EditorConnectedDraft {
        let publication: EditorConnectedDraft.Publication? = if offersPublishing {
            .init(provider: .oneDrive, folderName: folderName, isAvailable: { [self] in isAvailable },
                publish: { [self] contents, window, suffix in try await publish(contents, from: window, suggestedExtension: suffix) })
        } else { nil }
        return .init(providerName: "OneDrive", original: originalComparison(), publication: publication)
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

    func publish(_ contents: TextDocumentValue, from window: NSWindow, suggestedExtension: String? = nil) async throws -> String? {
        guard let tab, isAvailable, window.isKeyWindow, window.attachedSheet == nil else {
            throw OneDriveFailure.changed
        }
        guard (1...OneDriveSession.maximumTextBytes).contains(contents.encoded.count) else { throw OneDriveFailure.invalidDraft }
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
            window?.isKeyWindow == true && window?.attachedSheet == nil && !Task.isCancelled
        }
        return switch outcome {
        case .created: "Published a new OneDrive copy. Your editor stays on the local draft."
        case .createdWithLocalRecord: "Published a new OneDrive copy. A local record remains in OneDrive Activity."
        case .nameInUse: OneDriveFailure.nameInUse.userMessage
        case .needsReview, .stoppedWithLocalRecord: "Check OneDrive Activity before publishing that name again. Your draft is still here."
        }
    }
}
