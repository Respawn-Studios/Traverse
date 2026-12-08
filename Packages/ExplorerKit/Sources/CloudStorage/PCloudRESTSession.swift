import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation
import ExplorerCore
@_spi(ArchiveProduction) import FileOperations
import Synchronization

@_spi(ApplicationOwnership)
public enum PCloudRESTRegion: Equatable, Sendable {
    case unitedStates, europe

    public init(locationID: UInt64, hostname: String) throws {
        switch (locationID, hostname) {
        case (1, "api.pcloud.com"): self = .unitedStates
        case (2, "eapi.pcloud.com"): self = .europe
        default: throw PCloudRESTFailure.invalidGrant
        }
    }

    fileprivate var host: String {
        switch self {
        case .unitedStates: "api.pcloud.com"
        case .europe: "eapi.pcloud.com"
        }
    }
}

@_spi(ApplicationOwnership)
public enum PCloudRESTFailure: Error, Equatable, Sendable {
    case invalidGrant, changed, closed, busy, accessDenied, unavailable, responseLimit, unexpectedReply
    case downloadStagingUnavailable, folderDownloadUnavailable
}

@_spi(ApplicationOwnership)
public struct PCloudRESTListedItem: Identifiable, Sendable, CustomReflectable {
    public let id: String
    public let name: String
    public let fileID: UInt64?
    public let folderID: UInt64?
    public let parentFolderID: UInt64?
    public let byteCount: UInt64?
    public let contentHash: UInt64?
    public let modified: String
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    fileprivate func matchesLocation(_ other: Self) -> Bool {
        id == other.id && fileID == other.fileID && folderID == other.folderID && parentFolderID == other.parentFolderID
            && name.utf8.elementsEqual(other.name.utf8)
    }

    fileprivate func matchesFile(_ other: Self) -> Bool {
        fileID != nil && matchesSnapshot(other)
    }

    fileprivate func matchesSnapshot(_ other: Self) -> Bool {
        matchesLocation(other) && byteCount == other.byteCount && contentHash == other.contentHash && modified == other.modified
    }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTAccountSummary: Sendable, CustomReflectable {
    public let email: String?
    public let usedStorage: UInt64?
    public let storageLimit: UInt64?
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFolderPage: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let location: PCloudFolderLocation
    public let folder: PCloudRESTListedItem
    public let items: [PCloudRESTListedItem]
    public let withheldItems: Int
    public let canOfferFolderCreation: Bool
    public let canOfferFileUpload: Bool
    public let canUploadLocalFiles: Bool
    public let canUploadLocalFolder: Bool
    public let canOfferFileTrash: Bool
    public let account: PCloudRESTAccountSummary?
    fileprivate let region: PCloudRESTRegion
    fileprivate let userID: UInt64
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public func canReadEditorDraft(_ itemID: String) -> Bool { editorDraftFile(itemID) != nil }

    public func canCopyFileToNextcloud(_ itemID: String) -> Bool { transferableFile(itemID) != nil }

    public func canDownloadLocalFile(_ itemID: String) -> Bool {
        downloadableFile(itemID, maximum: PCloudRESTSession.maximumSingleDownloadBytes) != nil
    }

    public func canDownloadLocalFolder(_ itemID: String) -> Bool { folderDownloadSource(itemID) != nil }

    fileprivate func folderDownloadSource(_ itemID: String) -> PCloudRESTListedItem? {
        guard let parent = folder.folderID, location.trail.last?.id == parent else { return nil }
        return items.first {
            $0.id == itemID && $0.folderID.map { $0 > 0 && $0 != parent } == true
                && $0.parentFolderID == parent && DownloadTreeManifest.localName(Data($0.name.utf8)) != nil
        }
    }

    fileprivate func transferableFile(_ itemID: String) -> PCloudRESTListedItem? {
        downloadableFile(itemID, maximum: PCloudRESTSession.maximumDownloadBytes)
    }

    fileprivate func downloadableFile(_ itemID: String, maximum: Int) -> PCloudRESTListedItem? {
        guard let parent = folder.folderID, location.trail.last?.id == parent else { return nil }
        return items.first {
            $0.id == itemID && $0.fileID != nil && $0.parentFolderID == parent
                && $0.byteCount.map { $0 <= UInt64(maximum) } == true
        }
    }

    public func canDuplicateFile(_ itemID: String) -> Bool { canOfferFileUpload && serverCopyFile(itemID) != nil }

    public func canMoveFileToTrash(_ itemID: String) -> Bool { fileForTrash(itemID) != nil }

    fileprivate func fileForTrash(_ itemID: String) -> PCloudRESTListedItem? {
        guard canOfferFileTrash, let parent = folder.folderID, location.trail.last?.id == parent else { return nil }
        return items.first {
            $0.id == itemID && $0.fileID != nil && $0.parentFolderID == parent
                && PCloudFolderCreationRules.validName($0.name)
        }
    }

    public func canRenameFolder(_ itemID: String) -> Bool { folderRenameSource(itemID) != nil }

    fileprivate func folderRenameSource(_ itemID: String) -> PCloudRESTListedItem? {
        guard canOfferFolderCreation, let parent = PCloudFolderCreateParent(folder) else { return nil }
        return items.first {
            $0.id == itemID && $0.folderID.map { $0 > 0 && $0 != parent.id } == true
                && $0.parentFolderID == parent.id && PCloudFolderCreationRules.validName($0.name)
        }
    }

    public func canCopyFile(_ itemID: String, to destination: PCloudRESTFolderPage) -> Bool {
        guard destination.canOfferFileUpload else { return false }
        if representsSameAccount(as: destination) {
            return folder.folderID != destination.folder.folderID && serverCopyFile(itemID) != nil
        }
        return transferableFile(itemID) != nil
    }

    public func canCopyVersion(to destination: PCloudRESTFolderPage) -> Bool {
        destination.canOfferFileUpload && (!representsSameAccount(as: destination) || folder.folderID != destination.folder.folderID)
    }

    public func representsSameAccount(as other: PCloudRESTFolderPage) -> Bool {
        region == other.region && userID == other.userID
    }

    fileprivate func serverCopyFile(_ itemID: String) -> (file: PCloudRESTListedItem, byteCount: Int)? {
        guard let parent = folder.folderID, location.trail.last?.id == parent,
              let file = items.first(where: { $0.id == itemID && $0.fileID != nil && $0.parentFolderID == parent }),
              let size = file.byteCount, size <= UInt64(PCloudRESTFileUploadSelection.maximumBytes)
        else { return nil }
        return (file, Int(size))
    }

    public func showsOriginal(for draft: PCloudRESTEditorDraft) -> Bool {
        id == draft.pageID && location == draft.location && editorDraftFile(draft.file.id)?.matchesFile(draft.file) == true
    }

    fileprivate func editorDraftFile(_ itemID: String) -> PCloudRESTListedItem? {
        guard let parent = PCloudFolderCreateParent(folder), location.trail.last?.id == parent.id else { return nil }
        return items.first {
            $0.id == itemID && $0.fileID != nil && $0.parentFolderID == parent.id
                && $0.byteCount.map { $0 <= UInt64(PCloudRESTSession.maximumEditorDraftBytes) } == true
        }
    }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTTrashReport: Sendable, CustomReflectable {
    public struct Entry: Identifiable, Sendable, CustomReflectable {
        public var id: String { item.id }
        public var name: String { item.name }
        public var isFolder: Bool { item.folderID != nil }
        public var byteCount: UInt64? { item.byteCount }
        fileprivate let item: PCloudRESTListedItem
        fileprivate let originalParent: UInt64?
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        fileprivate func matches(_ other: Self) -> Bool {
            originalParent == other.originalParent && item.matchesLocation(other.item)
                && item.modified == other.item.modified && item.contentHash == other.item.contentHash
                && item.byteCount == other.item.byteCount
        }
    }

    public let items: [Entry]
    public let withheldItems: Int
    fileprivate let page: UUID
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTTrashDestination: Sendable, CustomReflectable {
    public let name: String
    public let folderName: String
    public let isOriginalFolder: Bool?
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum PCloudRESTEditorDraftFailure: Error, Equatable, Sendable {
    case unsupportedText
}

@_spi(ApplicationOwnership)
public struct PCloudRESTEditorDraft: Sendable, CustomReflectable {
    public let contents: TextDocumentValue
    public var name: String { file.name }
    fileprivate let file: PCloudRESTListedItem
    fileprivate let pageID: UUID
    fileprivate let location: PCloudFolderLocation
    fileprivate let account: Data
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFolderDownload: Sendable, CustomReflectable {
    public var name: String { root.name }
    public var fileCount: Int { snapshot.manifest.files }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    fileprivate let pageID: UUID
    fileprivate let root: PCloudRESTListedItem
    fileprivate let snapshot: PCloudFolderDownloadSnapshot
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

fileprivate struct PCloudFolderDownloadSnapshot: Sendable, Equatable {
    struct Member: Sendable, Equatable {
        let item: PCloudRESTListedItem
        let parentTrail: [PCloudFolderLocation.Directory]

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.item.matchesSnapshot(rhs.item) && lhs.parentTrail == rhs.parentTrail
        }
    }
    let manifest: DownloadTreeManifest
    let members: [Member]
}

/// One OAuth grant and one HTTP transport. Reconnect creates another session
/// because pCloud can retain authentication on a keep-alive connection.
@_spi(ApplicationOwnership)
public actor PCloudRESTSession: CustomReflectable {
    public nonisolated var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }

    private var client: PCloudRESTClient?
    private var page: PCloudRESTFolderPage?
    private var slot = ProviderSessionSlot()
    private var issuedFolderCreate: UUID?
    private var issuedFolderRename: UUID?
    private var issuedFileUpload: UUID?
    private var issuedFileTrash: UUID?
    private var mayRememberConnection = true

    public init(grant: PCloudRESTGrant, allowingFolderCreation: Bool = false, allowingFileUpload: Bool = false,
                allowingNestedLocalUploads: Bool = false, allowingFileTrash: Bool = false) throws {
        let transport = BoundedProviderHTTPS()
        let streaming = BoundedProviderHTTPS(resourceTimeout: 300)
        client = try .init(region: grant.region, userID: grant.userID, token: grant.token,
                           allowsFolderCreation: allowingFolderCreation, allowsFileUpload: allowingFileUpload,
                           allowsNestedLocalUploads: allowingNestedLocalUploads, allowsFileTrash: allowingFileTrash, send: { request, limit in
            let client = (request.httpMethod == "POST" || request.httpMethod == "PUT") ? streaming : transport
            return try await client.send(request, reading: [200, 409], limit: limit, headers: ["X-Error"])
        }, receive: { request, length, verify, consume in
            do {
                try await streaming.receive(request, exactly: length, chunkBytes: ProviderTransferSpool.chunkBytes,
                    headers: ["Content-Encoding", "Content-Range", "Content-Length"], verify: verify, consume: consume)
            } catch BoundedProviderHTTPS.Failure.unavailable { throw PCloudRESTFailure.unavailable }
            catch BoundedProviderHTTPS.Failure.responseLimit { throw PCloudRESTFailure.responseLimit }
            catch is BoundedProviderHTTPS.Failure { throw PCloudRESTFailure.unexpectedReply }
        })
    }

    #if DEBUG
    @_spi(Qualification)
    public init(grant: PCloudRESTGrant, allowingFolderCreation: Bool = false, allowingFileUpload: Bool = false,
                allowingNestedLocalUploads: Bool = false, allowingFileTrash: Bool = false,
                generatedContent: (@Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String]))? = nil,
                generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data)) throws {
        try self.init(region: grant.region, oauthUserID: grant.userID, accessToken: grant.token,
                      allowingFolderCreation: allowingFolderCreation, allowingFileUpload: allowingFileUpload,
                      allowingNestedLocalUploads: allowingNestedLocalUploads, allowingFileTrash: allowingFileTrash,
                      generatedContent: generatedContent, generatedRequest: generatedRequest)
    }

    @_spi(Qualification)
    public init(region: PCloudRESTRegion, oauthUserID: UInt64, accessToken: String,
                allowingFolderCreation: Bool = false, allowingFileUpload: Bool = false,
                allowingNestedLocalUploads: Bool = false, allowingFileTrash: Bool = false,
                generatedContent: (@Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String]))? = nil,
                generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data)) throws {
        client = try .init(region: region, userID: oauthUserID, token: accessToken,
                           allowsFolderCreation: allowingFolderCreation, allowsFileUpload: allowingFileUpload,
                           allowsNestedLocalUploads: allowingNestedLocalUploads, allowsFileTrash: allowingFileTrash, send: { request, limit in
            let (status, body) = try await generatedRequest(request, limit)
            return .init(status: status, headers: [:], body: body)
        }, receive: { request, length, verify, consume in
            let (status, body, headers): (Int, Data, [String: String])
            if let generatedContent {
                (status, body, headers) = try await generatedContent(request, length)
            } else {
                (status, body) = try await generatedRequest(request, length)
                headers = [:]
            }
            try verify(.init(status: status, headers: headers))
            guard body.count == length else { throw PCloudRESTFailure.unexpectedReply }
            for offset in stride(from: 0, to: length, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                try await consume(body.subdata(in: offset..<min(length, offset + ProviderTransferSpool.chunkBytes)), offset)
            }
        })
    }
    #endif

    public func openRoot() async throws -> PCloudRESTFolderPage {
        guard let client else { throw PCloudRESTFailure.closed }
        let opened = try await run {
            let account = try await client.checkAccount()
            return try await client.listFolder(0, beneath: [], account: account)
        }
        try Task.checkCancellation()
        guard self.client != nil else { throw PCloudRESTFailure.closed }
        page = opened
        issuedFolderCreate = nil
        issuedFolderRename = nil
        issuedFileUpload = nil
        issuedFileTrash = nil
        return opened
    }

    public func openFolder(_ itemID: String, in expected: PCloudRESTFolderPage) async throws -> PCloudRESTFolderPage {
        let (client, shown) = try checkedPage(expected)
        let ancestors = shown.location.trail
        guard ancestors.count < PCloudFolderRoute.maximumDepth,
              let selected = shown.items.first(where: { $0.id == itemID }), let id = selected.folderID,
              !ancestors.contains(where: { $0.id == id })
        else { throw PCloudRESTFailure.changed }
        let opened = try await run {
            let account = try await client.checkAccount()
            let current = try await client.listFolder(id, beneath: ancestors, account: account)
            guard current.folder.matchesLocation(selected) else { throw PCloudRESTFailure.changed }
            try await client.checkAncestorRoute(ancestors)
            return current
        }
        _ = try checkedPage(shown)
        page = opened
        issuedFolderCreate = nil
        issuedFolderRename = nil
        issuedFileUpload = nil
        issuedFileTrash = nil
        return opened
    }

    public func reopen(_ location: PCloudFolderLocation, from expected: PCloudRESTFolderPage) async throws -> PCloudRESTFolderPage {
        let (client, shown) = try checkedPage(expected)
        guard client.connectionID == location.connectionID, PCloudFolderRoute.isValid(location.trail),
              let target = location.trail.last else { throw PCloudRESTFailure.changed }
        let ancestors = Array(location.trail.dropLast())
        let opened = try await run {
            let account = try await client.checkAccount()
            let current = try await client.listFolder(target.id, beneath: ancestors, account: account)
            guard current.location == location else { throw PCloudRESTFailure.changed }
            try await client.checkAncestorRoute(ancestors)
            return current
        }
        _ = try checkedPage(shown)
        page = opened
        issuedFolderCreate = nil
        issuedFolderRename = nil
        issuedFileUpload = nil
        issuedFileTrash = nil
        return opened
    }

    /// A checked metadata read. This API does not request a content link.
    public func checkFile(_ itemID: String, in expected: PCloudRESTFolderPage) async throws -> PCloudRESTListedItem {
        let (client, shown) = try checkedPage(expected)
        guard let folderID = shown.folder.folderID,
              let selected = shown.items.first(where: { $0.id == itemID }), let fileID = selected.fileID
        else { throw PCloudRESTFailure.changed }
        let fresh = try await run {
            try await client.checkAccount()
            let ancestors = Array(shown.location.trail.dropLast())
            let folder = try await client.listFolder(folderID, beneath: ancestors)
            guard folder.folder.matchesLocation(shown.folder), folder.items.contains(where: { $0.matchesFile(selected) })
            else { throw PCloudRESTFailure.changed }
            let observed = try await client.statFile(fileID)
            guard observed.matchesFile(selected) else { throw PCloudRESTFailure.changed }
            try await client.checkAncestorRoute(ancestors)
            return observed
        }
        _ = try checkedPage(shown)
        return fresh
    }

    /// Save the exact, already opened OAuth connection after explicit opt-in.
    @discardableResult
    public func rememberConnection(in vault: PCloudRESTSavedConnection, from expected: PCloudRESTFolderPage,
        nickname: String? = nil, retainingWriteAccess: Bool = false, retainingFileTrash: Bool = false) async throws
        -> PCloudRESTSavedConnection.SavedShortcut {
        let (client, _) = try checkedPage(expected)
        guard !slot.isBusy else { throw PCloudRESTFailure.busy }
        guard mayRememberConnection, !retainingWriteAccess || client.allowsFolderCreation && client.allowsFileUpload,
              !retainingFileTrash || client.allowsFileTrash
        else { throw PCloudRESTFailure.changed }
        mayRememberConnection = false
        do {
            return try await run(deliveringSettlement: true) {
                try await client.checkAccount()
                return try await vault.remember(client.grantForRemembering, nickname: nickname, permitsCreation: retainingWriteAccess,
                    permitsNestedLocalUploads: retainingWriteAccess && client.allowsNestedLocalUploads,
                    permitsFileTrash: retainingFileTrash)
            }
        } catch {
            if self.client?.connectionID == client.connectionID { mayRememberConnection = true }
            throw error
        }
    }

    /// Called only by the saved-connection owner before a new session is delivered.
    func openSavedRoot(permittingCreation: Bool, permittingNestedLocalUploads: Bool, permittingFileTrash: Bool) async throws
        -> PCloudRESTFolderPage {
        guard let client else { throw PCloudRESTFailure.closed }
        guard mayRememberConnection, page == nil, !slot.isBusy,
              client.allowsFolderCreation == permittingCreation, client.allowsFileUpload == permittingCreation,
              client.allowsNestedLocalUploads == permittingNestedLocalUploads, client.allowsFileTrash == permittingFileTrash
        else { throw PCloudRESTFailure.changed }
        mayRememberConnection = false
        return try await openRoot()
    }

    public func disconnect() async {
        let stopping = slot.invalidate()
        client = nil
        page = nil
        issuedFolderCreate = nil
        issuedFolderRename = nil
        issuedFileUpload = nil
        issuedFileTrash = nil
        await stopping?.drain()
        slot.finishDrain(stopping)
    }

    private func checkedPage(_ expected: PCloudRESTFolderPage) throws -> (PCloudRESTClient, PCloudRESTFolderPage) {
        try Task.checkCancellation()
        guard let client else { throw PCloudRESTFailure.closed }
        guard let page, page.id == expected.id, page.region == expected.region, page.userID == expected.userID
        else { throw PCloudRESTFailure.changed }
        return (client, page)
    }

    private func run<Value: Sendable>(deliveringSettlement: Bool = false,
                                       discarding: (@Sendable (Value) async -> Void)? = nil,
                                       _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let lease = try slot.start(busyError: PCloudRESTFailure.busy, work)
        defer { slot.finish(id: lease.id) }
        let result = try await ProviderSessionSlot.awaitTask(lease.task, deliveringSettlement: deliveringSettlement)
        do {
            guard client != nil, slot.activeID == lease.id else { throw PCloudRESTFailure.closed }
            return result
        } catch {
            await discarding?(result)
            throw error
        }
    }
}

