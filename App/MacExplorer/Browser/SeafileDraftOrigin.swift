import AppKit
import ExplorerCore
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

/// The draft offers the exact checked Seafile revision for comparison. A
/// separate publication can create one additional file in a writable library.
@MainActor final class SeafileDraftOrigin {
    private weak var tab: SeafileTabController?
    private let original: SeafileItem
    private let folder: SeafileLocation
    private let earlier: SeafileEarlierDraft?
    private let offersPublishing: Bool
    private let reference = UUID()

    init(tab: SeafileTabController, folder: SeafileLocation, original: SeafileItem, earlier: SeafileEarlierDraft? = nil,
         offersPublishing: Bool) {
        self.tab = tab
        self.folder = folder
        self.original = original
        self.earlier = earlier
        self.offersPublishing = offersPublishing
    }

    private var canPublish: Bool { offersPublishing && tab?.canPublishDraft(original, in: folder) == true }

    var editorDraft: EditorConnectedDraft {
        let unavailable = "Open the original Seafile folder and refresh it. A different revision can be opened separately."
        let originalSource = EditorDraftOriginal(reference: .connectedOriginal(reference), name: original.name,
            unavailable: unavailable, isAvailable: { [self] in tab?.draftOriginalReader(original, in: folder) != nil },
            read: { [self] in
                guard let read = tab?.draftOriginalReader(original, in: folder) else {
                    throw EditorComparisonLoadFailure.unavailable(unavailable)
                }
                return try await read()
            })
        let publication: EditorConnectedDraft.Publication? = if offersPublishing {
            .init(provider: .seafile, folderName: folder.name, isAvailable: { [self] in canPublish },
                publish: { [self] contents, window, suffix in try await publish(contents, from: window, suggestedExtension: suffix) })
        } else { nil }
        return .init(providerName: "Seafile", original: originalSource, publication: publication)
    }

    private func publish(_ contents: TextDocumentValue, from window: NSWindow, suggestedExtension: String?) async throws -> String? {
        guard let tab, canPublish, window.isKeyWindow, window.attachedSheet == nil else { throw SeafileFailure.changed }
        guard (1...SeafileSession.maximumTextBytes).contains(contents.encoded.count) else { throw SeafileFailure.invalidDraft }
        let file = original.name as NSString
        let ext = file.pathExtension.isEmpty ? suggestedExtension ?? "" : file.pathExtension
        let suggested = file.deletingPathExtension + " Copy" + (ext.isEmpty ? "" : "." + ext)
        let initial = SeafileSession.acceptsDraftName(suggested, differingFrom: original.name) ? suggested : "Draft Copy.txt"
        let originalName = original.name
        let name = await NativeTextInputSheet(title: "Publish New Seafile Copy", confirmTitle: "Publish Copy",
            message: "Create a new file in “\(folder.name)” from the current editor text. A late name collision may use a numbered name. Your draft stays on this Mac.",
            initial: initial, fieldLabel: "File name") {
                SeafileSession.acceptsDraftName($0, differingFrom: originalName) ? nil : "Enter a different, valid Seafile file name."
            }.choose(in: window)
        guard let name else { return nil }
        let outcome = try await tab.publishDraft(contents, named: name, of: original, in: folder, earlier: earlier) { [weak window] in
            window?.isKeyWindow == true && window?.attachedSheet == nil && !Task.isCancelled
        }
        return switch outcome {
        case .created(let name, false): "Published “\(name)” to Seafile. Your editor stays on the local draft."
        case .created(let name, true): "Published “\(name)” to Seafile. A record remains in Seafile Activity."
        case .needsReview, .stoppedWithLocalRecord: "Check Seafile Activity before publishing that name again. Your draft is still here."
        }
    }
}
