import AppKit
@_spi(ApplicationOwnership) import CloudStorage
import FileOperations
@_spi(ApplicationOwnership) import LocalStorage

@MainActor final class S3DraftOrigin {
    private weak var tab: S3BucketTabController?
    private var draft: S3EditorDraft
    private let provider: EditorConnectedDraftProvider?
    private let folderName: String
    private let target: String
    private let providerName: String
    private let activityName: String
    private let offersOriginalSave: Bool
    private let offersAWSOriginalSave: Bool
    private let reference = UUID()
    private var originalSaveRetired = false

    init(tab: S3BucketTabController, draft: S3EditorDraft, page: S3BucketPage,
         offersPublishing: Bool, offersOriginalSave: Bool = false, offersAWSOriginalSave: Bool = false) {
        self.tab = tab
        self.draft = draft
        providerName = page.service.name
        activityName = page.service == .scaleway ? "Scaleway Upload Activity" : "S3 Activity"
        self.offersOriginalSave = offersOriginalSave
        self.offersAWSOriginalSave = offersAWSOriginalSave
        folderName = page.folder.name
        target = page.prefix.isEmpty ? page.folder.bucketName : page.folder.bucketName + "/" + page.prefix
        provider = switch (offersPublishing, page.service) {
        case (true, .amazon): .s3
        case (true, .cloudflare): .cloudflare
        case (true, .scaleway): .scaleway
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
                publish: { [self] contents, window, suffix, current in
                    try await publish(contents, in: window, suggestedExtension: suffix, whileCurrent: current)
                })
        } else { nil }
        let originalSave: EditorConnectedDraft.OriginalSave? = if offersAWSOriginalSave {
            .init(title: "Save New Version in Amazon S3…", isAvailable: { [self] in
                !originalSaveRetired && tab?.canSaveAWSDraft(draft) == true
            }, save: { [self] contents, window, current in
                guard let tab, !originalSaveRetired else { throw S3AWSOriginalTextSaveFailure.changed }
                guard let result = try await tab.saveAWSDraft(contents, of: draft, in: window, confirming: current)
                else { return nil }
                if let rebound = result.rebound { draft = rebound }
                originalSaveRetired = result.needsFreshDraft
                return result.message
            })
        } else if offersOriginalSave {
            .init(title: "Save Changes to Cloudflare R2…", isAvailable: { [self] in
                !originalSaveRetired && tab?.canSaveR2Draft(draft) == true
            },
                  save: { [self] contents, window, current in
                guard let tab, !originalSaveRetired else { throw R2OriginalTextSaveFailure.changed }
                guard let result = try await tab.saveR2Draft(contents, of: draft, in: window, confirming: current)
                else { return nil }
                if let rebound = result.rebound { draft = rebound }
                originalSaveRetired = result.needsFreshDraft
                return result.message
            })
        } else { nil }
        return .init(providerName: providerName, original: original, publication: publication, originalSave: originalSave)
    }

    private func publish(_ contents: TextDocumentValue, in window: NSWindow, suggestedExtension: String?,
                         whileCurrent current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> String? {
        guard let tab, tab.canPublishDraft(draft), window.isKeyWindow, window.attachedSheet == nil else { throw S3Failure.changed }
        guard contents.encoded.count <= S3BucketSession.maximumTextBytes else { throw S3Failure.invalidDraft }
        let file = draft.name as NSString
        let ext = file.pathExtension.isEmpty ? suggestedExtension ?? "" : file.pathExtension
        let suggested = file.deletingPathExtension + " Copy" + (ext.isEmpty ? "" : "." + ext)
        let initial = S3BucketSession.acceptsDraftName(suggested, differingFrom: draft.name) ? suggested : "Draft Copy.txt"
        let originalName = draft.name
        let sheet = NativeTextInputSheet(title: "Publish New \(providerName) Object", confirmTitle: "Publish Copy",
            message: "Create a new object in “\(target)” from the current editor text. The object uses the bucket’s access rules.",
            initial: initial, fieldLabel: "Object name") {
                S3BucketSession.acceptsDraftName($0, differingFrom: originalName) ? nil : "Enter a different, valid object name."
            }
        guard let name = await sheet.choose(in: window), current() else { return nil }
        if sheet.isReturningKeyFocus { window.makeKeyAndOrderFront(nil) }
        let result = try await tab.publishDraft(contents, named: name, of: draft) { [weak window] in
            current() && window?.isKeyWindow == true && window?.attachedSheet == nil && !Task.isCancelled
        }
        return switch result {
        case .created: "Published “\(name)” to \(providerName). Keep editing your local draft here."
        case .createdWithLocalRecord: "Published “\(name)” to \(providerName). A record remains in \(activityName)."
        case .nameInUse: S3Failure.nameInUse.userMessage
        case .needsReview, .stoppedWithLocalRecord: "Check \(activityName) before publishing that name again. Your draft is still here."
        }
    }
}

extension R2OriginalTextSaveFailure {
    var userMessage: String {
        switch self {
        case .unavailable: "Choose an R2 connection with permission to edit existing text files."
        case .unsupportedMetadata: "Traverse can’t safely preserve this R2 object’s current metadata."
        case .changed: "The R2 object or connection changed. Reopen a local draft from the current object."
        case .unchanged: "The editor text already matches the original R2 object."
        case .backupUnavailable: "Traverse couldn’t verify the private R2 backup. Check R2 Original Save Activity."
        case .backupCapacity: "R2 Original Save Activity has reached its local backup limit. Save or clear an earlier backup before trying again."
        case .awaitingReview: "A local backup already exists for this object. Review it in R2 Original Save Activity."
        }
    }
}