extension PCloudRESTSession {
    public func trash(in expected: PCloudRESTFolderPage, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> PCloudRESTTrashReport {
        let (client, shown) = try checkedPage(expected)
        let result = try await run {
            guard await current() else { throw PCloudRESTFailure.changed }
            try await client.checkAccount()
            let result = try await client.readTrash(for: shown.id)
            try await client.checkAccount()
            return result
        }
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        return result
    }

    public func prepareFileTrash(_ itemID: String, in expected: PCloudRESTFolderPage, history: PCloudRESTFileTrashHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTFileTrashOffer {
        let (client, shown) = try checkedPage(expected)
        guard let item = shown.fileForTrash(itemID), let fileID = item.fileID, let size = item.byteCount,
              let hash = item.contentHash, let parent = PCloudRecordedFolder(page: shown)
        else { throw PCloudRESTFileTrashFailure.unavailable }
        let intent = PCloudFileTrashIntent(version: 1, id: UUID(), account: client.folderCreateAccount, parent: parent,
            fileID: fileID, literalName: Data(item.name.utf8), byteCount: size, contentHash: hash, modified: item.modified)
        try intent.validate()
        try await run {
            guard await current() else { throw PCloudRESTFailure.changed }
            try await history.checkForPreviousRequest(intent)
            try await client.requireFileBeforeTrash(intent, page: shown.id)
        }
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        issuedFileTrash = intent.id
        return .init(pageID: shown.id, intent: intent)
    }

    public func moveFileToTrash(_ offer: PCloudRESTFileTrashOffer, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFileTrashHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> PCloudRESTFileTrashOutcome {
        let (client, shown) = try checkedPage(expected)
        let intent = offer.intent
        guard issuedFileTrash == intent.id, shown.id == offer.pageID, shown.canOfferFileTrash,
              intent.account == client.folderCreateAccount, intent.parent.matches(shown.folder)
        else { throw PCloudRESTFailure.changed }
        guard !slot.isBusy else { throw PCloudRESTFailure.busy }
        issuedFileTrash = nil
        return try await run(deliveringSettlement: true) {
            let request = try client.makeFileTrashRequest(intent)
            let review = PCloudRESTFileTrashReview(intent: intent)
            let outcome: ProviderWriteSettlement<Void, PCloudFileTrashIntent> = try await history.journal.executeCustodiedWrite(
                intent,
                confirming: current,
                preflight: { _ in
                    try await client.requireFileBeforeTrash(intent, page: shown.id)
                },
                submit: { _ in
                    try await client.submitFileTrash(request, intent: intent) ? .acknowledged(()) : .declined
                },
                verify: { _, _ in
                    try await client.observeFileTrash(intent, page: shown.id) == .inTrash ? () : nil
                }
            )
            return switch outcome {
            case .verified(_, let retained): .moved(pendingReview: retained ? review : nil)
            case .declined(let retained): .declined(retained ? review : nil)
            case .notSubmitted(let retained): .notSubmitted(retained ? review : nil)
            case .needsReview: .needsReview(review)
            }
        }
    }

    public func pendingFileTrash(in expected: PCloudRESTFolderPage, history: PCloudRESTFileTrashHistory) async throws
        -> [PCloudRESTFileTrashReview] {
        let (client, shown) = try checkedPage(expected)
        let records = try await history.pending(account: client.folderCreateAccount)
        _ = try checkedPage(shown)
        return records
    }

    public func checkFileTrash(_ review: PCloudRESTFileTrashReview, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFileTrashHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> PCloudRESTFileTrashStatus {
        let (client, shown) = try checkedPage(expected)
        guard review.intent.account == client.folderCreateAccount else { throw PCloudRESTFailure.changed }
        let status = try await run {
            guard await current() else { throw PCloudRESTFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            let observed = try await client.observeFileTrash(review.intent, page: shown.id)
            try await history.revalidate(held)
            guard await current() else { throw PCloudRESTFailure.changed }
            return observed
        }
        _ = try checkedPage(shown)
        return status
    }

    public func forgetFileTrash(_ review: PCloudRESTFileTrashReview, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFileTrashHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (client, _) = try checkedPage(expected)
        guard review.intent.account == client.folderCreateAccount else { throw PCloudRESTFailure.changed }
        try await run(deliveringSettlement: true) {
            guard await current() else { throw PCloudRESTFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw PCloudRESTFailure.changed }
            try await history.retire(held)
        }
    }

    public func checkTrashDestination(_ id: String, from report: PCloudRESTTrashReport, in expected: PCloudRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTTrashDestination {
        let (client, shown) = try checkedPage(expected)
        guard report.page == shown.id, let selected = report.items.first(where: { $0.id == id })
        else { throw PCloudRESTFailure.changed }
        let result = try await run {
            guard await current() else { throw PCloudRESTFailure.changed }
            try await client.checkAccount()
            try await client.checkTrashEntry(selected, from: report.page)
            guard await current() else { throw PCloudRESTFailure.changed }
            let result = try await client.readTrashDestination(for: selected)
            try await client.checkTrashEntry(selected, from: report.page)
            try await client.checkAccount()
            return result
        }
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        return result
    }
}

private extension PCloudRESTClient {
    func requireFileBeforeTrash(_ intent: PCloudFileTrashIntent, page: UUID) async throws {
        guard allowsFileTrash, intent.account == folderCreateAccount else { throw PCloudRESTFileTrashFailure.unavailable }
        let trash = try await readTrash(for: page)
        guard !trash.items.contains(where: { $0.item.fileID == intent.fileID }) else { throw PCloudRESTFailure.changed }
        let inventory = try await fileInventory(intent.parent, requiringUploadPermission: false)
        guard let active = inventory.rows.first(where: { $0.fileID == intent.fileID })?.ownedFile,
              intent.matches(active, at: intent.parent.id) else { throw PCloudRESTFailure.changed }
        let checked = try await statFile(intent.fileID)
        guard intent.matches(checked, at: intent.parent.id) else { throw PCloudRESTFailure.changed }
    }

    func observeFileTrash(_ intent: PCloudFileTrashIntent, page: UUID) async throws -> PCloudRESTFileTrashStatus {
        let inventory = try await fileInventory(intent.parent, requiringUploadPermission: false)
        let original = inventory.rows.first { $0.fileID == intent.fileID }
        let trash = try await readTrash(for: page)
        if let deleted = trash.items.first(where: { $0.item.fileID == intent.fileID }) {
            guard deleted.originalParent == intent.parent.id, intent.matches(deleted.item, at: 0),
                  original == nil || original?.isDeleted == true else { return .unconfirmed }
            return .inTrash
        }
        if let file = original?.ownedFile, intent.matches(file, at: intent.parent.id) {
            let current = try await statFile(intent.fileID)
            if intent.matches(current, at: intent.parent.id) { return .inOriginalFolder }
        }
        return .unconfirmed
    }

    func makeFileTrashRequest(_ intent: PCloudFileTrashIntent) throws -> URLRequest {
        try intent.validate()
        guard allowsFileTrash, intent.account == folderCreateAccount else { throw PCloudRESTFileTrashFailure.unavailable }
        // deletefile moves one file to Trash. Only trash_clear permanently deletes it.
        var request = try makeRequest("deletefile")
        request.httpMethod = "POST"
        request.httpBody = Data("fileid=\(intent.fileID)".utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        return request
    }

    func submitFileTrash(_ request: URLRequest, intent: PCloudFileTrashIntent) async throws -> Bool {
        let reply = try await perform(request, limit: 32 << 10)
        let decoder = JSONDecoder()
        let status = try decoder.decode(Status.self, from: reply.body)
        if [200, 409].contains(reply.status), [1000, 2000, 2003].contains(status.result),
           reply.headers["X-Error"].map({ $0 == String(status.result) }) != false,
           let fields = try JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
           Set(fields.keys).isSubset(of: ["result", "error"]) { return false }
        guard reply.status == 200, status.result == 0, reply.headers["X-Error"] == nil else { throw PCloudRESTFailure.unexpectedReply }
        let file = try decoder.decode(ItemReply.self, from: reply.body).metadata.deletedItem()
        guard intent.matches(file, at: intent.parent.id) else { throw PCloudRESTFailure.unexpectedReply }
        return true
    }
}

private struct PCloudRESTClient: Sendable {
    typealias Transport = @Sendable (URLRequest, Int) async throws -> BoundedProviderHTTPS.Reply
    typealias Stream = @Sendable (URLRequest, Int, @Sendable (BoundedProviderHTTPS.Reply) throws -> Void,
                                  @Sendable (Data, Int) async throws -> Void) async throws -> Void
    private enum Method: String {
        case userinfo, listfolder, stat, checksumfile, getfilelink, listrevisions
        case trashList = "trash_list", trashRestorePath = "trash_restorepath"
    }
    let connectionID = UUID()
    let region: PCloudRESTRegion
    let userID: UInt64
    let allowsFolderCreation: Bool
    let allowsFileUpload: Bool
    let allowsNestedLocalUploads: Bool
    let allowsFileTrash: Bool
    private let token: String
    private let send: Transport
    private let receive: Stream

    private struct Status: Decodable { let result: Int }
    private struct User: Decodable {
        let userid: UInt64
        let summary: PCloudRESTAccountSummary
        private enum CodingKeys: String, CodingKey { case userid, email, usedquota, quota }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            userid = try values.decode(UInt64.self, forKey: .userid)
            let email = (try? values.decode(String.self, forKey: .email)).flatMap { address in
                (3...254).contains(address.utf8.count) && address.contains("@")
                    && !address.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) || CharacterSet.controlCharacters.contains($0) })
                    ? address : nil
            }
            let limit = (try? values.decode(UInt64.self, forKey: .quota)).flatMap { $0 > 0 ? $0 : nil }
            let used = try? values.decode(UInt64.self, forKey: .usedquota)
            summary = .init(email: email, usedStorage: used, storageLimit: limit)
        }
    }
    private struct ItemReply: Decodable { let metadata: Metadata }
    private struct FolderReply: Decodable { let metadata: Folder }
    private struct Folder: Decodable {
        let item: Metadata
        let contents: [Metadata]
        private enum CodingKeys: String, CodingKey { case contents }

        init(from decoder: Decoder) throws {
            item = try Metadata(from: decoder)
            contents = try decoder.container(keyedBy: CodingKeys.self).decode([Metadata].self, forKey: .contents)
        }
    }

    private struct Metadata: Decodable {
        let id: String
        let name: String
        let isfolder: Bool
        let ismine: Bool
        let isshared: Bool
        let isdeleted: Bool?
        let cancreate: Bool?
        let fileid: UInt64?
        let folderid: UInt64?
        let parentfolderid: UInt64?
        let origparentfolderid: UInt64?
        let size: UInt64?
        let hash: UInt64?
        let modified: String

        var isOwned: Bool { ismine && !isshared && isdeleted == nil }

        func listedItem() throws -> PCloudRESTListedItem {
            guard isOwned else { throw PCloudRESTFailure.changed }
            return try validatedItem()
        }

        func deletedItem() throws -> PCloudRESTListedItem {
            guard ismine, !isshared, isdeleted == true else { throw PCloudRESTFailure.changed }
            return try validatedItem()
        }

        private func validatedItem() throws -> PCloudRESTListedItem {
            guard (1...255).contains(name.utf8.count), !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  (1...96).contains(modified.utf8.count), !modified.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { throw PCloudRESTFailure.changed }
            if isfolder {
                guard let folderid, id == "d\(folderid)", fileid == nil, size == nil, hash == nil,
                      folderid == 0 ? name == "/" : !name.contains("/") else { throw PCloudRESTFailure.changed }
            } else {
                guard let fileid, fileid > 0, id == "f\(fileid)", folderid == nil, size != nil, hash != nil, !name.contains("/")
                else { throw PCloudRESTFailure.changed }
            }
            return .init(id: id, name: name, fileID: fileid, folderID: folderid, parentFolderID: parentfolderid,
                         byteCount: size, contentHash: hash, modified: modified)
        }
    }

    init(region: PCloudRESTRegion, userID: UInt64, token: String, allowsFolderCreation: Bool,
         allowsFileUpload: Bool, allowsNestedLocalUploads: Bool, allowsFileTrash: Bool,
         send: @escaping Transport, receive: @escaping Stream) throws {
        guard userID > 0, PCloudRESTGrant.isValidToken(token), !allowsNestedLocalUploads || allowsFileUpload
        else { throw PCloudRESTFailure.invalidGrant }
        self.region = region
        self.userID = userID
        self.token = token
        self.allowsFolderCreation = allowsFolderCreation
        self.allowsFileUpload = allowsFileUpload
        self.allowsNestedLocalUploads = allowsNestedLocalUploads
        self.allowsFileTrash = allowsFileTrash
        self.send = send
        self.receive = receive
    }

    var grantForRemembering: PCloudRESTGrant {
        .init(userID: userID, region: region, token: token)
    }

    @discardableResult
    func checkAccount() async throws -> PCloudRESTAccountSummary {
        let reply: User = try await get(.userinfo, limit: 16 << 10)
        guard reply.userid == userID else { throw PCloudRESTFailure.changed }
        return reply.summary
    }

    func listFolder(_ id: UInt64, beneath ancestors: [PCloudFolderLocation.Directory], account: PCloudRESTAccountSummary? = nil,
                    includingWithheldItems: Bool = false)
        async throws -> PCloudRESTFolderPage {
        let (folder, inventory) = try await folderInventory(id, beneath: ancestors.last?.id, ownedOnly: !includingWithheldItems)
        let trail = ancestors + [.init(id: id, name: folder.name)]
        guard PCloudFolderRoute.isValid(trail) else { throw PCloudRESTFailure.changed }
        let retained = try inventory.contents.filter(\.isOwned).map { try $0.listedItem() }
        guard Set(retained.map(\.id)).count == retained.count,
              retained.allSatisfy({ $0.parentFolderID == id && $0.folderID != id && $0.folderID != 0 })
        else { throw PCloudRESTFailure.changed }
        let location = PCloudFolderLocation(connectionID: connectionID, trail: trail)
        let canCreate = inventory.item.cancreate != false
        return .init(id: UUID(), location: location, folder: folder, items: retained, withheldItems: inventory.contents.count - retained.count,
                     canOfferFolderCreation: allowsFolderCreation && trail.count <= 2 && canCreate,
                     canOfferFileUpload: allowsFileUpload && trail.count <= 2 && canCreate,
                     canUploadLocalFiles: allowsFileUpload && (trail.count <= 2 || allowsNestedLocalUploads) && canCreate,
                     canUploadLocalFolder: allowsFolderCreation && allowsFileUpload && allowsNestedLocalUploads && trail.count <= 2 && canCreate,
                     canOfferFileTrash: allowsFileTrash, account: account, region: region, userID: userID)
    }

    func checkAncestorRoute(_ ancestors: [PCloudFolderLocation.Directory]) async throws {
        // The selected account owns its logical root. Revalidate each observed
        // nonroot ancestor without fetching file rows or any file body.
        for (parent, directory) in zip(ancestors, ancestors.dropFirst()) {
            let (fresh, _) = try await folderInventory(directory.id, beneath: parent.id, ownedOnly: true, foldersOnly: true)
            guard fresh.name.utf8.elementsEqual(directory.name.utf8) else { throw PCloudRESTFailure.changed }
        }
    }

    private func folderInventory(_ id: UInt64, beneath parent: UInt64?, ownedOnly: Bool, foldersOnly: Bool = false,
                                 showingDeleted: Bool = false) async throws
        -> (PCloudRESTListedItem, Folder) {
        var query = [URLQueryItem(name: "folderid", value: String(id))]
        if ownedOnly { query.append(.init(name: "noshares", value: "1")) }
        if foldersOnly { query.append(.init(name: "nofiles", value: "1")) }
        if showingDeleted { query.append(.init(name: "showdeleted", value: "1")) }
        let response: FolderReply = try await get(.listfolder, query: query, limit: 192 << 10)
        let folder = try response.metadata.item.listedItem()
        guard folder.folderID == id, folder.parentFolderID == parent || (id == 0 && folder.parentFolderID == 0)
        else { throw PCloudRESTFailure.changed }
        guard response.metadata.contents.count <= 256 else { throw PCloudRESTFailure.responseLimit }
        guard !foldersOnly || response.metadata.contents.allSatisfy(\.isfolder) else { throw PCloudRESTFailure.changed }
        return (folder, response.metadata)
    }

    func statFile(_ id: UInt64) async throws -> PCloudRESTListedItem {
        let reply: ItemReply = try await get(.stat, query: [.init(name: "fileid", value: String(id))], limit: 32 << 10)
        let file = try reply.metadata.listedItem()
        guard file.fileID == id else { throw PCloudRESTFailure.changed }
        return file
    }

    func readTrash(for page: UUID) async throws -> PCloudRESTTrashReport {
        let reply: FolderReply = try await get(.trashList, query: [.init(name: "folderid", value: "0")], limit: 192 << 10)
        let root = try reply.metadata.item.deletedItem()
        guard root.folderID == 0, root.parentFolderID == nil || root.parentFolderID == 0 else { throw PCloudRESTFailure.changed }
        let rows = reply.metadata.contents
        guard rows.count <= 256 else { throw PCloudRESTFailure.responseLimit }
        let items = try rows.filter { $0.ismine && !$0.isshared }.map { row in
            let item = try row.deletedItem()
            guard item.parentFolderID == 0, item.folderID != 0 else { throw PCloudRESTFailure.changed }
            return PCloudRESTTrashReport.Entry(item: item, originalParent: row.origparentfolderid)
        }
        guard Set(items.map(\.id)).count == items.count else { throw PCloudRESTFailure.changed }
        return .init(items: items, withheldItems: rows.count - items.count, page: page)
    }

    func checkTrashEntry(_ selected: PCloudRESTTrashReport.Entry, from page: UUID) async throws {
        let current = try await readTrash(for: page)
        guard current.items.contains(where: selected.matches) else { throw PCloudRESTFailure.changed }
    }

    func readTrashDestination(for selected: PCloudRESTTrashReport.Entry) async throws -> PCloudRESTTrashDestination {
        struct Destination: Decodable {
            let metadata: Metadata
            let destination: Metadata
        }
        let item = selected.item
        let query: URLQueryItem
        if let file = item.fileID { query = .init(name: "fileid", value: String(file)) }
        else if let folder = item.folderID { query = .init(name: "folderid", value: String(folder)) }
        else { throw PCloudRESTFailure.changed }
        let reply: Destination = try await get(.trashRestorePath, query: [query], limit: 32 << 10)
        let candidate = try reply.metadata.deletedItem(), parent = try reply.destination.listedItem()
        guard let parentID = parent.folderID, candidate.parentFolderID == parentID,
              candidate.id == item.id, candidate.fileID == item.fileID, candidate.folderID == item.folderID,
              candidate.modified == item.modified, candidate.byteCount == item.byteCount, candidate.contentHash == item.contentHash
        else { throw PCloudRESTFailure.changed }
        return .init(name: candidate.name, folderName: parent.name, isOriginalFolder: selected.originalParent.map { $0 == parentID })
    }

    private func get<Value: Decodable>(_ method: Method, query: [URLQueryItem] = [], limit: Int) async throws -> Value {
        let request = try makeRequest(method.rawValue, query: query)
        let reply = try await perform(request, limit: limit)
        guard reply.status != 401 && reply.status != 403 else { throw PCloudRESTFailure.accessDenied }
        let decoder = JSONDecoder()
        guard reply.status == 200, let status = try? decoder.decode(Status.self, from: reply.body)
        else { throw PCloudRESTFailure.unexpectedReply }
        switch status.result {
        case 1000, 2000, 2003: throw PCloudRESTFailure.accessDenied
        case 2005, 2009: throw PCloudRESTFailure.changed
        case 0: break
        default: throw PCloudRESTFailure.unexpectedReply
        }
        guard let value = try? decoder.decode(Value.self, from: reply.body) else { throw PCloudRESTFailure.unexpectedReply }
        return value
    }

    private func makeRequest(_ method: String, query: [URLQueryItem] = []) throws -> URLRequest {
        var address = URLComponents()
        address.scheme = "https"
        address.host = region.host
        address.path = "/" + method
        address.queryItems = query.isEmpty ? nil : query
        guard let url = address.url else { throw PCloudRESTFailure.invalidGrant }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }

    private func perform(_ request: URLRequest, limit: Int, keepingDeliveredReply: Bool = false) async throws
        -> BoundedProviderHTTPS.Reply {
        try Task.checkCancellation()
        let reply: BoundedProviderHTTPS.Reply
        do { reply = try await send(request, limit) }
        catch BoundedProviderHTTPS.Failure.responseLimit { throw PCloudRESTFailure.responseLimit }
        catch is CancellationError { throw CancellationError() }
        catch { throw PCloudRESTFailure.unavailable }
        if !keepingDeliveredReply { try Task.checkCancellation() }
        guard reply.body.count <= limit else { throw PCloudRESTFailure.responseLimit }
        return reply
    }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTCopySource: Sendable, CustomReflectable {
    fileprivate let owner: PCloudRESTSession
    fileprivate let pageID: UUID
    fileprivate let location: PCloudFolderLocation
    fileprivate let file: PCloudRESTListedItem
    fileprivate let checksum: PCloudContentChecksum
    let byteCount: Int
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    func read(confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        try await owner.readCopySource(self, confirming: current)
    }
    func revalidate(confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        try await owner.revalidateCopySource(self, confirming: current)
    }
}

extension PCloudRESTSession {
    public static var maximumDownloadBytes: Int { 4 << 20 }
    public static var maximumSingleDownloadBytes: Int { 64 << 20 }
    static var stagedDownloadSizes: ClosedRange<Int> { (maximumDownloadBytes + 1)...maximumSingleDownloadBytes }

    /// Capture only a displayed private file. This call reads metadata and a
    /// checksum, so a destination conflict can still refuse before any body read.
    public func copySource(id: String, in expected: PCloudRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTCopySource {
        let (client, shown) = try checkedPage(expected)
        guard let file = shown.transferableFile(id), let size = file.byteCount, await current() else {
            throw PCloudRESTFailure.changed
        }
        let checksum = try await run {
            try await client.checkAccount()
            try await client.checkAncestorRoute(shown.location.trail)
            return try await client.checkedFileChecksum(file)
        }
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        return .init(owner: self, pageID: shown.id, location: shown.location, file: file, checksum: checksum, byteCount: Int(size))
    }

    fileprivate func readCopySource(_ source: PCloudRESTCopySource,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        let (client, shown) = try checkedCopySource(source)
        let bytes = try await run {
            guard await current() else { throw PCloudRESTFailure.changed }
            return try await client.download(source.file, from: shown, maximum: Self.maximumDownloadBytes,
                requiring: source.checksum, confirming: current)
        }
        _ = try checkedCopySource(source)
        return bytes
    }

    fileprivate func revalidateCopySource(_ source: PCloudRESTCopySource,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (client, shown) = try checkedCopySource(source)
        try await run {
            guard await current() else { throw PCloudRESTFailure.changed }
            try await client.checkAccount()
            try await client.checkAncestorRoute(shown.location.trail)
            guard try await client.checkedFileChecksum(source.file) == source.checksum, await current()
            else { throw PCloudRESTFailure.changed }
        }
        _ = try checkedCopySource(source)
    }

    private func checkedCopySource(_ source: PCloudRESTCopySource) throws -> (PCloudRESTClient, PCloudRESTFolderPage) {
        guard source.owner === self, let page, page.id == source.pageID, page.location == source.location,
              page.transferableFile(source.file.id)?.matchesFile(source.file) == true else { throw PCloudRESTFailure.changed }
        return try checkedPage(page)
    }

    public func inspectFolderDownload(_ id: String, in expected: PCloudRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTFolderDownload {
        let (client, shown) = try checkedPage(expected)
        guard let folder = shown.folderDownloadSource(id) else { throw PCloudRESTFailure.folderDownloadUnavailable }
        let snapshot = try await run {
            try await client.captureDownloadFolder(folder, in: shown, deadline: .now + .seconds(45), confirming: current)
        }
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        return .init(pageID: shown.id, root: folder, snapshot: snapshot)
    }

    public func prepareFolderDownload(_ reviewed: PCloudRESTFolderDownload, in expected: PCloudRESTFolderPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing selection: FileOperationSelection? = nil, progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedDirectoryPlan {
        let (client, shown) = try checkedPage(expected)
        guard destination.isFileURL, destination.host == nil || destination.host == "", reviewed.pageID == shown.id,
              shown.folderDownloadSource(reviewed.root.id)?.matchesSnapshot(reviewed.root) == true, await current()
        else { throw PCloudRESTFailure.changed }
        let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
            chosenCloudRoots: chosenCloudRoots)
        let name = destination.lastPathComponent
        try await operations.checkLocalFolderDownload(target, name: name,
            longestPathBytes: reviewed.snapshot.manifest.longestPathBytes, observing: selection)
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        let contents = try await run {
            try await client.readDownloadFolder(reviewed, in: shown, retaining: access, progress: progress, confirming: current)
        }
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        let producer = CloudFolderDownloadProducer(manifest: reviewed.snapshot.manifest, contents: contents, access: access)
        let plan = try await operations.prepareLocalFolderDownload(target, name: name) { check in
            try check()
            return producer
        }
        do {
            guard await current() else { throw PCloudRESTFailure.changed }
            _ = try checkedPage(shown)
            return plan
        } catch {
            await operations.discardUnusedReceivedDirectory(plan)
            throw error
        }
    }

    public func prepareFileDownload(id: String, in expected: PCloudRESTFolderPage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing selection: FileOperationSelection? = nil, stagingIn stateDirectory: URL? = nil,
        receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan {
        let (client, shown) = try checkedPage(expected)
        guard let entry = shown.downloadableFile(id, maximum: Self.maximumSingleDownloadBytes), let size = entry.byteCount
        else { throw PCloudRESTFailure.changed }
        let needsStaging = Self.stagedDownloadSizes.contains(Int(size))
        guard !needsStaging || stateDirectory != nil else { throw PCloudRESTFailure.downloadStagingUnavailable }
        return try await prepareCheckedDownload(in: shown, to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            observing: selection, confirming: current) {
                if needsStaging, let stateDirectory {
                    let body = try await client.stageDownload(entry, from: shown, in: stateDirectory,
                        confirming: current, progress: receivedBytes)
                    return CloudDownloadProducer(staged: body, access: access)
                }
                let bytes = try await client.download(entry, from: shown, maximum: Self.maximumDownloadBytes, confirming: current)
                return CloudDownloadProducer(body: bytes, access: access)
            }
    }

    private func prepareCheckedDownload(in shown: PCloudRESTFolderPage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
        observing selection: FileOperationSelection? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        receiving receive: @escaping @Sendable () async throws -> CloudDownloadProducer) async throws -> ReceivedFilePlan {
        guard destination.isFileURL, destination.host == nil || destination.host == "", await current()
        else { throw PCloudRESTFailure.changed }
        let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
            chosenCloudRoots: chosenCloudRoots)
        let name = destination.lastPathComponent
        try await operations.checkLocalDownloadDestinations(target, names: [name], observing: selection)
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)

        let producer = try await run(discarding: { await $0.closeAndDrain() }, receive)
        let plan: ReceivedFilePlan
        do {
            guard await current() else { throw PCloudRESTFailure.changed }
            _ = try checkedPage(shown)
            plan = try await operations.prepareLocalDownload(target, name: name) { check in
                try check()
                return producer
            }
        } catch {
            await producer.closeAndDrain()
            throw error
        }
        do {
            guard await current() else { throw PCloudRESTFailure.changed }
            _ = try checkedPage(shown)
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }
}

private extension PCloudRESTClient {
    func captureDownloadFolder(_ root: PCloudRESTListedItem, in page: PCloudRESTFolderPage,
                               deadline: ContinuousClock.Instant,
                               confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudFolderDownloadSnapshot {
        try await checkFolderDownload(before: deadline, confirming: current)
        try await checkAccount()
        let origin = page.location.trail
        try await checkAncestorRoute(origin)

        var nodes: [DownloadTreeManifest.Node] = [.init(components: [], size: nil)]
        var members: [PCloudFolderDownloadSnapshot.Member] = []
        var seen = Set(origin.map { "d\($0.id)" })
        guard seen.insert(root.id).inserted else { throw PCloudRESTFailure.changed }
        var folderCount = 0
        var fileCount = 0
        var remaining = UInt64(PCloudRESTSession.maximumDownloadBytes)

        func walk(_ expected: PCloudRESTListedItem, relative: [Data], beneath trail: [PCloudFolderLocation.Directory]) async throws {
            try await checkFolderDownload(before: deadline, confirming: current)
            guard let id = expected.folderID, let parent = trail.last else { throw PCloudRESTFailure.changed }
            let nextTrail = trail + [.init(id: id, name: expected.name)]
            guard PCloudFolderRoute.isValid(nextTrail) else { throw PCloudRESTFailure.folderDownloadUnavailable }
            // Request every visible child so a shared or unsupported row cannot
            // silently turn this into a partial folder.
            let (folder, listing) = try await folderInventory(id, beneath: parent.id, ownedOnly: false)
            guard folder.matchesSnapshot(expected) else { throw PCloudRESTFailure.changed }
            guard listing.contents.count <= CloudFolderDownloadProducer.maximumFiles + CloudFolderDownloadProducer.maximumFolders,
                  listing.contents.allSatisfy(\.isOwned) else { throw PCloudRESTFailure.folderDownloadUnavailable }
            members.append(.init(item: folder, parentTrail: trail))
            let items = try listing.contents.map { try $0.listedItem() }
                .sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
            for item in items {
                let literal = Data(item.name.utf8)
                let components = relative + [literal]
                guard item.parentFolderID == id, seen.insert(item.id).inserted else { throw PCloudRESTFailure.changed }
                guard components.count <= CloudFolderDownloadProducer.maximumDepth, DownloadTreeManifest.localName(literal) != nil
                else { throw PCloudRESTFailure.folderDownloadUnavailable }
                nodes.append(.init(components: components, size: item.byteCount))
                if item.folderID != nil {
                    guard folderCount < CloudFolderDownloadProducer.maximumFolders else { throw PCloudRESTFailure.folderDownloadUnavailable }
                    folderCount += 1
                    try await walk(item, relative: components, beneath: nextTrail)
                } else {
                    guard let size = item.byteCount, size <= remaining, fileCount < CloudFolderDownloadProducer.maximumFiles
                    else { throw PCloudRESTFailure.folderDownloadUnavailable }
                    remaining -= size
                    fileCount += 1
                    members.append(.init(item: item, parentTrail: nextTrail))
                }
            }
        }

        try await walk(root, relative: [], beneath: origin)
        try await checkAncestorRoute(origin)
        try await checkAccount()
        try await checkFolderDownload(before: deadline, confirming: current)
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw PCloudRESTFailure.folderDownloadUnavailable }
        return .init(manifest: manifest, members: members)
    }

    func readDownloadFolder(_ reviewed: PCloudRESTFolderDownload, in page: PCloudRESTFolderPage, retaining access: any Sendable,
                            progress: (@MainActor @Sendable (Int) -> Void)?,
                            confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> [CloudDownloadProducer] {
        let deadline = ContinuousClock.now + .seconds(120)
        func requireSnapshot() async throws {
            let fresh = try await captureDownloadFolder(reviewed.root, in: page, deadline: deadline, confirming: current)
            guard fresh == reviewed.snapshot else { throw PCloudRESTFailure.changed }
        }
        try await requireSnapshot()
        var bodies: [CloudDownloadProducer] = []
        for member in reviewed.snapshot.members where member.item.fileID != nil {
            try await checkFolderDownload(before: deadline, confirming: current)
            let bytes = try await download(member.item, beneath: member.parentTrail,
                maximum: PCloudRESTSession.maximumDownloadBytes, confirming: current)
            bodies.append(.init(body: bytes, access: access))
            await progress?(bodies.count)
        }
        try await requireSnapshot()
        return bodies
    }

    func checkFolderDownload(before deadline: ContinuousClock.Instant,
                             confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        try Task.checkCancellation()
        guard .now < deadline else { throw PCloudRESTFailure.unavailable }
        guard await current() else { throw PCloudRESTFailure.changed }
    }

    struct ChecksumReply: Decodable {
        let item: PCloudRESTListedItem
        let checksum: PCloudContentChecksum
        private enum CodingKeys: String, CodingKey { case metadata }

        init(from decoder: Decoder) throws {
            let metadata = try decoder.container(keyedBy: CodingKeys.self).decode(Metadata.self, forKey: .metadata)
            item = try metadata.listedItem()
            checksum = try PCloudContentChecksum(from: decoder)
        }
    }

    func download(_ entry: PCloudRESTListedItem, from page: PCloudRESTFolderPage, maximum: Int,
        requiring expected: PCloudContentChecksum? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        try await download(entry, beneath: page.location.trail, maximum: maximum, requiring: expected, confirming: current)
    }

    func download(_ entry: PCloudRESTListedItem, beneath trail: [PCloudFolderLocation.Directory], maximum: Int,
        requiring expected: PCloudContentChecksum? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        guard let size = entry.byteCount, size <= UInt64(maximum) else { throw PCloudRESTFailure.changed }
        let (request, checksum) = try await checkedContentRequest(entry, beneath: trail, requiring: expected, confirming: current)
        let bytes = try await receiveCheckedCurrentContent(request, exactly: Int(size), checksum: checksum)
        try await checkContentSource(entry, beneath: trail, checksum: checksum, confirming: current)
        return bytes
    }

    func stageDownload(_ entry: PCloudRESTListedItem, from page: PCloudRESTFolderPage, in stateDirectory: URL,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?)
        async throws -> ProviderStagedTransferBody {
        guard let size = entry.byteCount, let length = Int(exactly: size), PCloudRESTSession.stagedDownloadSizes.contains(length)
        else { throw PCloudRESTFailure.responseLimit }
        let trail = page.location.trail
        let (request, checksum) = try await checkedContentRequest(entry, beneath: trail, requiring: nil, confirming: current)
        return try await receiveStagedContent(request, exactly: length, in: stateDirectory, sha1: checksum.sha1,
            sha256: checksum.sha256, confirming: current, progress: progress) {
                try await checkContentSource(entry, beneath: trail, checksum: checksum, confirming: current)
            }
    }

    private func receiveStagedContent(_ request: URLRequest, exactly length: Int, in stateDirectory: URL,
        sha1: String, sha256: String?, confirming current: @escaping @MainActor @Sendable () -> Bool,
        progress: (@Sendable (Int, Int) async -> Void)?, revalidatingSource: () async throws -> Void)
        async throws -> ProviderStagedTransferBody {
        let spool = try await ProviderTransferSpool.openPCloudDownload(in: stateDirectory, expectedBytes: length, sha1: sha1)
        do {
            guard await current() else { throw PCloudRESTFailure.changed }
            try await receive(request, length, { reply in
                try Self.verifyContentStream(reply, length: length)
            }, { chunk, offset in
                try Task.checkCancellation()
                try await spool.append(chunk, offset: offset)
                let received = offset + chunk.count
                if received == length || received >> 20 != offset >> 20 {
                    guard await current() else { throw PCloudRESTFailure.changed }
                    await progress?(received, length)
                }
            })
            let body = try await spool.seal(expectedSHA256: sha256)
            try await revalidatingSource()
            return body
        } catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    private static func verifyContentStream(_ reply: BoundedProviderHTTPS.Reply, length: Int) throws {
        guard reply.status == 200, reply.headers["Content-Range"] == nil,
              reply.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) != false,
              reply.headers["Content-Length"].map({ $0 == String(length) }) != false
        else { throw PCloudRESTFailure.unexpectedReply }
    }

    private func checkedContentRequest(_ entry: PCloudRESTListedItem, beneath trail: [PCloudFolderLocation.Directory],
        requiring expected: PCloudContentChecksum?, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> (URLRequest, PCloudContentChecksum) {
        guard let id = entry.fileID, let parent = trail.last, entry.parentFolderID == parent.id
        else { throw PCloudRESTFailure.changed }
        try await checkAccount()
        try await checkAncestorRoute(trail)
        let before = try await checkedFileChecksum(entry)
        guard expected.map({ $0 == before }) != false, await current() else { throw PCloudRESTFailure.changed }
        let link: PCloudContentLink = try await get(.getfilelink, query: [.init(name: "fileid", value: String(id)),
            .init(name: "forcedownload", value: "1"), .init(name: "skipfilename", value: "1")], limit: 16 << 10)
        guard await current() else { throw PCloudRESTFailure.changed }
        return (try link.request(), before)
    }

    private func checkContentSource(_ entry: PCloudRESTListedItem, beneath trail: [PCloudFolderLocation.Directory],
        checksum: PCloudContentChecksum, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        try await checkAccount()
        try await checkAncestorRoute(trail)
        guard try await checkedFileChecksum(entry) == checksum, await current() else { throw PCloudRESTFailure.changed }
        try Task.checkCancellation()
    }

    func checkedFileChecksum(_ entry: PCloudRESTListedItem) async throws -> PCloudContentChecksum {
        guard let id = entry.fileID else { throw PCloudRESTFailure.changed }
        let answer: ChecksumReply = try await get(.checksumfile,
            query: [.init(name: "fileid", value: String(id))], limit: 32 << 10)
        guard entry.matchesFile(answer.item) else { throw PCloudRESTFailure.changed }
        guard answer.checksum.isSupported(in: region) else { throw PCloudRESTFailure.unexpectedReply }
        return answer.checksum
    }

    func receivePrivateContent(_ request: URLRequest, exactly size: Int) async throws -> Data {
        let payload = try await perform(request, limit: size)
        guard payload.status == 200, payload.body.count == size else { throw PCloudRESTFailure.unexpectedReply }
        return payload.body
    }

    private func receiveCheckedCurrentContent(_ request: URLRequest, exactly size: Int, checksum: PCloudContentChecksum) async throws -> Data {
        let bytes = try await receivePrivateContent(request, exactly: size)
        guard checksum.matches(bytes, in: region) else { throw PCloudRESTFailure.unexpectedReply }
        return bytes
    }
}


@_spi(ApplicationOwnership)
public enum PCloudRESTRevisionTextFailure: Error, Equatable, Sendable {
    case checksumUnavailable
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFileRevision: Identifiable, Equatable, Sendable, CustomReflectable {
    public let id: UInt64
    public let byteCount: UInt64
    /// An opaque provider content hash.
    public let contentHash: UInt64
    public let created: String
    public var canDownload: Bool { byteCount <= UInt64(PCloudRESTSession.maximumSingleDownloadBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTRevisionHistory: Sendable, CustomReflectable {
    public var fileName: String { source.file.name }
    public var canReadCurrentText: Bool {
        source.file.byteCount.map { $0 <= UInt64(PCloudRESTSession.maximumEditorDraftBytes) } == true
    }
    public let revisions: [PCloudRESTFileRevision]
    fileprivate let source: PCloudRESTRevisionSource
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// Binds the selected revision metadata to a single account, connection and displayed file visit.
@_spi(ApplicationOwnership)
public struct PCloudRESTRevisionWitness: Sendable, CustomReflectable {
    public var fileID: UInt64 { source.fileID }
    public let revision: PCloudRESTFileRevision
    fileprivate let source: PCloudRESTRevisionSource
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

fileprivate struct PCloudRESTRevisionSource: Sendable {
    let pageID: UUID
    let location: PCloudFolderLocation
    let region: PCloudRESTRegion
    let userID: UInt64
    let fileID: UInt64
    let file: PCloudRESTListedItem

    init(page: PCloudRESTFolderPage, file: PCloudRESTListedItem, fileID: UInt64) {
        pageID = page.id
        location = page.location
        region = page.region
        userID = page.userID
        self.fileID = fileID
        self.file = file
    }

    func matches(_ page: PCloudRESTFolderPage) -> Bool {
        pageID == page.id && location == page.location && region == page.region && userID == page.userID
            && page.items.contains(where: { $0.matchesFile(file) })
    }
}

extension PCloudRESTSession {
    @_spi(ApplicationOwnership)
    public func revisionHistory(for itemID: String, in expected: PCloudRESTFolderPage) async throws -> PCloudRESTRevisionHistory {
        let (client, shown) = try checkedPage(expected)
        guard let file = shown.items.first(where: { $0.id == itemID }), let fileID = file.fileID
        else { throw PCloudRESTFailure.changed }
        let source = PCloudRESTRevisionSource(page: shown, file: file, fileID: fileID)
        let revisions = try await readCheckedRevisions(source, client: client)
        _ = try checkedPage(shown)
        return .init(revisions: revisions, source: source)
    }

    @_spi(ApplicationOwnership)
    public func checkRevision(_ revisionID: UInt64, from history: PCloudRESTRevisionHistory,
                              in expected: PCloudRESTFolderPage) async throws -> PCloudRESTRevisionWitness {
        let (client, shown) = try checkedPage(expected)
        guard history.source.matches(shown), let selected = history.revisions.first(where: { $0.id == revisionID })
        else { throw PCloudRESTFailure.changed }
        let revisions = try await readCheckedRevisions(history.source, client: client)
        _ = try checkedPage(shown)
        guard revisions.contains(selected) else { throw PCloudRESTFailure.changed }
        return .init(revision: selected, source: history.source)
    }

    @_spi(ApplicationOwnership)
    public func readRevisionText(_ revisionID: UInt64, from history: PCloudRESTRevisionHistory, in expected: PCloudRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> TextDocumentValue {
        let (client, shown) = try checkedPage(expected)
        guard history.source.matches(shown), let revision = history.revisions.first(where: { $0.id == revisionID })
        else { throw PCloudRESTFailure.changed }
        guard revision.byteCount <= UInt64(Self.maximumEditorDraftBytes) else { throw PCloudRESTFailure.responseLimit }
        let contents = try await run {
            let bytes = try await client.readCheckedRevisionBytes(revision, from: history.source, confirming: current)
            do { return try TextDocumentValue.original(bytes) }
            catch { throw PCloudRESTEditorDraftFailure.unsupportedText }
        }
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        return contents
    }

    @_spi(ApplicationOwnership)
    public func compareRevisionText(_ revisionID: UInt64, from history: PCloudRESTRevisionHistory, in expected: PCloudRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> TextComparisonDocuments {
        let (client, shown) = try checkedPage(expected)
        guard history.source.matches(shown), let revision = history.revisions.first(where: { $0.id == revisionID })
        else { throw PCloudRESTFailure.changed }
        guard history.canReadCurrentText, let size = history.source.file.byteCount,
              revision.byteCount <= UInt64(Self.maximumEditorDraftBytes) else { throw PCloudRESTFailure.responseLimit }
        let pair = try await run {
            try await client.readRevisionComparison(revision, from: history.source, currentLength: Int(size), confirming: current)
        }
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        return pair
    }

    @_spi(ApplicationOwnership)
    public func prepareRevisionDownload(_ revisionID: UInt64, from history: PCloudRESTRevisionHistory, in expected: PCloudRESTFolderPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan {
        let (client, shown) = try checkedPage(expected)
        guard history.source.matches(shown), let revision = history.revisions.first(where: { $0.id == revisionID })
        else { throw PCloudRESTFailure.changed }
        guard revision.canDownload else { throw PCloudRESTFailure.responseLimit }
        let needsStaging = Self.stagedDownloadSizes.contains(Int(revision.byteCount))
        guard !needsStaging || stateDirectory != nil else { throw PCloudRESTFailure.downloadStagingUnavailable }
        let source = history.source
        return try await prepareCheckedDownload(in: shown, to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            confirming: current) {
                if needsStaging, let stateDirectory {
                    let body = try await client.stageRevisionDownload(revision, from: source, in: stateDirectory,
                        confirming: current, progress: receivedBytes)
                    return CloudDownloadProducer(staged: body, access: access)
                }
                let bytes = try await client.readCheckedRevisionBytes(revision, from: source, confirming: current)
                return CloudDownloadProducer(body: bytes, access: access)
            }
    }

    private func readCheckedRevisions(_ source: PCloudRESTRevisionSource, client: PCloudRESTClient)
        async throws -> [PCloudRESTFileRevision] {
        return try await run { try await client.readCheckedRevisions(source) }
    }
}

private extension PCloudRESTClient {
    private struct RevisionReply: Decodable {
        let file: PCloudRESTListedItem
        let revisions: [Revision]

        private enum CodingKeys: String, CodingKey { case metadata, revisions }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            file = try values.decode(Metadata.self, forKey: .metadata).listedItem()
            revisions = try values.decode([Revision].self, forKey: .revisions)
        }
    }

    private struct Revision: Decodable {
        let value: PCloudRESTFileRevision
        let sha1: String?

        private enum CodingKeys: String, CodingKey {
            case id = "revisionid"
            case byteCount = "size"
            case hash, created, sha1
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            let id = try fields.decode(UInt64.self, forKey: .id)
            let byteCount = try fields.decode(UInt64.self, forKey: .byteCount)
            let created = try fields.decode(String.self, forKey: .created)
            guard id > 0, (1...96).contains(created.utf8.count), created.utf8.first != 32, created.utf8.last != 32,
                  created.utf8.allSatisfy({ (32...126).contains($0) })
            else { throw PCloudRESTFailure.unexpectedReply }
            let contentHash: UInt64
            if let numeric = try? fields.decode(UInt64.self, forKey: .hash) {
                contentHash = numeric
            } else {
                let decimal = try fields.decode(String.self, forKey: .hash)
                guard decimal.utf8.count <= 20, let numeric = UInt64(decimal), String(numeric) == decimal
                else { throw PCloudRESTFailure.unexpectedReply }
                contentHash = numeric
            }
            value = .init(id: id, byteCount: byteCount, contentHash: contentHash, created: created)
            sha1 = try? fields.decode(String.self, forKey: .sha1)
        }
    }

    func readCheckedRevisions(_ source: PCloudRESTRevisionSource) async throws -> [PCloudRESTFileRevision] {
        try await readRevisionCatalogue(source, includingChecksums: false).map(\.value)
    }

    func readCheckedRevisionBytes(_ revision: PCloudRESTFileRevision, from source: PCloudRESTRevisionSource,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        guard revision.byteCount <= UInt64(PCloudRESTSession.maximumDownloadBytes) else { throw PCloudRESTFailure.responseLimit }
        let (request, sha1) = try await checkedRevisionContentRequest(revision, from: source, confirming: current)
        let bytes = try await receiveCheckedRevisionContent(request, exactly: Int(revision.byteCount), sha1: sha1)
        try await checkRevisionContentSource(revision, from: source, sha1: sha1, confirming: current)
        return bytes
    }

    func readRevisionComparison(_ revision: PCloudRESTFileRevision, from source: PCloudRESTRevisionSource, currentLength: Int,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> TextComparisonDocuments {
        let (savedRequest, sha1) = try await checkedRevisionContentRequest(revision, from: source, confirming: current)
        let saved = try await receiveCheckedRevisionContent(savedRequest, exactly: Int(revision.byteCount), sha1: sha1)
        let left: TextDocumentValue
        do { left = try .original(saved) }
        catch { throw PCloudRESTEditorDraftFailure.unsupportedText }
        guard await current() else { throw PCloudRESTFailure.changed }
        let trail = source.location.trail
        let (liveRequest, checksum) = try await checkedContentRequest(source.file, beneath: trail, requiring: nil, confirming: current)
        let live = try await receiveCheckedCurrentContent(liveRequest, exactly: currentLength, checksum: checksum)
        let right: TextDocumentValue
        do { right = try .original(live) }
        catch { throw PCloudRESTEditorDraftFailure.unsupportedText }
        try await checkRevisionContentSource(revision, from: source, sha1: sha1, confirming: current)
        try await checkContentSource(source.file, beneath: trail, checksum: checksum, confirming: current)
        return .init(left: left, right: right)
    }

    private func receiveCheckedRevisionContent(_ request: URLRequest, exactly size: Int, sha1: String) async throws -> Data {
        let bytes = try await receivePrivateContent(request, exactly: size)
        guard PCloudContentChecksum.matchesSHA1(sha1, bytes: bytes) else { throw PCloudRESTFailure.unexpectedReply }
        return bytes
    }

    func stageRevisionDownload(_ revision: PCloudRESTFileRevision, from source: PCloudRESTRevisionSource, in stateDirectory: URL,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?)
        async throws -> ProviderStagedTransferBody {
        guard let length = Int(exactly: revision.byteCount), PCloudRESTSession.stagedDownloadSizes.contains(length)
        else { throw PCloudRESTFailure.responseLimit }
        let (request, sha1) = try await checkedRevisionContentRequest(revision, from: source, confirming: current)
        return try await receiveStagedContent(request, exactly: length, in: stateDirectory, sha1: sha1, sha256: nil,
            confirming: current, progress: progress) {
                try await checkRevisionContentSource(revision, from: source, sha1: sha1, confirming: current)
            }
    }

    private func checkedRevisionContentRequest(_ revision: PCloudRESTFileRevision, from source: PCloudRESTRevisionSource,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> (URLRequest, String) {
        guard await current() else { throw PCloudRESTFailure.changed }
        let before = try await checkedRevisionSHA1(revision, from: source)
        guard await current() else { throw PCloudRESTFailure.changed }
        let link: PCloudContentLink = try await get(.getfilelink, query: [
            .init(name: "fileid", value: String(source.fileID)), .init(name: "revisionid", value: String(revision.id)),
            .init(name: "forcedownload", value: "1"), .init(name: "skipfilename", value: "1")], limit: 16 << 10)
        guard await current() else { throw PCloudRESTFailure.changed }
        return (try link.request(), before)
    }

    private func checkRevisionContentSource(_ revision: PCloudRESTFileRevision, from source: PCloudRESTRevisionSource,
        sha1: String, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        guard await current(), try await checkedRevisionSHA1(revision, from: source) == sha1, await current()
        else { throw PCloudRESTFailure.changed }
        try Task.checkCancellation()
    }

    func checkedRevisionSHA1(_ revision: PCloudRESTFileRevision, from source: PCloudRESTRevisionSource) async throws -> String {
        let rows = try await readRevisionCatalogue(source, includingChecksums: true)
        guard let row = rows.first(where: { $0.value == revision }) else { throw PCloudRESTFailure.changed }
        guard let sha1 = row.sha1, PCloudContentChecksum.isValidSHA1(sha1) else {
            throw PCloudRESTRevisionTextFailure.checksumUnavailable
        }
        return sha1
    }

    private func readRevisionCatalogue(_ source: PCloudRESTRevisionSource, includingChecksums: Bool) async throws -> [Revision] {
        guard source.location.connectionID == connectionID, source.region == region, source.userID == userID,
              let parentID = source.file.parentFolderID, parentID == source.location.trail.last?.id
        else { throw PCloudRESTFailure.changed }
        try await checkRevisionSource(source, parentID: parentID)
        var query = [URLQueryItem(name: "fileid", value: String(source.fileID))]
        // The pCloud sync client requests each revision's SHA-1 with this option.
        if includingChecksums { query.append(.init(name: "showchecksums", value: "1")) }
        let reply: RevisionReply = try await get(.listrevisions, query: query, limit: 192 << 10)
        guard reply.file.matchesFile(source.file) else { throw PCloudRESTFailure.changed }
        guard reply.revisions.count <= 128 else { throw PCloudRESTFailure.responseLimit }
        guard Set(reply.revisions.map(\.value.id)).count == reply.revisions.count else { throw PCloudRESTFailure.unexpectedReply }
        try await checkRevisionSource(source, parentID: parentID)
        return reply.revisions
    }

    private func checkRevisionSource(_ source: PCloudRESTRevisionSource, parentID: UInt64) async throws {
        try await checkAccount()
        let ancestors = Array(source.location.trail.dropLast())
        try await checkAncestorRoute(ancestors)
        let folder = try await listFolder(parentID, beneath: ancestors)
        guard folder.location == source.location, folder.items.contains(where: { $0.matchesFile(source.file) })
        else { throw PCloudRESTFailure.changed }
        let current = try await statFile(source.fileID)
        guard current.matchesFile(source.file) else { throw PCloudRESTFailure.changed }
    }
}

extension PCloudRESTSession {
    public static func validNewFolderName(_ name: String) -> Bool { PCloudFolderCreationRules.validName(name) }

    public func prepareFolderCreation(named name: String, in expected: PCloudRESTFolderPage) async throws -> PCloudRESTFolderCreateOffer {
        let (client, page) = try checkedPage(expected)
        guard page.canOfferFolderCreation, let parent = PCloudFolderCreateParent(page.folder)
        else { throw PCloudRESTFolderCreateFailure.unavailable }
        guard PCloudFolderCreationRules.validName(name) else { throw PCloudRESTFolderCreateFailure.invalidName }
        try await run { try await client.requireFreeFolderName(name, under: parent) }
        _ = try checkedPage(page)
        let offer = PCloudRESTFolderCreateOffer(id: UUID(), pageID: page.id, account: client.folderCreateAccount,
                                                parent: parent, name: name)
        issuedFolderCreate = offer.id
        return offer
    }

    public func createFolder(_ offer: PCloudRESTFolderCreateOffer, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFolderCreateHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> PCloudRESTFolderCreateOutcome {
        try await createFolder(offer, in: expected, history: history, validatingSource: nil, confirming: current)
    }

    private func createFolder(_ offer: PCloudRESTFolderCreateOffer, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFolderCreateHistory, validatingSource: (@Sendable () async throws -> Void)?,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTFolderCreateOutcome {
        let (client, page) = try checkedPage(expected)
        guard page.canOfferFolderCreation else { throw PCloudRESTFolderCreateFailure.unavailable }
        guard issuedFolderCreate == offer.id, offer.pageID == page.id, offer.account == client.folderCreateAccount,
              offer.parent.matches(page.folder) else { throw PCloudRESTFolderCreateFailure.changed }
        guard !slot.isBusy else { throw PCloudRESTFailure.busy }
        issuedFolderCreate = nil
        return try await run(deliveringSettlement: true) {
            guard await current() else { return .notSubmitted(nil) }
            let intent = PCloudFolderCreateIntent(version: 1, id: UUID(), account: offer.account, parent: offer.parent,
                                                   nameBytes: Data(offer.name.utf8))
            let held = try await history.add(intent)
            defer { withExtendedLifetime(held) {} }
            let review = PCloudRESTFolderCreateReview(intent: held.intent)
            let request: URLRequest
            do {
                try await client.requireFreeFolderName(held.intent.name, under: held.intent.parent)
                try await validatingSource?()
                try await history.revalidate(held)
                request = try client.makeFolderCreationRequest(held.intent)
                guard await current() else { return .notSubmitted(await history.retireIfPossible(held)) }
                try Task.checkCancellation()
            } catch PCloudRESTFolderCreateFailure.nameInUse {
                return .nameInUse(await history.retireIfPossible(held))
            } catch is CancellationError {
                return .notSubmitted(await history.retireIfPossible(held))
            } catch {
                if let review = await history.retireIfPossible(held) { return .notSubmitted(review) }
                throw error
            }

            // One submission after durable custody. A possible lost result
            // remains reviewable and the receipt grants no second POST.
            do {
                switch try await client.submitFolderCreation(request, intent: held.intent) {
                case .nameInUse: return .nameInUse(await history.retireIfPossible(held))
                case .uncertain: return .needsReview(review)
                case .created(let acknowledged):
                    try Task.checkCancellation()
                    let verified = try await client.verifyCreatedFolder(acknowledged, intent: held.intent)
                    try await history.revalidate(held)
                    try Task.checkCancellation()
                    return .verified(verified, pendingReview: await history.retireIfPossible(held))
                }
            } catch { return .needsReview(review) }
        }
    }

    public func pendingFolderCreations(in expected: PCloudRESTFolderPage,
                                      history: PCloudRESTFolderCreateHistory) async throws -> [PCloudRESTFolderCreateReview] {
        let (client, shown) = try checkedPage(expected)
        let found = try await history.pending(account: client.folderCreateAccount)
        _ = try checkedPage(shown)
        return found
    }

    public func checkFolderCreation(_ review: PCloudRESTFolderCreateReview, in expected: PCloudRESTFolderPage,
                                      history: PCloudRESTFolderCreateHistory) async throws -> PCloudRESTFolderCreateStatus {
        let (client, shown) = try checkedPage(expected)
        guard client.folderCreateAccount == review.intent.account else { throw PCloudRESTFolderCreateFailure.changed }
        let result: PCloudRESTFolderCreateStatus = try await run {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            let present = try await client.observesFolderName(held.intent.name, under: held.intent.parent)
            try await history.revalidate(held)
            return present ? .namePresent : .nameNotObserved
        }
        _ = try checkedPage(shown)
        return result
    }

    public func forgetFolderCreation(_ review: PCloudRESTFolderCreateReview, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFolderCreateHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (client, _) = try checkedPage(expected)
        guard client.folderCreateAccount == review.intent.account else { throw PCloudRESTFolderCreateFailure.changed }
        try await run(deliveringSettlement: true) {
            guard await current() else { throw PCloudRESTFolderCreateFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw PCloudRESTFolderCreateFailure.changed }
            try await history.retire(held)
        }
    }
}

private extension PCloudRESTClient {
    enum FolderCreationReply { case created(PCloudRESTListedItem), nameInUse, uncertain }

    var folderCreateAccount: Data { PCloudFolderCreationRules.account(region: region, userID: userID) }

    func requireFreeFolderName(_ name: String, under parent: PCloudFolderCreateParent) async throws {
        guard allowsFolderCreation else { throw PCloudRESTFolderCreateFailure.unavailable }
        guard try await matchingFolderNames(name, under: parent, requiringWrite: true).isEmpty
        else { throw PCloudRESTFolderCreateFailure.nameInUse }
    }

    func observesFolderName(_ name: String, under parent: PCloudFolderCreateParent) async throws -> Bool {
        let names = try await matchingFolderNames(name, under: parent, requiringWrite: false)
        return !names.isEmpty
    }

    private func matchingFolderNames(_ name: String, under parent: PCloudFolderCreateParent,
                                     requiringWrite: Bool) async throws -> [Metadata] {
        try await checkAccount()
        let (folder, inventory) = try await folderInventory(parent.id, beneath: parent.parentID, ownedOnly: false)
        guard parent.matches(folder), !requiringWrite || inventory.item.cancreate != false,
              Set(inventory.contents.map(\.id)).count == inventory.contents.count,
              inventory.contents.allSatisfy({ $0.parentfolderid == parent.id && $0.isdeleted == nil })
        else { throw PCloudRESTFolderCreateFailure.changed }
        return inventory.contents.filter { $0.name.utf8.elementsEqual(name.utf8) }
    }

    func makeFolderCreationRequest(_ intent: PCloudFolderCreateIntent) throws -> URLRequest {
        try intent.validate()
        guard allowsFolderCreation, intent.account == folderCreateAccount else { throw PCloudRESTFolderCreateFailure.changed }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let leaf = intent.name.addingPercentEncoding(withAllowedCharacters: unreserved)
        else { throw PCloudRESTFolderCreateFailure.invalidName }
        var request = try makeRequest("createfolder")
        request.httpMethod = "POST"
        request.httpBody = Data("folderid=\(intent.parent.id)&name=\(leaf)".utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        return request
    }

    func submitFolderCreation(_ request: URLRequest, intent: PCloudFolderCreateIntent) async throws -> FolderCreationReply {
        let reply = try await perform(request, limit: 32 << 10)
        let decoder = JSONDecoder()
        guard [200, 409].contains(reply.status), let status = try? decoder.decode(Status.self, from: reply.body)
        else { return .uncertain }
        if status.result == 2004 {
            return reply.headers["X-Error"].map({ $0 == "2004" }) != false ? .nameInUse : .uncertain
        }
        guard reply.status == 200, status.result == 0, reply.headers["X-Error"] == nil,
              let entry = try? decoder.decode(ItemReply.self, from: reply.body).metadata.listedItem(),
              let id = entry.folderID, id > 0, id != intent.parent.id, entry.parentFolderID == intent.parent.id,
              Data(entry.name.utf8) == intent.nameBytes else { return .uncertain }
        return .created(entry)
    }

    func verifyCreatedFolder(_ acknowledged: PCloudRESTListedItem, intent: PCloudFolderCreateIntent) async throws
        -> PCloudRESTListedItem {
        guard let id = acknowledged.folderID else { throw PCloudRESTFolderCreateFailure.changed }
        try await checkAccount()
        let (child, _) = try await folderInventory(id, beneath: intent.parent.id, ownedOnly: true)
        let names = try await matchingFolderNames(intent.name, under: intent.parent, requiringWrite: false)
        guard child.matchesLocation(acknowledged), names.count == 1,
              let named = try names.first?.listedItem(), named.matchesLocation(child)
        else { throw PCloudRESTFolderCreateFailure.changed }
        return child
    }
}

extension PCloudRESTSession {
    public static func acceptsFolderRenameName(_ name: String, differingFrom original: String) -> Bool {
        PCloudFolderCreationRules.validName(name) && PCloudFileUploadName.alias(name) != PCloudFileUploadName.alias(original)
    }

    public func prepareEmptyFolderRename(_ itemID: String, named name: String, in expected: PCloudRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTFolderRenameOffer {
        let (client, shown) = try checkedPage(expected)
        guard let item = shown.folderRenameSource(itemID), let folderID = item.folderID,
              let parent = PCloudFolderCreateParent(shown.folder) else { throw PCloudRESTFolderRenameFailure.unavailable }
        guard Self.acceptsFolderRenameName(name, differingFrom: item.name)
        else { throw PCloudRESTFolderRenameFailure.invalidName }
        let intent = PCloudFolderRenameIntent(version: 1, id: UUID(), account: client.folderCreateAccount, parent: parent,
            folderID: folderID, oldNameBytes: Data(item.name.utf8), newNameBytes: Data(name.utf8), modified: item.modified)
        try intent.validate()
        try await run {
            guard await current() else { throw PCloudRESTFailure.changed }
            try await client.requireEmptyFolderBeforeRename(intent)
        }
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        issuedFolderRename = intent.id
        return .init(pageID: shown.id, intent: intent)
    }

    public func renameEmptyFolder(_ offer: PCloudRESTFolderRenameOffer, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFolderRenameHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> PCloudRESTFolderRenameOutcome {
        let (client, shown) = try checkedPage(expected)
        let intent = offer.intent
        guard shown.canOfferFolderCreation else { throw PCloudRESTFolderRenameFailure.unavailable }
        guard issuedFolderRename == intent.id, shown.id == offer.pageID, intent.account == client.folderCreateAccount,
              intent.parent.matches(shown.folder) else { throw PCloudRESTFailure.changed }
        guard !slot.isBusy else { throw PCloudRESTFailure.busy }
        issuedFolderRename = nil
        return try await run(deliveringSettlement: true) {
            guard await current() else { return .notSubmitted(nil) }
            let held = try await history.add(intent)
            defer { withExtendedLifetime(held) {} }
            let review = PCloudRESTFolderRenameReview(intent: intent)
            let request: URLRequest
            do {
                request = try client.makeFolderRenameRequest(intent)
                try await client.requireEmptyFolderBeforeRename(intent)
                try await history.revalidate(held)
                guard await current() else { return .notSubmitted(await history.retireIfPossible(held)) }
                try Task.checkCancellation()
            } catch PCloudRESTFolderRenameFailure.nameInUse {
                return .nameInUse(await history.retireIfPossible(held))
            } catch is CancellationError {
                return .notSubmitted(await history.retireIfPossible(held))
            } catch {
                if let review = await history.retireIfPossible(held) { return .notSubmitted(review) }
                throw error
            }
            do {
                guard let acknowledged = try await client.submitFolderRename(request, intent: intent) else {
                    return .nameInUse(await history.retireIfPossible(held))
                }
                try Task.checkCancellation()
                guard let observed = try await client.observeRenamedFolder(intent), observed.empty,
                      intent.matches(observed.item, named: intent.newName), observed.item.modified == acknowledged.modified
                else { return .needsReview(review) }
                try await history.revalidate(held)
                try Task.checkCancellation()
                return .renamed(observed.item, pendingReview: await history.retireIfPossible(held))
            } catch { return .needsReview(review) }
        }
    }

    public func pendingFolderRenames(in expected: PCloudRESTFolderPage,
        history: PCloudRESTFolderRenameHistory) async throws -> [PCloudRESTFolderRenameReview] {
        let (client, shown) = try checkedPage(expected)
        let records = try await history.pending(account: client.folderCreateAccount)
        _ = try checkedPage(shown)
        return records
    }

    public func checkFolderRename(_ review: PCloudRESTFolderRenameReview, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFolderRenameHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> PCloudRESTFolderRenameStatus {
        let (client, shown) = try checkedPage(expected)
        guard review.intent.account == client.folderCreateAccount else { throw PCloudRESTFailure.changed }
        let status: PCloudRESTFolderRenameStatus = try await run {
            guard await current() else { throw PCloudRESTFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            let observed = try await client.observeRenamedFolder(review.intent)
            try await history.revalidate(held)
            guard await current() else { throw PCloudRESTFailure.changed }
            guard let observed else { return .unconfirmed }
            return review.intent.matches(observed.item, named: review.newName) ? .newName : .originalName
        }
        _ = try checkedPage(shown)
        return status
    }

    public func forgetFolderRename(_ review: PCloudRESTFolderRenameReview, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFolderRenameHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (client, _) = try checkedPage(expected)
        guard review.intent.account == client.folderCreateAccount else { throw PCloudRESTFailure.changed }
        try await run(deliveringSettlement: true) {
            guard await current() else { throw PCloudRESTFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw PCloudRESTFailure.changed }
            try await history.retire(held)
        }
    }
}

private extension PCloudRESTClient {
    private func renameSiblings(_ intent: PCloudFolderRenameIntent, requiringWrite: Bool) async throws -> [Metadata] {
        try await checkAccount()
        let (parent, listing) = try await folderInventory(intent.parent.id, beneath: intent.parent.parentID,
                                                          ownedOnly: false, showingDeleted: true)
        guard intent.parent.matches(parent), !requiringWrite || listing.item.cancreate != false,
              Set(listing.contents.map(\.id)).count == listing.contents.count,
              listing.contents.allSatisfy({ $0.parentfolderid == intent.parent.id }) else { throw PCloudRESTFailure.changed }
        return listing.contents
    }

    private func checkedRenameFolder(_ intent: PCloudFolderRenameIntent, listed: PCloudRESTListedItem) async throws
        -> (item: PCloudRESTListedItem, empty: Bool) {
        let (folder, listing) = try await folderInventory(intent.folderID, beneath: intent.parent.id,
                                                          ownedOnly: false, showingDeleted: true)
        guard folder.matchesLocation(listed), folder.modified == listed.modified else { throw PCloudRESTFailure.changed }
        return (folder, listing.contents.isEmpty)
    }

    func requireEmptyFolderBeforeRename(_ intent: PCloudFolderRenameIntent) async throws {
        guard allowsFolderCreation, intent.account == folderCreateAccount else { throw PCloudRESTFolderRenameFailure.unavailable }
        let siblings = try await renameSiblings(intent, requiringWrite: true)
        let targetName = PCloudFileUploadName.alias(intent.newName)
        guard !siblings.contains(where: { PCloudFileUploadName.alias($0.name) == targetName })
        else { throw PCloudRESTFolderRenameFailure.nameInUse }
        guard let row = siblings.first(where: { $0.folderid == intent.folderID }),
              let listed = try? row.listedItem(), intent.matches(listed, named: intent.oldName),
              listed.modified == intent.modified else { throw PCloudRESTFailure.changed }
        guard try await checkedRenameFolder(intent, listed: listed).empty else { throw PCloudRESTFolderRenameFailure.notEmpty }
    }

    func observeRenamedFolder(_ intent: PCloudFolderRenameIntent) async throws -> (item: PCloudRESTListedItem, empty: Bool)? {
        let siblings = try await renameSiblings(intent, requiringWrite: false)
        guard let row = siblings.first(where: { $0.folderid == intent.folderID }), let listed = try? row.listedItem(),
              intent.matches(listed, named: intent.newName) || intent.matches(listed, named: intent.oldName)
        else { return nil }
        let name = PCloudFileUploadName.alias(listed.name)
        guard siblings.filter({ PCloudFileUploadName.alias($0.name) == name }).count == 1 else { return nil }
        return try await checkedRenameFolder(intent, listed: listed)
    }

    func makeFolderRenameRequest(_ intent: PCloudFolderRenameIntent) throws -> URLRequest {
        try intent.validate()
        guard allowsFolderCreation, intent.account == folderCreateAccount else { throw PCloudRESTFolderRenameFailure.unavailable }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard let name = intent.newName.addingPercentEncoding(withAllowedCharacters: unreserved)
        else { throw PCloudRESTFolderRenameFailure.invalidName }
        var request = try makeRequest("renamefolder")
        request.httpMethod = "POST"
        // Send only the new name, keeping the operation scoped to Rename.
        request.httpBody = Data("folderid=\(intent.folderID)&toname=\(name)".utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        return request
    }

    func submitFolderRename(_ request: URLRequest, intent: PCloudFolderRenameIntent) async throws -> PCloudRESTListedItem? {
        let reply = try await perform(request, limit: 32 << 10)
        let decoder = JSONDecoder()
        let status = try decoder.decode(Status.self, from: reply.body)
        guard let fields = try JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
        else { throw PCloudRESTFailure.unexpectedReply }
        if [200, 409].contains(reply.status), status.result == 2004, reply.headers["X-Error"].map({ $0 == "2004" }) != false,
           Set(fields.keys).isSubset(of: ["result", "error"]) { return nil }
        guard reply.status == 200, status.result == 0, reply.headers["X-Error"] == nil,
              fields["deletedfileid"] == nil, let metadata = fields["metadata"] as? [String: Any],
              metadata["deletedfileid"] == nil else { throw PCloudRESTFailure.unexpectedReply }
        let folder = try decoder.decode(ItemReply.self, from: reply.body).metadata.listedItem()
        guard intent.matches(folder, named: intent.newName) else { throw PCloudRESTFailure.unexpectedReply }
        return folder
    }
}

extension PCloudRESTSession {
    public static let maximumEditorDraftBytes = 64 << 10

    public static func acceptsFileUploadName(_ name: String) -> Bool { PCloudFileUploadName.isValidRequest(name) }

    public static func acceptsFileCopyName(_ name: String, differingFrom original: String) -> Bool {
        acceptsFileUploadName(name) && !PCloudFileUploadName.sameFamily(name, as: original)
            && !PCloudFileUploadName.sameFamily(original, as: name)
    }

    public func readEditorDraft(id: String, in expected: PCloudRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTEditorDraft {
        let (client, shown) = try checkedPage(expected)
        guard let file = shown.editorDraftFile(id) else { throw PCloudRESTFailure.changed }
        let contents = try await run {
            guard await current() else { throw PCloudRESTFailure.changed }
            let body = try await client.download(file, from: shown, maximum: Self.maximumEditorDraftBytes, confirming: current)
            do { return try TextDocumentValue.original(body) }
            catch { throw PCloudRESTEditorDraftFailure.unsupportedText }
        }
        guard await current() else { throw PCloudRESTFailure.changed }
        _ = try checkedPage(shown)
        return .init(contents: contents, file: file, pageID: shown.id, location: shown.location, account: client.fileUploadAccount)
    }

    public func readPreviewBytes(id: String, in expected: PCloudRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        let (client, shown) = try checkedPage(expected)
        guard let file = shown.downloadableFile(id, maximum: CloudDownloadProducer.maximumBufferedBytes) else {
            throw PCloudRESTFailure.changed
        }
        return try await run {
            guard await current() else { throw PCloudRESTFailure.changed }
            return try await client.download(file, from: shown, maximum: CloudDownloadProducer.maximumBufferedBytes, confirming: current)
        }
    }

    public func prepareFileUpload(_ source: PCloudRESTFileUploadSelection, named name: String,
                                  in expected: PCloudRESTFolderPage) throws -> PCloudRESTFileUploadOffer {
        try prepareFileUpload(.resident(source), named: name, in: expected)
    }

    public func prepareEmptyFile(named name: String, in expected: PCloudRESTFolderPage) throws -> PCloudRESTFileUploadOffer {
        try prepareFileUpload(.empty, named: name, in: expected)
    }

    public func prepareTextCopy(_ contents: TextDocumentValue, named name: String, of original: PCloudRESTEditorDraft,
        in expected: PCloudRESTFolderPage) throws -> PCloudRESTFileUploadOffer {
        try prepareFileUpload(.textCopy(contents, original: original), named: name, in: expected)
    }

    public func prepareDuplicateFile(_ itemID: String, named name: String,
        in expected: PCloudRESTFolderPage) throws -> PCloudRESTFileUploadOffer {
        let copy = try serverCopy(itemID, in: expected)
        guard copy.page.canOfferFileUpload else { throw PCloudRESTFileUploadFailure.unavailable }
        guard Self.acceptsFileCopyName(name, differingFrom: copy.file.name) else { throw PCloudRESTFileUploadFailure.invalidName }
        return try prepareFileUpload(.duplicate(copy), named: name, in: copy.page)
    }

    public func preparePaneCopy(_ itemID: String, from source: PCloudRESTSession, in sourcePage: PCloudRESTFolderPage,
        named name: String, to destination: PCloudRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTFileUploadOffer {
        let (_, shown) = try checkedPage(destination)
        guard source !== self, sourcePage.canCopyFile(itemID, to: shown), await current() else {
            throw PCloudRESTFileUploadFailure.changed
        }
        guard Self.acceptsFileUploadName(name) else { throw PCloudRESTFileUploadFailure.invalidName }
        let contents: PCloudRESTFileUploadContent
        if sourcePage.representsSameAccount(as: shown) {
            contents = .duplicate(try await source.serverCopy(itemID, in: sourcePage))
        } else {
            contents = .accountCopy(try await source.copySource(id: itemID, in: sourcePage, confirming: current))
        }
        guard await current() else { throw PCloudRESTFileUploadFailure.changed }
        return try prepareFileUpload(contents, named: name, in: shown)
    }

    private func serverCopy(_ itemID: String, in expected: PCloudRESTFolderPage) throws -> PCloudRESTFileCopySelection {
        let (_, shown) = try checkedPage(expected)
        guard let (file, bytes) = shown.serverCopyFile(itemID) else { throw PCloudRESTFileUploadFailure.unavailable }
        return .init(session: self, page: shown, file: file, byteCount: bytes, earlierVersion: nil)
    }

    fileprivate func requireCurrentFileCopy(_ copy: PCloudRESTFileCopySelection) throws {
        let (_, shown) = try checkedPage(copy.page)
        if let version = copy.earlierVersion {
            guard version.source.matches(shown) else { throw PCloudRESTFailure.changed }
            return
        }
        guard shown.serverCopyFile(copy.file.id)?.file.matchesFile(copy.file) == true else { throw PCloudRESTFailure.changed }
    }

    public func prepareRevisionCopy(_ revisionID: UInt64, from history: PCloudRESTRevisionHistory, named name: String,
        in expected: PCloudRESTFolderPage) throws -> PCloudRESTFileUploadOffer {
        let (_, shown) = try checkedPage(expected)
        let version = try Self.copyableVersion(revisionID, from: history, in: shown)
        guard Self.acceptsFileCopyName(name, differingFrom: history.fileName) else { throw PCloudRESTFileUploadFailure.invalidName }
        return try prepareFileUpload(.earlierVersion(version), named: name, in: shown)
    }

    public func preparePaneRevisionCopy(_ revisionID: UInt64, from history: PCloudRESTRevisionHistory,
        source: PCloudRESTSession, in sourcePage: PCloudRESTFolderPage, named name: String, to destination: PCloudRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTFileUploadOffer {
        let (_, shown) = try checkedPage(destination)
        guard source !== self, sourcePage.canCopyVersion(to: shown), await current() else {
            throw PCloudRESTFileUploadFailure.changed
        }
        guard Self.acceptsFileUploadName(name) else { throw PCloudRESTFileUploadFailure.invalidName }
        let copy = try await source.versionPaneCopy(revisionID, from: history, in: sourcePage)
        guard await current() else { throw PCloudRESTFileUploadFailure.changed }
        let contents: PCloudRESTFileUploadContent = sourcePage.representsSameAccount(as: shown) ? .duplicate(copy) : .accountVersionCopy(copy)
        return try prepareFileUpload(contents, named: name, in: shown)
    }

    private func versionPaneCopy(_ revisionID: UInt64, from history: PCloudRESTRevisionHistory,
        in expected: PCloudRESTFolderPage) throws -> PCloudRESTFileCopySelection {
        let (_, shown) = try checkedPage(expected)
        let version = try Self.copyableVersion(revisionID, from: history, in: shown)
        return .init(session: self, page: shown, file: version.source.file, byteCount: Int(version.revision.byteCount), earlierVersion: version)
    }

    private static func copyableVersion(_ revisionID: UInt64, from history: PCloudRESTRevisionHistory,
        in shown: PCloudRESTFolderPage) throws -> PCloudRESTRevisionWitness {
        guard history.source.matches(shown), let revision = history.revisions.first(where: { $0.id == revisionID })
        else { throw PCloudRESTFailure.changed }
        guard revision.byteCount <= UInt64(PCloudRESTFileUploadSelection.maximumBytes)
        else { throw PCloudRESTFileUploadFailure.tooLarge }
        return .init(revision: revision, source: history.source)
    }

    fileprivate func readPaneVersion(_ copy: PCloudRESTFileCopySelection,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        let (client, shown) = try checkedPage(copy.page)
        guard let version = copy.earlierVersion, version.source.matches(shown) else { throw PCloudRESTFailure.changed }
        let body = try await run { try await client.readCheckedRevisionBytes(version.revision, from: version.source, confirming: current) }
        try requireCurrentFileCopy(copy)
        return body
    }

    fileprivate func checkPaneVersion(_ copy: PCloudRESTFileCopySelection, matching bytes: Data) async throws {
        let (client, shown) = try checkedPage(copy.page)
        guard let version = copy.earlierVersion, version.source.matches(shown) else { throw PCloudRESTFailure.changed }
        let checksum = try await run { try await client.checkedRevisionSHA1(version.revision, from: version.source) }
        guard PCloudContentChecksum.matchesSHA1(checksum, bytes: bytes) else { throw PCloudRESTFileUploadFailure.changed }
        try requireCurrentFileCopy(copy)
    }

    private func prepareFileUpload(_ source: PCloudRESTFileUploadContent, named name: String,
        in expected: PCloudRESTFolderPage) throws -> PCloudRESTFileUploadOffer {
        let (client, shown) = try checkedPage(expected)
        guard source.isLocalFile ? shown.canUploadLocalFiles : shown.canOfferFileUpload,
              let parent = PCloudRecordedFolder(page: shown)
        else { throw PCloudRESTFileUploadFailure.unavailable }
        guard !slot.isBusy else { throw PCloudRESTFailure.busy }
        guard Self.acceptsFileUploadName(name) else { throw PCloudRESTFileUploadFailure.invalidName }
        if case .textCopy(let contents, let original) = source {
            guard original.account == client.fileUploadAccount, shown.showsOriginal(for: original)
            else { throw PCloudRESTFileUploadFailure.changed }
            guard Self.acceptsFileCopyName(name, differingFrom: original.name) else { throw PCloudRESTFileUploadFailure.invalidName }
            guard contents.format.encoding == .utf8, contents.encoded.count <= Self.maximumEditorDraftBytes,
                  let roundTrip = try? TextDocumentValue.original(contents.encoded),
                  roundTrip.text.utf8.elementsEqual(contents.text.utf8)
            else { throw PCloudRESTEditorDraftFailure.unsupportedText }
        }
        let offer = PCloudRESTFileUploadOffer(id: UUID(), pageID: shown.id, account: client.fileUploadAccount,
                                              parent: parent, source: source, name: name)
        issuedFileUpload = offer.id
        return offer
    }

    public func uploadFile(_ offer: PCloudRESTFileUploadOffer, in expected: PCloudRESTFolderPage,
        excluding cloudRoots: [URL], history: PCloudRESTFileUploadHistory,
        reportingReadback progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTFileUploadOutcome {
        let (client, shown) = try checkedPage(expected)
        guard offer.source.isLocalFile ? shown.canUploadLocalFiles : shown.canOfferFileUpload else {
            throw PCloudRESTFileUploadFailure.unavailable
        }
        guard issuedFileUpload == offer.id, offer.pageID == shown.id, offer.account == client.fileUploadAccount,
              PCloudRecordedFolder(page: shown) == offer.parent else { throw PCloudRESTFileUploadFailure.changed }
        guard !slot.isBusy else { throw PCloudRESTFailure.busy }
        issuedFileUpload = nil

        return try await run(deliveringSettlement: true) {
            try await Self.publishFileUpload(offer, in: shown, client: client, excluding: cloudRoots,
                history: history, reportingReadback: progress, confirming: current)
        }
    }

    public func uploadLocalFolder(_ source: PCloudRESTUploadFolder, named name: String, in expected: PCloudRESTFolderPage,
        excluding cloudRoots: [URL], folderHistory: PCloudRESTFolderCreateHistory, fileHistory: PCloudRESTFileUploadHistory,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> PCloudRESTFolderUploadReport {
        let (_, shown) = try checkedPage(expected)
        guard shown.canUploadLocalFolder else { throw PCloudRESTFileUploadFailure.unavailable }
        let validateSource: @Sendable () async throws -> Void = { try await source.validate(excluding: cloudRoots) }
        try await validateSource()
        guard await current() else { throw CancellationError() }
        let offer = try await prepareFolderCreation(named: name, in: shown)
        let creation = try await createFolder(offer, in: shown, history: folderHistory,
            validatingSource: validateSource, confirming: current)
        let files = source.files
        guard case .verified(let created, pendingReview: nil) = creation, let childID = created.folderID, !files.isEmpty
        else { return .init(folder: creation, files: nil) }

        @Sendable func stoppedBeforeFiles(_ error: Error) -> CloudUploadGroupReport {
            let stop: CloudUploadGroupReport.Stop = error is CancellationError || Task.isCancelled
                ? .cancelled : .refused(name: name, reason: Self.uploadFailureMessage(error))
            return .init(verified: 0, total: files.count, stop: stop)
        }
        guard await current(), !Task.isCancelled else {
            return .init(folder: creation, files: stoppedBeforeFiles(CancellationError()))
        }
        let report: CloudUploadGroupReport?
        do {
            let (client, _) = try checkedPage(shown)
            report = try await run(deliveringSettlement: true) {
                let child: PCloudRESTFolderPage
                let parent: PCloudRecordedFolder
                do {
                    guard await current() else { throw CancellationError() }
                    try await validateSource()
                    try await client.checkAccount()
                    try await client.checkAncestorRoute(shown.location.trail)
                    child = try await client.listFolder(childID, beneath: shown.location.trail, includingWithheldItems: true)
                    guard child.folder.matchesLocation(created), child.items.isEmpty, child.withheldItems == 0,
                          child.canUploadLocalFiles, let destination = PCloudRecordedFolder(page: child) else {
                        throw PCloudRESTFileUploadFailure.changed
                    }
                    parent = destination
                } catch { return stoppedBeforeFiles(error) }
                return await CloudUploadGroup.perform(files, checkingSlot: { file in
                    guard await current() else { throw CancellationError() }
                    try await file.source.validate(excluding: cloudRoots)
                }, reporting: progress, writing: { file in
                    let upload = PCloudRESTFileUploadOffer(id: UUID(), pageID: child.id, account: client.fileUploadAccount,
                        parent: parent, source: .resident(file.source), name: file.name)
                    do {
                        let outcome = try await Self.publishFileUpload(upload, in: child, client: client, excluding: cloudRoots,
                            history: fileHistory, checkingRoute: true, requiringVacantName: true,
                            validatingFolder: validateSource, confirming: current)
                        return try Self.groupUploadOutcome(outcome, named: file.name)
                    } catch PCloudRESTFileUploadFailure.awaitingReview { return .stoppedWithRecord }
                }, message: Self.uploadFailureMessage)
            }
        } catch { report = nil }
        return .init(folder: creation, files: report)
    }

    public func uploadFiles(_ sources: [PCloudRESTFileUploadSelection], in expected: PCloudRESTFolderPage,
        excluding cloudRoots: [URL], history: PCloudRESTFileUploadHistory,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> CloudUploadGroupReport {
        let (client, shown) = try checkedPage(expected)
        guard shown.canUploadLocalFiles, let parent = PCloudRecordedFolder(page: shown) else {
            throw PCloudRESTFileUploadFailure.unavailable
        }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        guard CloudUploadGroup.valid(files, acceptsName: Self.acceptsFileUploadName, matches: {
            !Self.acceptsFileCopyName($0, differingFrom: $1)
        }) else { throw PCloudRESTFileUploadFailure.invalidName }
        guard !slot.isBusy else { throw PCloudRESTFailure.busy }
        issuedFileUpload = nil

        return try await run(deliveringSettlement: true) {
            guard await current() else { throw CancellationError() }
            if parent.ancestorTrail == nil { try await client.checkAncestorRoute(shown.location.trail) }
            let inventory = try await client.fileInventory(parent, requiringUploadPermission: true)
            return await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw CancellationError() }
                guard inventory.canUseNewName(file.name) else { throw PCloudRESTFileUploadFailure.nameInUse }
                try await file.source.validate(excluding: cloudRoots)
            }, reporting: progress, writing: { file in
                let offer = PCloudRESTFileUploadOffer(id: UUID(), pageID: shown.id, account: client.fileUploadAccount,
                    parent: parent, source: .resident(file.source), name: file.name)
                do {
                    let outcome = try await Self.publishFileUpload(offer, in: shown, client: client, excluding: cloudRoots,
                        history: history, checkingRoute: true, confirming: current)
                    return try Self.groupUploadOutcome(outcome, named: file.name)
                } catch PCloudRESTFileUploadFailure.awaitingReview { return .stoppedWithRecord }
            }, message: Self.uploadFailureMessage)
        }
    }

    private static func groupUploadOutcome(_ outcome: PCloudRESTFileUploadOutcome, named name: String) throws -> CloudUploadGroup.Outcome {
        switch outcome {
        case .verified(let item, let review):
            if !item.name.utf8.elementsEqual(name.utf8) {
                return .verifiedUnderDifferentName(actual: item.name, localRecordRetained: review != nil)
            }
            return review == nil ? .verified : .verifiedWithRecord
        case .differentNameRequired(nil): throw PCloudRESTFileUploadFailure.nameInUse
        case .notSubmitted(nil): throw PCloudRESTFileUploadFailure.changed
        case .differentNameRequired(.some), .notSubmitted(.some): return .stoppedWithRecord
        case .needsReview: return .unconfirmed
        }
    }

    private static func uploadFailureMessage(_ error: Error) -> String {
        (error as? PCloudRESTFileUploadFailure)?.userMessage ?? "Traverse couldn’t verify this pCloud upload."
    }

    private static func publishFileUpload(_ offer: PCloudRESTFileUploadOffer, in shown: PCloudRESTFolderPage,
        client: PCloudRESTClient, excluding cloudRoots: [URL], history: PCloudRESTFileUploadHistory,
        checkingRoute: Bool = false, requiringVacantName: Bool = false, validatingFolder: (@Sendable () async throws -> Void)? = nil,
        reportingReadback progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> PCloudRESTFileUploadOutcome {
        guard await current() else { throw PCloudRESTFileUploadFailure.changed }
        let duplicate: PCloudRESTFileCopySelection? = if case .duplicate(let copy) = offer.source { copy } else { nil }
        let accountCopy: PCloudRESTCopySource? = if case .accountCopy(let copy) = offer.source { copy } else { nil }
        let accountVersion: PCloudRESTFileCopySelection? = if case .accountVersionCopy(let copy) = offer.source { copy } else { nil }
        let paneCopy = duplicate.flatMap { $0.file.parentFolderID == offer.parent.id ? nil : $0 }
        let isAccountCopy = accountCopy != nil || accountVersion != nil
        let nested = offer.parent.ancestorTrail != nil
        let requiresCheckedRoute = !nested && (checkingRoute || isAccountCopy)
        if requiresCheckedRoute { try await client.checkAncestorRoute(shown.location.trail) }
        if nested || paneCopy != nil || isAccountCopy || requiringVacantName {
            let destination = try await client.fileInventory(offer.parent, requiringUploadPermission: true)
            let allowed = nested && !requiringVacantName ? destination.canKeepBoth(for: offer.name) : destination.canUseNewName(offer.name)
            guard allowed else { return .differentNameRequired(nil) }
            if nested, !(await current()) { return .notSubmitted(nil) }
        }
        let bytes = switch offer.source {
        case .resident(let source): try await source.read(excluding: cloudRoots)
        case .empty: Data()
        case .textCopy(let document, _): document.encoded
        case .earlierVersion(let version):
            try await client.readCheckedRevisionBytes(version.revision, from: version.source, confirming: current)
        case .duplicate(let copy):
            try await client.readServerCopy(copy, confirming: current)
        case .accountCopy(let copy):
            try await copy.read(confirming: current)
        case .accountVersionCopy(let copy):
            try await copy.session.readPaneVersion(copy, confirming: current)
        }
        guard bytes.count == offer.byteCount, await current() else { throw PCloudRESTFileUploadFailure.changed }
        let intent = PCloudFileUploadIntent(account: offer.account, parent: offer.parent, name: offer.name, body: bytes,
            isDuplicate: duplicate != nil)
        let held = try await history.add(intent)
        defer { withExtendedLifetime(held) {} }
        let review = PCloudRESTFileUploadReview(intent: intent)
        let request: URLRequest
        let before: PCloudRESTClient.FileInventory
        let originals: [PCloudRESTListedItem]
        do {
            if let duplicate { request = try client.makeFileDuplicateRequest(intent, from: duplicate) }
            else { request = try client.makeFileUploadRequest(intent, contents: bytes) }
            let copyOriginal: PCloudRESTListedItem?
            switch offer.source {
            case .textCopy(_, let draft):
                let observed = try await client.download(draft.file, beneath: draft.location.trail,
                    maximum: Self.maximumEditorDraftBytes, confirming: current)
                guard observed == draft.contents.encoded else { throw PCloudRESTFileUploadFailure.changed }
                copyOriginal = draft.file
            case .earlierVersion(let version):
                let checksum = try await client.checkedRevisionSHA1(version.revision, from: version.source)
                guard PCloudContentChecksum.matchesSHA1(checksum, bytes: bytes) else { throw PCloudRESTFileUploadFailure.changed }
                copyOriginal = version.source.file
            case .duplicate(let copy):
                try await client.checkServerCopy(copy, matching: bytes, checkingRoute: paneCopy != nil)
                copyOriginal = paneCopy == nil ? copy.file : nil
            case .resident, .empty, .accountCopy, .accountVersionCopy:
                copyOriginal = nil
            }
            if requiresCheckedRoute { try await client.checkAncestorRoute(shown.location.trail) }
            before = try await client.fileInventory(intent.parent, requiringUploadPermission: true)
            let requiresNewName = duplicate != nil || isAccountCopy || requiringVacantName
            let canPublish = requiresNewName ? before.canUseNewName(intent.name) : before.canKeepBoth(for: intent.name)
            guard canPublish else {
                return .differentNameRequired(await history.retireIfPossible(held))
            }
            if let copyOriginal { try before.requireUnchanged(copyOriginal) }
            originals = [before.original(named: intent.name), copyOriginal].compactMap { $0 }
            try await validatingFolder?()
            if case .resident(let source) = offer.source { try await source.validate(excluding: cloudRoots) }
            try await history.revalidate(held)
            if let duplicate { try await duplicate.session.requireCurrentFileCopy(duplicate) }
            if let accountCopy { try await accountCopy.revalidate(confirming: current) }
            if let accountVersion { try await accountVersion.session.checkPaneVersion(accountVersion, matching: bytes) }
            guard await current() else { return .notSubmitted(await history.retireIfPossible(held)) }
            try Task.checkCancellation()
        } catch { return .notSubmitted(await history.retireIfPossible(held)) }

        // Once this request reaches the transport, every unverified result stays in Activity.
        do {
            guard let accepted = try await client.submitFileUpload(request, intent: intent, before: before)
            else { return .differentNameRequired(await history.retireIfPossible(held)) }
            guard duplicate?.file.fileID != accepted.fileID else { return .needsReview(review) }
            // Retain the returned ID even if Stop reached the already
            // submitted request. Stop still prevents its remote readback.
            try await Task.detached(priority: .utility) {
                try await history.acknowledge(accepted, for: held)
            }.value
            try Task.checkCancellation()
            // The acknowledged upload needs verification even if its pane
            // loses focus. A later upload still requires fresh presentation.
            let confirmsReadback: @MainActor @Sendable () -> Bool = if offer.source.isLocalFile {
                { !Task.isCancelled }
            } else { current }
            guard await confirmsReadback() else { return .needsReview(review) }
            let verified = try await client.verifyFileUpload(accepted, intent: intent, expected: bytes,
                preserving: originals, reportingReadback: progress, confirming: confirmsReadback)
            if let paneCopy { try await client.checkServerCopy(paneCopy, matching: bytes, checkingRoute: true) }
            if requiresCheckedRoute { try await client.checkAncestorRoute(shown.location.trail) }
            if let accountCopy { try await accountCopy.revalidate(confirming: current) }
            if let accountVersion { try await accountVersion.session.checkPaneVersion(accountVersion, matching: bytes) }
            guard try await history.acknowledgement(for: held) == accepted, await confirmsReadback()
            else { return .needsReview(review) }
            try Task.checkCancellation()
            return .verified(verified, pendingReview: await history.retireIfPossible(held))
        } catch { return .needsReview(review) }
    }

    public func fileUploadActivity(in expected: PCloudRESTFolderPage, history: PCloudRESTFileUploadHistory) async throws
        -> PCloudRESTFileUploadActivity {
        let (client, shown) = try checkedPage(expected)
        let found = try await history.activity(account: client.fileUploadAccount)
        _ = try checkedPage(shown)
        return found
    }

    public func checkFileUpload(_ review: PCloudRESTFileUploadReview, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFileUploadHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> PCloudRESTFileUploadStatus {
        let (client, shown) = try checkedPage(expected)
        guard client.fileUploadAccount == review.intent.account else { throw PCloudRESTFileUploadFailure.changed }
        let result: PCloudRESTFileUploadStatus = try await run {
            guard await current() else { throw PCloudRESTFileUploadFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard let accepted = try await history.acknowledgement(for: held) else {
                let matches = try await client.currentFileMatchesUpload(held.intent, confirming: current)
                guard try await history.acknowledgement(for: held) == nil else { throw PCloudRESTFileUploadFailure.activityUnavailable }
                return matches ? .matchingCurrentFile(name: held.intent.name) : .unconfirmed
            }
            do {
                _ = try await client.verifyFileUpload(accepted, intent: held.intent, expected: nil,
                                                       preserving: [], confirming: current)
            } catch PCloudRESTFailure.changed {
                return .acknowledgedButUnverified(name: accepted.name)
            } catch PCloudRESTFailure.unexpectedReply {
                return .acknowledgedButUnverified(name: accepted.name)
            }
            guard try await history.acknowledgement(for: held) == accepted else { throw PCloudRESTFileUploadFailure.activityUnavailable }
            return .verified(name: accepted.name)
        }
        guard await current() else { throw PCloudRESTFileUploadFailure.changed }
        _ = try checkedPage(shown)
        return result
    }

    public func forgetFileUpload(_ review: PCloudRESTFileUploadReview, in expected: PCloudRESTFolderPage,
        history: PCloudRESTFileUploadHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (client, _) = try checkedPage(expected)
        guard client.fileUploadAccount == review.intent.account else { throw PCloudRESTFileUploadFailure.changed }
        try await run(deliveringSettlement: true) {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw PCloudRESTFileUploadFailure.changed }
            try await history.retire(held)
        }
    }
}

private extension PCloudRESTClient {
    private struct FileUploadReply: Decodable {
        let file: PCloudRESTListedItem
        private enum CodingKeys: String, CodingKey { case fileids, metadata, deletedfileid }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let ids = try values.decode([UInt64].self, forKey: .fileids)
            let items = try values.decode([PublicationMetadata].self, forKey: .metadata)
            guard !values.contains(.deletedfileid), ids.count == 1, let id = ids.first,
                  items.count == 1, let file = items.first?.file, file.fileID == id
            else { throw PCloudRESTFailure.unexpectedReply }
            self.file = file
        }

    }

    private struct FileCopyReply: Decodable {
        let metadata: PublicationMetadata
        private enum CodingKeys: String, CodingKey { case metadata, deletedfileid }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            guard !values.contains(.deletedfileid) else { throw PCloudRESTFailure.unexpectedReply }
            metadata = try values.decode(PublicationMetadata.self, forKey: .metadata)
        }
    }

    private struct PublicationMetadata: Decodable {
        let file: PCloudRESTListedItem
        private enum CodingKeys: String, CodingKey { case deletedfileid }

        init(from decoder: Decoder) throws {
            let keys = try decoder.container(keyedBy: CodingKeys.self)
            guard !keys.contains(.deletedfileid) else { throw PCloudRESTFailure.unexpectedReply }
            file = try Metadata(from: decoder).listedItem()
        }
    }

    struct FileInventory: Sendable {
        struct Row: Sendable {
            let name: String
            let fileID: UInt64?
            let isDeleted: Bool
            let ownedFile: PCloudRESTListedItem?
        }

        let rows: [Row]

        func canKeepBoth(for requested: String) -> Bool {
            let family = rows.filter { PCloudFileUploadName.sameFamily($0.name, as: requested) }
            return family.allSatisfy { !$0.isDeleted && $0.ownedFile != nil && PCloudFileUploadName.accepts($0.name, for: requested) }
                && Set(family.map { PCloudFileUploadName.alias($0.name) }).count == family.count
        }

        func canUseNewName(_ name: String) -> Bool {
            let alias = PCloudFileUploadName.alias(name)
            return !rows.contains { PCloudFileUploadName.alias($0.name) == alias }
        }

        func original(named requested: String) -> PCloudRESTListedItem? {
            rows.first(where: { $0.name.utf8.elementsEqual(requested.utf8) })?.ownedFile
        }

        func wasVacant(for accepted: PCloudFileUploadAcknowledgement) -> Bool {
            let alias = PCloudFileUploadName.alias(accepted.name)
            return !rows.contains { $0.fileID == accepted.fileID || PCloudFileUploadName.alias($0.name) == alias }
        }

        func requireUnchanged(_ original: PCloudRESTListedItem) throws {
            let alias = PCloudFileUploadName.alias(original.name)
            let matching = rows.filter { $0.fileID == original.fileID || PCloudFileUploadName.alias($0.name) == alias }
            guard matching.count == 1, matching.first?.ownedFile?.matchesFile(original) == true
            else { throw PCloudRESTFailure.changed }
        }

        func verify(_ accepted: PCloudFileUploadAcknowledgement, keeping originals: [PCloudRESTListedItem]) throws {
            let alias = PCloudFileUploadName.alias(accepted.name)
            let matching = rows.filter { PCloudFileUploadName.alias($0.name) == alias }
            guard matching.count == 1, let file = matching.first?.ownedFile, accepted.matches(file)
            else { throw PCloudRESTFailure.changed }
            for original in originals { try requireUnchanged(original) }
        }
    }

    var fileUploadAccount: Data { PCloudFileUploadIntent.account(region: region, userID: userID) }

    func fileInventory(_ parent: PCloudRecordedFolder, requiringUploadPermission: Bool) async throws -> FileInventory {
        let ancestors = parent.ancestorTrail
        guard parent.isValid, !requiringUploadPermission || allowsFileUpload && (ancestors == nil || allowsNestedLocalUploads)
        else { throw PCloudRESTFileUploadFailure.unavailable }
        try await checkAccount()
        if let ancestors { try await checkAncestorRoute(ancestors) }
        let (folder, inventory) = try await folderInventory(parent.id, beneath: parent.parentID,
                                                             ownedOnly: false, showingDeleted: true)
        guard parent.matches(folder), !requiringUploadPermission || inventory.item.cancreate != false,
              Set(inventory.contents.map(\.id)).count == inventory.contents.count else { throw PCloudRESTFailure.changed }
        let rows = try inventory.contents.map { item -> FileInventory.Row in
            guard item.parentfolderid == parent.id, item.isdeleted != false, (1...1_023).contains(item.name.utf8.count),
                  !item.name.contains("/"), !item.name.contains("\\"), !item.name.utf8.contains(0)
            else { throw PCloudRESTFailure.changed }
            if item.isfolder {
                guard let id = item.folderid, id > 0, id != parent.id, item.id == "d\(id)", item.fileid == nil
                else { throw PCloudRESTFailure.changed }
            } else {
                guard let id = item.fileid, id > 0, item.id == "f\(id)", item.folderid == nil else { throw PCloudRESTFailure.changed }
            }
            let file = item.isfolder ? nil : (try? item.listedItem())
            return .init(name: item.name, fileID: item.fileid, isDeleted: item.isdeleted == true, ownedFile: file)
        }
        return .init(rows: rows)
    }

    func makeFileUploadRequest(_ intent: PCloudFileUploadIntent, contents: Data) throws -> URLRequest {
        try intent.validate()
        guard allowsFileUpload, intent.parent.ancestorTrail == nil || allowsNestedLocalUploads,
              intent.account == fileUploadAccount, contents.count == intent.byteCount else {
            throw PCloudRESTFileUploadFailure.changed
        }
        let boundary = "Traverse-" + UUID().uuidString
        guard contents.range(of: Data(("--" + boundary).utf8)) == nil else { throw PCloudRESTFileUploadFailure.changed }
        var form = Data()
        for (key, value) in [("folderid", String(intent.parent.id)), ("nopartial", "1"), ("renameifexists", "1")] {
            form.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".utf8)
        }
        form.append(contentsOf: ("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(intent.name)\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n").utf8)
        form.append(contents)
        form.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        var request = try makeRequest("uploadfile")
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = form
        return request
    }

    func readServerCopy(_ copy: PCloudRESTFileCopySelection, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        if copy.earlierVersion != nil { return try await copy.session.readPaneVersion(copy, confirming: current) }
        try await copy.session.requireCurrentFileCopy(copy)
        guard await current() else { throw PCloudRESTFileUploadFailure.changed }
        return try await download(copy.file, from: copy.page, maximum: PCloudRESTFileUploadSelection.maximumBytes, confirming: current)
    }

    func checkServerCopy(_ copy: PCloudRESTFileCopySelection, matching bytes: Data, checkingRoute: Bool) async throws {
        if checkingRoute {
            try await checkAccount()
            try await checkAncestorRoute(copy.page.location.trail)
        }
        if copy.earlierVersion != nil {
            try await copy.session.checkPaneVersion(copy, matching: bytes)
            return
        }
        guard try await checkedFileChecksum(copy.file).matches(bytes, in: region) else { throw PCloudRESTFileUploadFailure.changed }
        try await copy.session.requireCurrentFileCopy(copy)
    }

    func makeFileDuplicateRequest(_ intent: PCloudFileUploadIntent, from copy: PCloudRESTFileCopySelection) throws -> URLRequest {
        try intent.validate()
        let file = copy.file
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        guard allowsFileUpload, intent.account == fileUploadAccount, intent.isDuplicate == true,
              let id = file.fileID, file.parentFolderID == copy.page.folder.folderID, copy.byteCount == intent.byteCount,
              file.parentFolderID != intent.parent.id || PCloudRESTSession.acceptsFileCopyName(intent.name, differingFrom: file.name),
              let name = intent.name.addingPercentEncoding(withAllowedCharacters: unreserved)
        else { throw PCloudRESTFileUploadFailure.changed }
        var request = try makeRequest("copyfile")
        request.httpMethod = "POST"
        let revision = copy.earlierVersion.map { "&revisionid=\($0.revision.id)" } ?? ""
        request.httpBody = Data("fileid=\(id)\(revision)&tofolderid=\(intent.parent.id)&toname=\(name)&noover=1".utf8)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        return request
    }

    func submitFileUpload(_ request: URLRequest, intent: PCloudFileUploadIntent, before: FileInventory) async throws
        -> PCloudFileUploadAcknowledgement? {
        let reply = try await perform(request, limit: 32 << 10, keepingDeliveredReply: true)
        let decoder = JSONDecoder()
        let status = try? decoder.decode(Status.self, from: reply.body)
        if intent.isDuplicate == true, [200, 409].contains(reply.status), status?.result == 2004,
           reply.headers["X-Error"].map({ $0 == "2004" }) != false,
           let fields = try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any],
           Set(fields.keys).isSubset(of: ["result", "error"]) { return nil }
        guard reply.status == 200, reply.headers["X-Error"] == nil, status?.result == 0
        else { throw PCloudRESTFailure.unexpectedReply }
        let file = if intent.isDuplicate == true {
            try decoder.decode(FileCopyReply.self, from: reply.body).metadata.file
        } else {
            try decoder.decode(FileUploadReply.self, from: reply.body).file
        }
        guard let id = file.fileID, let hash = file.contentHash,
              file.parentFolderID == intent.parent.id, file.byteCount == UInt64(intent.byteCount) else {
            throw PCloudRESTFailure.unexpectedReply
        }
        let result = PCloudFileUploadAcknowledgement(version: 1, intentID: intent.id, account: intent.account,
            parentID: intent.parent.id, fileID: id, nameBytes: Data(file.name.utf8), byteCount: intent.byteCount,
            contentHash: hash, modified: file.modified)
        try result.validate(for: intent)
        guard before.wasVacant(for: result) else { throw PCloudRESTFailure.unexpectedReply }
        return result
    }

    func verifyFileUpload(_ accepted: PCloudFileUploadAcknowledgement, intent: PCloudFileUploadIntent, expected: Data?,
        preserving originals: [PCloudRESTListedItem], reportingReadback progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> PCloudRESTListedItem {
        try accepted.validate(for: intent)
        guard intent.account == fileUploadAccount, await current() else { throw PCloudRESTFailure.changed }
        let before = try await fileInventory(intent.parent, requiringUploadPermission: false)
        try before.verify(accepted, keeping: originals)
        let file = try await statFile(accepted.fileID)
        guard accepted.matches(file) else { throw PCloudRESTFailure.changed }
        guard try await uploadReadbackMatches(file, intent: intent, expected: expected, reporting: progress, confirming: current)
        else { throw PCloudRESTFailure.changed }
        let after = try await fileInventory(intent.parent, requiringUploadPermission: false)
        try after.verify(accepted, keeping: originals)
        guard await current() else { throw PCloudRESTFailure.changed }
        return file
    }

    func currentFileMatchesUpload(_ intent: PCloudFileUploadIntent,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Bool {
        try intent.validate()
        guard intent.account == fileUploadAccount, await current() else { throw PCloudRESTFailure.changed }
        do {
            let before = try await fileInventory(intent.parent, requiringUploadPermission: false)
            guard let file = before.original(named: intent.name), file.byteCount == UInt64(intent.byteCount) else { return false }
            try before.requireUnchanged(file)
            guard try await uploadReadbackMatches(file, intent: intent, confirming: current) else { return false }
            let after = try await fileInventory(intent.parent, requiringUploadPermission: false)
            try after.requireUnchanged(file)
            return true
        } catch PCloudRESTFailure.changed {
            return false
        } catch PCloudRESTFailure.unexpectedReply {
            return false
        }
    }

    private func uploadReadbackMatches(_ file: PCloudRESTListedItem, intent: PCloudFileUploadIntent, expected: Data? = nil,
        reporting progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Bool {
        let length = intent.byteCount
        guard file.byteCount == UInt64(length), expected.map({ $0.count == length }) != false else { return false }
        if length <= PCloudRESTFileUploadSelection.maximumBytes {
            let data = try await download(file, beneath: intent.parent.trail,
                maximum: PCloudRESTFileUploadSelection.maximumBytes, confirming: current)
            return intent.matches(data) && expected.map({ $0 == data }) != false
        }
        let (request, checksum) = try await checkedContentRequest(file, beneath: intent.parent.trail, requiring: nil, confirming: current)
        let hashes = Mutex((received: 0, sha1: Insecure.SHA1(), sha256: SHA256()))
        await progress?(0, length)
        try await receive(request, length, { reply in try Self.verifyContentStream(reply, length: length) }, { chunk, offset in
            try Task.checkCancellation()
            let received = try hashes.withLock { state in
                guard state.received == offset, !chunk.isEmpty, chunk.count <= length - offset else {
                    throw PCloudRESTFailure.unexpectedReply
                }
                if let expected {
                    let start = expected.startIndex + offset
                    guard expected[start..<start + chunk.count] == chunk else { throw PCloudRESTFailure.changed }
                }
                state.sha1.update(data: chunk)
                state.sha256.update(data: chunk)
                state.received += chunk.count
                return state.received
            }
            if received == length || received >> 20 != offset >> 20 {
                guard await current() else { throw PCloudRESTFailure.changed }
                await progress?(received, length)
            }
        })
        let valid = hashes.withLock { state in
            let sha256 = Data(state.sha256.finalize())
            return state.received == length && sha256 == intent.digest
                && checksum.matches(sha1: Data(state.sha1.finalize()), sha256: sha256, in: region)
        }
        guard valid else { return false }
        try await checkContentSource(file, beneath: intent.parent.trail, checksum: checksum, confirming: current)
        return true
    }
}
