import AppKit
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class S3DraftOrigin {
    private weak var tab: S3BucketTabController?
    private let draft: S3EditorDraft
    private let provider: EditorConnectedDraftProvider?
    private let folderName: String
    private let target: String
    private let providerName: String
    private let reference = UUID()

    init(tab: S3BucketTabController, draft: S3EditorDraft, page: S3BucketPage, offersPublishing: Bool) {
        self.tab = tab
        self.draft = draft
        providerName = page.service.name
        folderName = page.folder.name
        target = page.prefix.isEmpty ? page.folder.bucketName : page.folder.bucketName + "/" + page.prefix
        provider = switch (offersPublishing, page.service) {
        case (true, .amazon): .s3
        case (true, .cloudflare): .cloudflare
        default: nil
        }
    }

    var editorDraft: EditorConnectedDraft {
        let unavailable = "Open the original S3 folder to compare this version."
        let original = EditorDraftOriginal(reference: .connectedOriginal(reference), name: draft.name,
            unavailable: unavailable, isAvailable: { [self] in tab?.draftOriginalReader(draft) != nil }, read: { [self] in
                guard let read = tab?.draftOriginalReader(draft) else { throw EditorComparisonLoadFailure.unavailable(unavailable) }
                return try await read()
            })
        let publication: EditorConnectedDraft.Publication? = if let provider {
            .init(provider: provider, folderName: folderName, isAvailable: { [self] in tab?.canPublishDraft(draft) == true },
                publish: { [self] contents, window, suffix in try await publish(contents, in: window, suggestedExtension: suffix) })
        } else { nil }
        return .init(providerName: providerName, original: original, publication: publication)
    }

    private func publish(_ contents: TextDocumentValue, in window: NSWindow, suggestedExtension: String?) async throws -> String? {
        guard let tab, tab.canPublishDraft(draft), window.isKeyWindow, window.attachedSheet == nil else { throw S3Failure.changed }
        guard (1...S3BucketSession.maximumTextBytes).contains(contents.encoded.count) else { throw S3Failure.invalidDraft }
        let file = draft.name as NSString
        let ext = file.pathExtension.isEmpty ? suggestedExtension ?? "" : file.pathExtension
        let suggested = file.deletingPathExtension + " Copy" + (ext.isEmpty ? "" : "." + ext)
        let initial = S3BucketSession.acceptsDraftName(suggested, differingFrom: draft.name) ? suggested : "Draft Copy.txt"
        let originalName = draft.name
        let name = await NativeTextInputSheet(title: "Publish New \(providerName) Object", confirmTitle: "Publish Copy",
            message: "Create a new object in “\(target)” from the current editor text. The object uses the bucket’s access rules.",
            initial: initial, fieldLabel: "Object name") {
                S3BucketSession.acceptsDraftName($0, differingFrom: originalName) ? nil : "Enter a different, valid object name."
            }.choose(in: window)
        guard let name else { return nil }
        let result = try await tab.publishDraft(contents, named: name, of: draft) { [weak window] in
            window?.isKeyWindow == true && window?.attachedSheet == nil && !Task.isCancelled
        }
        return switch result {
        case .created: "Published “\(name)” to \(providerName). Keep editing your local draft here."
        case .createdWithLocalRecord: "Published “\(name)” to \(providerName). A record remains in S3 Activity."
        case .nameInUse: S3Failure.nameInUse.userMessage
        case .needsReview, .stoppedWithLocalRecord: "Check S3 Activity before publishing that name again. Your draft is still here."
        }
    }
}
