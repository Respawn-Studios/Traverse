import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ArchiveProduction) import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum KoofrRESTFailure: Error, Equatable, Sendable {
    case invalidGrant, accessDenied, changed, closed, busy, unavailable, responseLimit, unexpectedReply
    case folderDownloadUnavailable, downloadStagingUnavailable
}

enum KoofrRESTPath {
    static let maximumDepth = 8
    static let maximumBytes = 1_024

    static func absolute(_ names: [String]) -> String { "/" + names.joined(separator: "/") }

    static func validFolderNames(_ names: [String]) -> Bool {
        names.count <= maximumDepth && names.allSatisfy(isComponent) && absolute(names).utf8.count <= maximumBytes
    }

    static func isComponent(_ value: String) -> Bool {
        (1...255).contains(value.utf8.count) && value != "." && value != ".."
            && !value.unicodeScalars.contains {
                $0.value < 0x20 || (0x7f...0x9f).contains($0.value) || $0 == "/" || $0 == "\\"
            }
    }
}

@_spi(ApplicationOwnership)
public struct KoofrRESTListedItem: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let name: String
    public let isFolder: Bool
    public let byteCount: Int64?
    public let modifiedMilliseconds: Int64?
    fileprivate let downloadMD5: String?

    public var canOfferDownload: Bool {
        canDownload(upTo: KoofrRESTSession.maximumDownloadBytes)
    }

    fileprivate var canStageDownload: Bool {
        canDownload(upTo: KoofrRESTSession.maximumSingleDownloadBytes) && !canOfferDownload
    }

    private func canDownload(upTo maximum: Int) -> Bool {
        !isFolder && modifiedMilliseconds != nil && downloadMD5 != nil
            && byteCount.map { (0...Int64(maximum)).contains($0) } == true
    }

    fileprivate var canReadDraft: Bool {
        canOfferDownload && byteCount.map { $0 <= KoofrRESTSession.maximumEditorDraftBytes } == true
    }

    fileprivate var textRevision: KoofrRESTTextRevision? {
        guard canReadDraft, let byteCount, let modifiedMilliseconds, let downloadMD5 else { return nil }
        let revision = KoofrRESTTextRevision(bytes: Int(byteCount), modified: modifiedMilliseconds, md5: downloadMD5)
        return revision.isValid ? revision : nil
    }

    fileprivate var renameRevision: KoofrRESTFileRenameRevision? {
        guard canOfferDownload, let byteCount, let modifiedMilliseconds, let downloadMD5 else { return nil }
        let revision = KoofrRESTFileRenameRevision(size: byteCount, modified: modifiedMilliseconds, md5: downloadMD5)
        return revision.isValid ? revision : nil
    }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct KoofrRESTStorageUsage: Equatable, Sendable {
    public let usedBytes: UInt64
    public let totalBytes: UInt64
}

@_spi(ApplicationOwnership)
public struct KoofrRESTFolderPage: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let items: [KoofrRESTListedItem]
    public let folderNames: [String]
    public let accountDisplayName: String
    public let storageUsage: KoofrRESTStorageUsage?
    public let canOfferFileCopies: Bool
    public let canOfferFolderCreation: Bool
    fileprivate let account: Data
    public var maximumUploadFiles: Int {
        guard canOfferFileCopies else { return 0 }
        return folderNames.isEmpty ? CloudUploadGroupReport.maximumFiles : 1
    }
    fileprivate let fileRenameFolderStamps: [Int64]?
    fileprivate let fileMoveFolderStamps: [Int64]?
    fileprivate let originalTextFolderStamps: [Int64]?
    fileprivate var originalTextScope = UUID()
    fileprivate let newFileFolderStamps: [Int64]?
    fileprivate let folderDownloadStamps: [Int64]?
    public var canOfferOriginalTextSave: Bool { originalTextFolderStamps != nil }
    public var canOfferNewFile: Bool { newFileFolderStamps != nil }
    public var canOfferFileMoves: Bool { fileMoveFolderStamps != nil }

    public func canReadEditorDraft(_ id: UUID) -> Bool {
        editorDraftSource(id) != nil
    }

    fileprivate func editorDraftSource(_ id: UUID) -> KoofrRESTListedItem? {
        items.first {
            $0.id == id && $0.canReadDraft
                && KoofrRESTPath.absolute(folderNames + [$0.name]).utf8.count <= KoofrRESTPath.maximumBytes
        }
    }

    public func canDuplicateFile(_ id: UUID) -> Bool { duplicateSource(id) != nil }

    public func canDownloadLocalFile(_ id: UUID) -> Bool { localDownloadSource(id) != nil }

    fileprivate func localDownloadSource(_ id: UUID) -> KoofrRESTListedItem? {
        items.first {
            $0.id == id && ($0.canOfferDownload || ($0.canStageDownload && folderDownloadStamps != nil))
                && KoofrRESTPath.absolute(folderNames + [$0.name]).utf8.count <= KoofrRESTPath.maximumBytes
        }
    }

    public func canDownloadFolder(_ id: UUID) -> Bool { folderDownloadSource(id) != nil }

    fileprivate func folderDownloadSource(_ id: UUID) -> KoofrRESTListedItem? {
        guard folderDownloadStamps != nil else { return nil }
        return items.first {
            $0.id == id && $0.isFolder && ($0.modifiedMilliseconds ?? 0) > 0
                && KoofrRESTPath.validFolderNames(folderNames + [$0.name])
                && DownloadTreeManifest.localName(Data($0.name.utf8)) != nil
        }
    }

    public func canRenameFile(_ id: UUID) -> Bool { renameSource(id) != nil }

    public func canMoveFile(_ id: UUID, to target: Self) -> Bool {
        guard canOfferFileMoves, target.canOfferFileMoves, account == target.account,
              KoofrRESTFileRenameIntent.comparableTrail(folderNames) != KoofrRESTFileRenameIntent.comparableTrail(target.folderNames),
              let item = relocatableSource(id) else { return false }
        return KoofrRESTPath.absolute(target.folderNames + [item.name]).utf8.count <= KoofrRESTPath.maximumBytes
    }

    public func acceptsFileRenameName(_ name: String, differingFrom original: String) -> Bool {
        KoofrRESTSession.acceptsTextCopyName(name, differingFrom: original)
            && KoofrRESTPath.absolute(folderNames + [name]).utf8.count <= KoofrRESTPath.maximumBytes
    }

    public func showsName(_ name: String) -> Bool { KoofrRESTMetadataClient.contains(name, in: items) }

    fileprivate func renameSource(_ id: UUID) -> KoofrRESTListedItem? {
        guard fileRenameFolderStamps != nil else { return nil }
        return relocatableSource(id)
    }

    fileprivate func relocatableSource(_ id: UUID) -> KoofrRESTListedItem? {
        return items.first {
            $0.id == id && $0.renameRevision != nil && KoofrRESTFileCopyIntent.validName($0.name)
                && KoofrRESTPath.absolute(folderNames + [$0.name]).utf8.count <= KoofrRESTPath.maximumBytes
        }
    }

    fileprivate func duplicateSource(_ id: UUID) -> KoofrRESTListedItem? {
        guard canOfferFileCopies else { return nil }
        return items.first {
            $0.id == id && $0.canOfferDownload && KoofrRESTPath.absolute(folderNames + [$0.name]).utf8.count <= KoofrRESTPath.maximumBytes
        }
    }

    public func showsOriginal(for draft: KoofrRESTEditorDraft) -> Bool {
        originalItem(for: draft) != nil
    }

    public func canSaveOriginal(from draft: KoofrRESTEditorDraft) -> Bool {
        saveItem(for: draft) != nil
    }

    fileprivate func saveItem(for draft: KoofrRESTEditorDraft) -> KoofrRESTListedItem? {
        guard canOfferOriginalTextSave, draft.account == account, draft.savePermit?.scope == originalTextScope else {
            return nil
        }
        return originalItem(for: draft)
    }

    fileprivate func matchesOriginalTextFolder(_ previous: Self) -> Bool {
        canOfferOriginalTextSave && account == previous.account && originalTextFolderStamps == previous.originalTextFolderStamps
            && folderNames.elementsEqual(previous.folderNames, by: { $0.utf8.elementsEqual($1.utf8) })
    }

    fileprivate func originalItem(for draft: KoofrRESTEditorDraft) -> KoofrRESTListedItem? {
        guard folderNames.elementsEqual(draft.folderNames, by: { $0.utf8.elementsEqual($1.utf8) }) else {
            return nil
        }
        return items.first(where: draft.matches)
    }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct KoofrRESTFolderDownload: Sendable, CustomReflectable {
    fileprivate let pageID: UUID
    fileprivate let itemID: UUID
    fileprivate let nameBytes: Data
    fileprivate let snapshot: KoofrFolderDownloadInventory

    public var name: String { String(decoding: nameBytes, as: UTF8.self) }
    public var fileCount: Int { snapshot.manifest.files }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

fileprivate struct KoofrFolderDownloadInventory: Sendable, Equatable {
    struct Member: Sendable, Equatable {
        let name: Data
        let parentTrail: [Data]
        let parentStamps: [Int64]
        let size: Int64
        let modified: Int64
        let md5: String

        var item: KoofrRESTListedItem {
            .init(id: UUID(), name: String(decoding: name, as: UTF8.self), isFolder: false,
                byteCount: size, modifiedMilliseconds: modified, downloadMD5: md5)
        }
    }

    let manifest: DownloadTreeManifest
    let directoryStamps: [Int64]
    let files: [Member]
}

@_spi(ApplicationOwnership)
public struct KoofrRESTEditorDraft: Sendable, CustomReflectable {
    fileprivate struct SavePermit: Sendable {
        let id: UUID
        let scope: UUID
    }

    fileprivate let account: Data
    fileprivate let folderNames: [String]
    fileprivate let original: KoofrRESTListedItem
    fileprivate let savePermit: SavePermit?
    public let contents: TextDocumentValue
    public var name: String { original.name }
    public var canSaveOriginal: Bool { savePermit != nil }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    fileprivate func matches(_ item: KoofrRESTListedItem) -> Bool {
        item.canReadDraft && item.name.utf8.elementsEqual(original.name.utf8)
            && item.byteCount == original.byteCount && item.modifiedMilliseconds == original.modifiedMilliseconds
            && item.downloadMD5 == original.downloadMD5
    }
}

/// A connection to one authenticated, primary Koofr mount.
@_spi(ApplicationOwnership)
public actor KoofrRESTSession: CustomReflectable {
    public nonisolated var customMirror: Mirror { Mirror(self, children: [], displayStyle: .class) }

    private struct PendingWork {
        let cancel: @Sendable () -> Void
        let drain: @Sendable () async -> Void
    }

    private struct OriginalTextGrant {
        let id: UUID
        let revision: KoofrRESTTextRevision
    }

    private var client: KoofrRESTMetadataClient?
    private var page: KoofrRESTFolderPage?
    private var binding: KoofrRESTMetadataClient.Binding?
    private var pending: PendingWork?
    private var originalTextGrants: [Data: OriginalTextGrant] = [:]

    /// Uses a Koofr application password. Saving it requires a separately checked request.
    public init(email: String, appPassword: String, permittingNewFiles: Bool = false, permittingNewFolders: Bool = false,
                permittingNewFilesInFolders: Bool = false, permittingFileCopiesInFolders: Bool = false,
                permittingOriginalTextSave: Bool = false,
                permittingOriginalTextSaveInFolders: Bool = false, permittingFileRename: Bool = false,
                permittingFileRenameInFolders: Bool = false, permittingFileMove: Bool = false) throws {
        let transport = BoundedProviderHTTPS()
        let streaming = BoundedProviderHTTPS(resourceTimeout: 300)
        client = try .init(email: email, appPassword: appPassword, permitsNewFiles: permittingNewFiles,
                           permitsNewFolders: permittingNewFolders, permitsNewFilesInFolders: permittingNewFilesInFolders,
                           permitsFileCopiesInFolders: permittingFileCopiesInFolders,
                           permitsOriginalTextSave: permittingOriginalTextSave,
                           permitsOriginalTextSaveInFolders: permittingOriginalTextSaveInFolders,
                           permitsFileRename: permittingFileRename, permitsFileRenameInFolders: permittingFileRenameInFolders,
                           permitsFileMove: permittingFileMove,
                           receive: { request, length, verify, consume in
            do {
                try await streaming.receive(request, exactly: length, chunkBytes: ProviderTransferSpool.chunkBytes,
                    headers: ["Content-Length", "Content-Encoding", "Content-Range", "Transfer-Encoding"],
                    verify: verify, consume: consume)
            } catch BoundedProviderHTTPS.Failure.responseLimit { throw KoofrRESTFailure.responseLimit }
            catch BoundedProviderHTTPS.Failure.unavailable { throw KoofrRESTFailure.unavailable }
            catch is BoundedProviderHTTPS.Failure { throw KoofrRESTFailure.unexpectedReply }
        }) { request, limit in
            let client = (request.httpMethod == "POST" || request.httpMethod == "PUT") ? streaming : transport
            return try await client.send(request, reading: [200], limit: limit,
                headers: ["Content-Length", "Content-Encoding", "Content-Range", "Transfer-Encoding"])
        }
    }

    #if DEBUG
    @_spi(Qualification)
    public init(email: String, appPassword: String,
                generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data)) throws {
        try self.init(email: email, appPassword: appPassword, generatedDownloadRequest: { request, limit in
            let (status, body) = try await generatedRequest(request, limit)
            return (status, [:], body)
        })
    }

    @_spi(Qualification)
    public init(email: String, appPassword: String, permittingNewFiles: Bool = false, permittingNewFolders: Bool = false,
                permittingNewFilesInFolders: Bool = false, permittingFileCopiesInFolders: Bool = false,
                permittingOriginalTextSave: Bool = false,
                permittingOriginalTextSaveInFolders: Bool = false, permittingFileRename: Bool = false,
                permittingFileRenameInFolders: Bool = false, permittingFileMove: Bool = false,
                generatedDownloadRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, [String: String], Data)) throws {
        client = try .init(email: email, appPassword: appPassword, permitsNewFiles: permittingNewFiles,
                           permitsNewFolders: permittingNewFolders, permitsNewFilesInFolders: permittingNewFilesInFolders,
                           permitsFileCopiesInFolders: permittingFileCopiesInFolders,
                           permitsOriginalTextSave: permittingOriginalTextSave,
                           permitsOriginalTextSaveInFolders: permittingOriginalTextSaveInFolders,
                           permitsFileRename: permittingFileRename, permitsFileRenameInFolders: permittingFileRenameInFolders,
                           permitsFileMove: permittingFileMove,
                           receive: { request, length, verify, consume in
            let (status, headers, body) = try await generatedDownloadRequest(request, length)
            try verify(.init(status: status, headers: headers))
            guard body.count == length else { throw KoofrRESTFailure.unexpectedReply }
            for offset in stride(from: 0, to: length, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                try await consume(body.subdata(in: offset..<min(length, offset + ProviderTransferSpool.chunkBytes)), offset)
            }
        }) { request, limit in
            let (status, headers, body) = try await generatedDownloadRequest(request, limit)
            return .init(status: status, headers: headers, body: body)
        }
    }
    #endif

    public func openRoot() async throws -> KoofrRESTFolderPage {
        try await load([])
    }

    func openSavedRoot(matching account: Data) async throws -> KoofrRESTFolderPage {
        guard account.count == 32, binding == nil, page == nil else { throw KoofrRESTFailure.changed }
        return try await load([], matchingSavedAccount: account)
    }

    public func rememberConnection(in store: KoofrRESTSavedConnection, from expected: KoofrRESTFolderPage, nickname: String?) async throws
        -> KoofrRESTSavedConnection.SavedShortcut {
        let shown = try checkedPage(expected)
        guard shown.folderNames.isEmpty, pending == nil, let client, let binding else { throw KoofrRESTFailure.changed }
        return try await store.remember(client.credentials, account: binding.recordAccount, nickname: nickname)
    }

    public func refresh(_ expected: KoofrRESTFolderPage) async throws -> KoofrRESTFolderPage {
        try await load(checkedPage(expected).folderNames)
    }

    /// Rechecks a tab's previously visited path through the same bound mount.
    public func reopen(_ folderNames: [String], from expected: KoofrRESTFolderPage) async throws -> KoofrRESTFolderPage {
        _ = try checkedPage(expected)
        return try await load(folderNames)
    }

    public func openFolder(_ itemID: UUID, in expected: KoofrRESTFolderPage) async throws -> KoofrRESTFolderPage {
        let shown = try checkedPage(expected)
        guard let item = shown.items.first(where: { $0.id == itemID }), item.isFolder else {
            throw KoofrRESTFailure.changed
        }
        return try await load(shown.folderNames + [item.name], selecting: item)
    }

    public func openParent(in expected: KoofrRESTFolderPage) async throws -> KoofrRESTFolderPage {
        let shown = try checkedPage(expected)
        guard !shown.folderNames.isEmpty else { throw KoofrRESTFailure.changed }
        return try await load(Array(shown.folderNames.dropLast()))
    }

    public func disconnect() async {
        client = nil
        binding = nil
        page = nil
        originalTextGrants.removeAll()
        if let pending {
            pending.cancel()
            await pending.drain()
        }
    }

    private func checkedPage(_ expected: KoofrRESTFolderPage) throws -> KoofrRESTFolderPage {
        guard client != nil else { throw KoofrRESTFailure.closed }
        guard let page, page.id == expected.id else { throw KoofrRESTFailure.changed }
        return page
    }

    private func load(_ trail: [String], selecting item: KoofrRESTListedItem? = nil,
                      matchingSavedAccount account: Data? = nil) async throws -> KoofrRESTFolderPage {
        try Task.checkCancellation()
        guard let client else { throw KoofrRESTFailure.closed }
        guard pending == nil else { throw KoofrRESTFailure.busy }
        let expected = binding
        let worker = Task { try await client.observe(trail, selecting: item, expecting: expected, matchingSavedAccount: account) }
        pending = .init(cancel: { worker.cancel() }, drain: { _ = await worker.result })
        defer { pending = nil }
        let observed = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
        try Task.checkCancellation()
        guard self.client != nil else { throw KoofrRESTFailure.closed }
        binding = observed.binding
        page = observed.page
        originalTextGrants.removeAll()
        return observed.page
    }
}

extension KoofrRESTSession {
    public static var maximumDownloadBytes: Int { 4 << 20 }
    public static var maximumSingleDownloadBytes: Int { 64 << 20 }
    static var stagedDownloadSizes: ClosedRange<Int> { (maximumDownloadBytes + 1)...maximumSingleDownloadBytes }

    public func inspectFolderDownload(_ id: UUID, in expected: KoofrRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFolderDownload {
        let shown = try checkedPage(expected)
        guard let item = shown.folderDownloadSource(id) else { throw KoofrRESTFailure.folderDownloadUnavailable }
        let snapshot = try await runFileCopyWork(in: shown, allowingNestedFolder: true) { client, binding in
            try await client.captureDownloadFolder(item, in: shown, binding: binding, deadline: .now + .seconds(45), confirming: current)
        }
        guard await current() else { throw KoofrRESTFailure.changed }
        _ = try checkedPage(shown)
        return .init(pageID: shown.id, itemID: item.id, nameBytes: Data(item.name.utf8), snapshot: snapshot)
    }

    public func prepareFolderDownload(_ download: KoofrRESTFolderDownload, in expected: KoofrRESTFolderPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing selection: FileOperationSelection? = nil, progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedDirectoryPlan {
        let shown = try checkedPage(expected)
        guard destination.isFileURL, destination.host == nil || destination.host == "", shown.id == download.pageID,
              let item = shown.folderDownloadSource(download.itemID), item.name.utf8.elementsEqual(download.nameBytes),
              await current() else { throw KoofrRESTFailure.changed }
        let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
            chosenCloudRoots: chosenCloudRoots)
        let name = destination.lastPathComponent
        try await operations.checkLocalFolderDownload(target, name: name,
            longestPathBytes: download.snapshot.manifest.longestPathBytes, observing: selection)
        guard await current() else { throw KoofrRESTFailure.changed }
        let contents = try await runFileCopyWork(in: shown, allowingNestedFolder: true) { client, binding in
            try await client.readDownloadFolder(download.snapshot, of: item, in: shown, binding: binding,
                retaining: access, progress: progress, confirming: current)
        }
        guard await current() else { throw KoofrRESTFailure.changed }
        _ = try checkedPage(shown)
        let producer = CloudFolderDownloadProducer(manifest: download.snapshot.manifest, contents: contents, access: access)
        let plan = try await operations.prepareLocalFolderDownload(target, name: name) { check in
            try check()
            return producer
        }
        do {
            try Task.checkCancellation()
            guard await current() else { throw KoofrRESTFailure.changed }
            _ = try checkedPage(shown)
            return plan
        } catch {
            await operations.discardUnusedReceivedDirectory(plan)
            throw error
        }
    }

    /// Prepare one checksum-checked file for the existing marked local receive worker.
    public func prepareFileDownload(id: UUID, in expected: KoofrRESTFolderPage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing selection: FileOperationSelection? = nil, stagingIn stateDirectory: URL? = nil,
        receivedBytes: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan {
        try Task.checkCancellation()
        let shown = try checkedPage(expected)
        guard let client, let binding else { throw KoofrRESTFailure.closed }
        guard pending == nil else { throw KoofrRESTFailure.busy }
        guard destination.isFileURL, destination.host == nil || destination.host == "",
              let item = shown.localDownloadSource(id) else {
            throw KoofrRESTFailure.changed
        }
        guard !item.canStageDownload || stateDirectory != nil else { throw KoofrRESTFailure.downloadStagingUnavailable }
        let worker = Task {
            let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            let name = destination.lastPathComponent
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: selection)
            guard await current() else { throw KoofrRESTFailure.changed }
            let producer: CloudDownloadProducer
            if item.canStageDownload, let stateDirectory, let stamps = shown.folderDownloadStamps {
                let body = try await client.stageDownload(item, beneath: shown.folderNames, binding: binding,
                    folderStamps: stamps, in: stateDirectory, progress: receivedBytes, confirming: current)
                producer = .init(staged: body, access: access)
            } else {
                let body = try await client.download(item, beneath: shown.folderNames, binding: binding, confirming: current)
                producer = .init(body: body, access: access)
            }
            let plan: ReceivedFilePlan
            do {
                guard await current() else { throw KoofrRESTFailure.changed }
                plan = try await operations.prepareLocalDownload(target, name: name) { check in
                    try check()
                    return producer
                }
            } catch {
                await producer.closeAndDrain()
                throw error
            }
            if Task.isCancelled {
                await operations.discardUnusedReceivedFile(plan)
                throw CancellationError()
            }
            return plan
        }
        pending = .init(cancel: { worker.cancel() }, drain: {
            if case .success(let unused) = await worker.result { await operations.discardUnusedReceivedFile(unused) }
        })
        defer { pending = nil }
        let plan = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
        do {
            guard await current() else { throw KoofrRESTFailure.changed }
            try Task.checkCancellation()
            _ = try checkedPage(shown)
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }
}

private struct KoofrRESTMetadataClient: Sendable {
    typealias Transport = @Sendable (URLRequest, Int) async throws -> BoundedProviderHTTPS.Reply
    typealias Stream = @Sendable (URLRequest, Int, @Sendable (BoundedProviderHTTPS.Reply) throws -> Void,
                                  @Sendable (Data, Int) async throws -> Void) async throws -> Void

    struct Binding: Equatable, Sendable {
        let userID: String
        let mountID: String
        let origin: String

        var recordAccount: Data {
            let fields = ["Traverse Koofr root copy v1", userID, mountID, origin]
            return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)))
        }
    }

    struct Observation: Sendable {
        let binding: Binding
        let page: KoofrRESTFolderPage
        let folderStamps: [Int64]
    }

    private struct User: Decodable {
        let id: String
        let email: String
    }

    private struct MountList: Decodable {
        let mounts: [Mount]
    }

    private struct Mount: Decodable {
        struct Owner: Decodable { let id: String }
        struct Permissions: Decodable {
            let read: Bool?
            let owner: Bool?
            let permitsUpload: Bool
            enum CodingKeys: String, CodingKey { case read = "READ", owner = "OWNER", write, alternateWrite = "WRITE" }

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                read = try fields.decodeIfPresent(Bool.self, forKey: .read)
                owner = try fields.decodeIfPresent(Bool.self, forKey: .owner)
                let reported = [CodingKeys.write, .alternateWrite].filter { fields.contains($0) }
                permitsUpload = !reported.isEmpty && reported.allSatisfy { (try? fields.decode(Bool.self, forKey: $0)) == true }
            }
        }

        private struct Space: Decodable {
            let bytes: UInt64?

            init(from decoder: any Decoder) {
                // Koofr's mount details report space in whole MiB.
                guard let units = try? decoder.singleValueContainer().decode(Int64.self),
                      let mib = UInt64(exactly: units) else { bytes = nil; return }
                let result = mib.multipliedReportingOverflow(by: 1 << 20)
                bytes = result.overflow ? nil : result.partialValue
            }
        }

        let id: String
        let type: String?
        let origin: String?
        let online: Bool?
        let owner: Owner?
        let permissions: Permissions?
        let isPrimary: Bool?
        let isShared: Bool?
        let isDir: Bool?
        private let spaceUsed: Space?
        private let spaceTotal: Space?

        var storageUsage: KoofrRESTStorageUsage? {
            guard let used = spaceUsed?.bytes, let total = spaceTotal?.bytes, total > 0, used <= total else { return nil }
            return .init(usedBytes: used, totalBytes: total)
        }

        func ownedPrimary(for userID: String) -> Binding? {
            guard KoofrRESTMetadataClient.isIdentifier(id), id.lowercased() != "primary",
                  type == "device", let origin, KoofrRESTMetadataClient.isIdentifier(origin),
                  isPrimary == true, isShared == false, online == true, isDir != false, owner?.id == userID,
                  permissions?.read == true, permissions?.owner == true
            else { return nil }
            return Binding(userID: userID, mountID: id, origin: origin)
        }
    }

    private struct FileList: Decodable {
        let files: [File]
    }

    private struct File: Decodable {
        let name: String
        let type: String
        let modified: Int64?
        let size: Int64?
        let path: String?
        let hash: String?
    }

    private static let host = "app.koofr.net"
    private static let profileBytes = 16 << 10
    private static let mountBytes = 96 << 10
    private static let listingBytes = 192 << 10
    private static let maxMounts = 128
    private static let maxItems = 512
    private static let queryUnreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    let credentials: KoofrRESTCredentials
    private let send: Transport
    private let receive: Stream
    private var permitsNewFiles: Bool { credentials.permitsNewFiles }
    private var permitsNewFolders: Bool { credentials.permitsNewFolders == true }
    private var permitsNewFilesInFolders: Bool { credentials.permitsNewFilesInFolders == true }
    private var permitsFileCopiesInFolders: Bool { credentials.permitsFileCopiesInFolders == true }
    private var permitsOriginalTextSave: Bool { credentials.permitsOriginalTextSave == true }
    private var permitsFileMove: Bool { credentials.permitsFileMove == true }
    private var authorization: String { credentials.authorization }

    init(email: String, appPassword: String, permitsNewFiles: Bool = false, permitsNewFolders: Bool = false,
         permitsNewFilesInFolders: Bool = false, permitsFileCopiesInFolders: Bool = false,
         permitsOriginalTextSave: Bool = false,
         permitsOriginalTextSaveInFolders: Bool = false, permitsFileRename: Bool = false, permitsFileRenameInFolders: Bool = false,
         permitsFileMove: Bool = false,
         receive: @escaping Stream, send: @escaping Transport) throws {
        let credentials = KoofrRESTCredentials(email: email, appPassword: appPassword, permitsNewFiles: permitsNewFiles,
            permitsNewFolders: permitsNewFolders ? true : nil, permitsNewFilesInFolders: permitsNewFilesInFolders ? true : nil,
            permitsFileCopiesInFolders: permitsFileCopiesInFolders ? true : nil,
            permitsOriginalTextSave: permitsOriginalTextSave ? true : nil,
            permitsOriginalTextSaveInFolders: permitsOriginalTextSaveInFolders ? true : nil,
            permitsFileRename: permitsFileRename ? true : nil, permitsFileRenameInFolders: permitsFileRenameInFolders ? true : nil,
            permitsFileMove: permitsFileMove ? true : nil)
        try credentials.validate()
        self.credentials = credentials
        self.send = send
        self.receive = receive
    }

    func observe(_ trail: [String], selecting item: KoofrRESTListedItem?,
                 expecting expected: Binding?, matchingSavedAccount account: Data? = nil) async throws -> Observation {
        guard trail.count <= KoofrRESTPath.maximumDepth else { throw KoofrRESTFailure.responseLimit }
        guard trail.allSatisfy(KoofrRESTPath.isComponent) else { throw KoofrRESTFailure.changed }
        let path = KoofrRESTPath.absolute(trail)
        guard path.utf8.count <= KoofrRESTPath.maximumBytes else { throw KoofrRESTFailure.responseLimit }
        let binding = try await readBinding(expecting: expected)
        guard account.map({ $0 == binding.recordAccount }) != false else { throw KoofrRESTFailure.changed }
        let mountRoute = "/mounts/" + binding.mountID
        let mount = try await json(Mount.self, at: mountRoute, limit: Self.mountBytes)
        guard mount.ownedPrimary(for: binding.userID) == binding else { throw KoofrRESTFailure.changed }

        let filesRoute = mountRoute + "/files"
        let before = try await observeDirectories(trail, at: filesRoute)
        if let item, before.last.map(\.modified) != .some(item.modifiedMilliseconds) { throw KoofrRESTFailure.changed }
        let listed = try await json(FileList.self, at: filesRoute + "/list", path: path, limit: Self.listingBytes)
        let items = try Self.items(listed.files, parent: path)
        let after = try await observeDirectories(trail, at: filesRoute)
        guard after.map(\.modified) == before.map(\.modified) else { throw KoofrRESTFailure.changed }
        _ = try await readBinding(expecting: binding)
        let writable = items.count < Self.maxItems && mount.permissions?.permitsUpload == true
        let writableRoot = writable && trail.isEmpty
        let directoryStamps = after == before ? before.compactMap(\.writeStamp) : []
        let mayCopyFile = (trail.isEmpty ? permitsNewFiles : permitsFileCopiesInFolders) && directoryStamps.count == trail.count
        let mayCreateFile = mayCopyFile || (!trail.isEmpty && permitsNewFilesInFolders && directoryStamps.count == trail.count)
        let maySaveText = permitsTextSave(in: trail) && directoryStamps.count == trail.count
        let mayRenameFile = permitsRename(in: trail) && directoryStamps.count == trail.count
        return Observation(binding: binding, page: .init(id: UUID(), items: items, folderNames: trail,
            accountDisplayName: credentials.email, storageUsage: mount.storageUsage,
            canOfferFileCopies: writable && mayCopyFile, canOfferFolderCreation: writableRoot && permitsNewFolders,
            account: binding.recordAccount,
            fileRenameFolderStamps: writable && mayRenameFile ? directoryStamps : nil,
            fileMoveFolderStamps: writable && permitsFileMove && directoryStamps.count == trail.count ? directoryStamps : nil,
            originalTextFolderStamps: writable && maySaveText ? directoryStamps : nil,
            newFileFolderStamps: writable && mayCreateFile ? directoryStamps : nil,
            folderDownloadStamps: directoryStamps.count == trail.count ? directoryStamps : nil), folderStamps: directoryStamps)
    }

    private func permitsTextSave(in folderNames: [String]) -> Bool {
        folderNames.isEmpty ? permitsOriginalTextSave : credentials.permitsOriginalTextSaveInFolders == true
    }

    private func permitsRename(in folderNames: [String]) -> Bool {
        folderNames.isEmpty ? credentials.permitsFileRename == true : credentials.permitsFileRenameInFolders == true
    }

    private func readBinding(expecting expected: Binding?, requiringWrite: Bool = false) async throws -> Binding {
        let user = try await json(User.self, at: "/user", limit: Self.profileBytes)
        guard Self.isIdentifier(user.id), KoofrRESTCredentials.isEmail(user.email), user.email.lowercased() == credentials.email.lowercased()
        else { throw KoofrRESTFailure.changed }
        if let expected, user.id != expected.userID { throw KoofrRESTFailure.changed }
        let mounts = try await json(MountList.self, at: "/mounts", limit: Self.mountBytes).mounts
        guard mounts.count <= Self.maxMounts else { throw KoofrRESTFailure.responseLimit }
        let primary = mounts.filter { $0.isPrimary == true }
        let distinctIDs = Set(mounts.map { $0.id.lowercased() })
        guard distinctIDs.count == mounts.count, primary.count == 1,
              let storage = primary.first, let binding = storage.ownedPrimary(for: user.id)
        else { throw KoofrRESTFailure.changed }
        if let expected, binding != expected { throw KoofrRESTFailure.changed }
        guard !requiringWrite || storage.permissions?.permitsUpload == true else { throw KoofrRESTFileCopyFailure.unavailable }
        return binding
    }

    private struct DirectoryObservation: Equatable {
        let modified: Int64?
        let writeStamp: Int64?
    }

    private func observeDirectories(_ trail: [String], at filesRoute: String) async throws -> [DirectoryObservation] {
        var path = ""
        var directories: [DirectoryObservation] = []
        for name in trail {
            path += "/" + name
            directories.append(try await observeDirectory(named: name, path: path, at: filesRoute))
        }
        return directories
    }

    private func observeDirectory(named name: String, path: String, at filesRoute: String) async throws -> DirectoryObservation {
        let file = try await json(File.self, at: filesRoute + "/info", path: path, limit: Self.profileBytes)
        guard file.type == "dir", file.name.utf8.elementsEqual(name.utf8),
              (file.modified ?? 0) >= 0, Self.matchesPath(file.path, path)
        else { throw KoofrRESTFailure.changed }
        let writeStamp = file.path?.utf8.elementsEqual(path.utf8) == true && (file.modified ?? 0) > 0 ? file.modified : nil
        return .init(modified: file.modified, writeStamp: writeStamp)
    }

    private static func items(_ files: [File], parent: String) throws -> [KoofrRESTListedItem] {
        guard files.count <= maxItems else { throw KoofrRESTFailure.responseLimit }
        var names = Set<String>()
        var rows: [KoofrRESTListedItem] = []
        rows.reserveCapacity(files.count)
        for file in files {
            let equivalentName = file.name.folding(options: [.caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            let location = (parent == "/" ? "" : parent) + "/" + file.name
            guard KoofrRESTPath.isComponent(file.name), names.insert(equivalentName).inserted,
                  file.type == "file" || file.type == "dir", (file.modified ?? 0) >= 0, (file.size ?? 0) >= 0,
                  matchesPath(file.path, location)
            else { throw KoofrRESTFailure.unexpectedReply }
            rows.append(.init(id: UUID(), name: file.name, isFolder: file.type == "dir",
                              byteCount: file.type == "file" ? file.size : nil, modifiedMilliseconds: file.modified,
                              downloadMD5: file.type == "file" ? Self.canonicalMD5(file.hash) : nil))
        }
        return rows
    }

    func captureDownloadFolder(_ item: KoofrRESTListedItem, in page: KoofrRESTFolderPage, binding: Binding,
        deadline: ContinuousClock.Instant, confirming current: @MainActor @Sendable () -> Bool) async throws
        -> KoofrFolderDownloadInventory {
        try await checkFolderDownload(before: deadline, confirming: current)
        guard let shownStamps = page.folderDownloadStamps, let rootStamp = item.modifiedMilliseconds else {
            throw KoofrRESTFailure.folderDownloadUnavailable
        }
        _ = try await readBinding(expecting: binding)
        let route = "/mounts/" + binding.mountID
        let mount = try await json(Mount.self, at: route, limit: Self.mountBytes)
        guard mount.ownedPrimary(for: binding.userID) == binding else { throw KoofrRESTFailure.changed }
        let filesRoute = route + "/files"
        let ancestors = try await observeDirectories(page.folderNames, at: filesRoute)
        guard ancestors.compactMap(\.writeStamp) == shownStamps else { throw KoofrRESTFailure.changed }

        var nodes = [DownloadTreeManifest.Node(components: [], size: nil)]
        var stamps: [Int64] = []
        var members: [KoofrFolderDownloadInventory.Member] = []
        var remainingBytes = UInt64(KoofrRESTSession.maximumDownloadBytes)

        func walk(_ relative: [Data], trail: [String], name: String, modified: Int64, ancestors: [Int64]) async throws {
            try await checkFolderDownload(before: deadline, confirming: current)
            let path = KoofrRESTPath.absolute(trail)
            let directory = try await observeDirectory(named: name, path: path, at: filesRoute)
            guard directory.writeStamp == modified else { throw KoofrRESTFailure.changed }
            let parentStamps = ancestors + [modified]
            stamps.append(modified)
            let inventory = try await json(FileList.self, at: filesRoute + "/list", path: path, limit: Self.listingBytes)
            guard inventory.files.count <= CloudFolderDownloadProducer.maximumFiles + CloudFolderDownloadProducer.maximumFolders else {
                throw KoofrRESTFailure.folderDownloadUnavailable
            }
            let rows = try Self.items(inventory.files, parent: path).sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
            for row in rows {
                try await checkFolderDownload(before: deadline, confirming: current)
                let literal = Data(row.name.utf8), child = relative + [literal], childTrail = trail + [row.name]
                guard child.count <= CloudFolderDownloadProducer.maximumDepth, DownloadTreeManifest.localName(literal) != nil,
                      KoofrRESTPath.absolute(childTrail).utf8.count <= KoofrRESTPath.maximumBytes,
                      let stamp = row.modifiedMilliseconds else { throw KoofrRESTFailure.folderDownloadUnavailable }
                if row.isFolder {
                    guard stamp > 0, stamps.count <= CloudFolderDownloadProducer.maximumFolders,
                          KoofrRESTPath.validFolderNames(childTrail) else { throw KoofrRESTFailure.folderDownloadUnavailable }
                    nodes.append(.init(components: child, size: nil))
                    try await walk(child, trail: childTrail, name: row.name, modified: stamp, ancestors: parentStamps)
                } else {
                    guard row.canOfferDownload, let size = row.byteCount, let bytes = UInt64(exactly: size), bytes <= remainingBytes,
                          let md5 = row.downloadMD5, members.count < CloudFolderDownloadProducer.maximumFiles
                    else { throw KoofrRESTFailure.folderDownloadUnavailable }
                    remainingBytes -= bytes
                    nodes.append(.init(components: child, size: bytes))
                    members.append(.init(name: literal, parentTrail: trail.map { Data($0.utf8) }, parentStamps: parentStamps,
                        size: size, modified: stamp, md5: md5))
                }
            }
            guard try await observeDirectory(named: name, path: path, at: filesRoute) == directory else {
                throw KoofrRESTFailure.changed
            }
        }

        try await walk([], trail: page.folderNames + [item.name], name: item.name, modified: rootStamp, ancestors: shownStamps)
        guard try await observeDirectories(page.folderNames, at: filesRoute) == ancestors else { throw KoofrRESTFailure.changed }
        _ = try await readBinding(expecting: binding)
        try await checkFolderDownload(before: deadline, confirming: current)
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw KoofrRESTFailure.folderDownloadUnavailable }
        return .init(manifest: manifest, directoryStamps: stamps, files: members)
    }

    func readDownloadFolder(_ expected: KoofrFolderDownloadInventory, of item: KoofrRESTListedItem,
        in page: KoofrRESTFolderPage, binding: Binding, retaining access: any Sendable,
        progress: (@MainActor @Sendable (Int) -> Void)?, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> [CloudDownloadProducer] {
        let deadline = ContinuousClock.now + .seconds(120)
        func requireInventory() async throws {
            let currentInventory = try await captureDownloadFolder(item, in: page, binding: binding, deadline: deadline, confirming: current)
            guard currentInventory == expected else { throw KoofrRESTFailure.changed }
        }
        try await requireInventory()
        var bodies: [CloudDownloadProducer] = []
        for (index, file) in expected.files.enumerated() {
            try await checkFolderDownload(before: deadline, confirming: current)
            let trail = file.parentTrail.map { String(decoding: $0, as: UTF8.self) }
            let bytes = try await download(file.item, beneath: trail, binding: binding, requiringExactPath: true,
                requiringFolderStamps: file.parentStamps, confirming: current)
            bodies.append(.init(body: bytes, access: access))
            await progress?(index + 1)
        }
        try await requireInventory()
        return bodies
    }

    private func checkFolderDownload(before deadline: ContinuousClock.Instant,
        confirming current: @MainActor @Sendable () -> Bool) async throws {
        try Task.checkCancellation()
        guard .now < deadline else { throw KoofrRESTFailure.unavailable }
        guard await current() else { throw KoofrRESTFailure.changed }
    }

    private func json<Value: Decodable>(_ type: Value.Type, at route: String, path: String? = nil,
                                       limit: Int) async throws -> Value {
        let reply = try await get(route, path: path, limit: limit)
        guard let value = try? JSONDecoder().decode(type, from: reply.body)
        else { throw KoofrRESTFailure.unexpectedReply }
        return value
    }

    private func readRequest(_ route: String, path: String?, content: Bool) throws -> URLRequest {
        var address = URLComponents()
        address.scheme = "https"
        address.host = Self.host
        address.path = (content ? "/content/api/v2" : "/api/v2") + route
        if let path {
            guard let encoded = path.addingPercentEncoding(withAllowedCharacters: Self.queryUnreserved)
            else { throw KoofrRESTFailure.unexpectedReply }
            address.percentEncodedQuery = "path=" + encoded
        }
        guard let url = address.url else { throw KoofrRESTFailure.unexpectedReply }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue(content ? "*/*" : "application/json", forHTTPHeaderField: "Accept")
        if content { request.setValue("identity", forHTTPHeaderField: "Accept-Encoding") }
        return request
    }

    private func get(_ route: String, path: String? = nil, limit: Int) async throws -> BoundedProviderHTTPS.Reply {
        try await get(readRequest(route, path: path, content: false), limit: limit)
    }

    private func get(_ request: URLRequest, limit: Int) async throws -> BoundedProviderHTTPS.Reply {
        try Task.checkCancellation()
        let reply: BoundedProviderHTTPS.Reply
        do {
            reply = try await send(request, limit)
        } catch BoundedProviderHTTPS.Failure.responseLimit {
            throw KoofrRESTFailure.responseLimit
        } catch BoundedProviderHTTPS.Failure.unavailable {
            throw KoofrRESTFailure.unavailable
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw KoofrRESTFailure.unexpectedReply
        }
        try Task.checkCancellation()
        try Self.checkReadStatus(reply.status)
        guard reply.body.count <= limit else { throw KoofrRESTFailure.responseLimit }
        return reply
    }

    private static func checkReadStatus(_ status: Int) throws {
        switch status {
        case 200: break
        case 401, 403: throw KoofrRESTFailure.accessDenied
        case 404: throw KoofrRESTFailure.changed
        case 429, 500...599: throw KoofrRESTFailure.unavailable
        default: throw KoofrRESTFailure.unexpectedReply
        }
    }

    private static func matchesPath(_ offered: String?, _ path: String) -> Bool {
        guard let offered, !offered.isEmpty else { return true }
        return offered.utf8.elementsEqual(path.utf8)
    }

    private static func isIdentifier(_ value: String) -> Bool {
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

}

extension KoofrRESTSession {
    public static var maximumEditorDraftBytes: Int { 64 << 10 }

    public static func acceptsNewFileName(_ name: String) -> Bool { KoofrRESTFileCopyIntent.validName(name) }

    public static func acceptsTextCopyName(_ name: String, differingFrom original: String) -> Bool {
        acceptsNewFileName(name) && KoofrRESTFileCopyIntent.comparisonName(name) != KoofrRESTFileCopyIntent.comparisonName(original)
    }

    public func readPreviewBytes(id: UUID, in expected: KoofrRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        let shown = try checkedPage(expected)
        guard let item = shown.items.first(where: { $0.id == id && $0.canOfferDownload }) else {
            throw KoofrRESTFailure.changed
        }
        return try await runFileCopyWork(in: shown, allowingNestedFolder: true) { client, binding in
            try await client.download(item, beneath: shown.folderNames, binding: binding, confirming: current)
        }
    }

    public func readEditorDraft(id: UUID, in expected: KoofrRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTEditorDraft {
        let shown = try checkedPage(expected)
        guard let item = shown.editorDraftSource(id) else { throw KoofrRESTFileCopyFailure.unsupportedText }
        let permit: KoofrRESTEditorDraft.SavePermit? = shown.canOfferOriginalTextSave
            && KoofrRESTTextRevision.acceptsName(item.name) && item.textRevision != nil
            ? .init(id: UUID(), scope: shown.originalTextScope) : nil
        let draft: KoofrRESTEditorDraft = try await runFileCopyWork(in: shown, allowingNestedFolder: true) { client, binding in
            let bytes = try await client.download(item, beneath: shown.folderNames, binding: binding, confirming: current)
            guard await current() else { throw KoofrRESTFailure.changed }
            guard let contents = try? TextDocumentValue.original(bytes), contents.format.encoding == .utf8,
                  contents.encoded == bytes else { throw KoofrRESTFileCopyFailure.unsupportedText }
            return .init(account: binding.recordAccount, folderNames: shown.folderNames, original: item,
                         savePermit: permit, contents: contents)
        }
        _ = try checkedPage(shown)
        if let permit, let revision = item.textRevision {
            originalTextGrants[Data(item.name.utf8)] = .init(id: permit.id, revision: revision)
        }
        return draft
    }

    public func checkEditorOriginal(_ draft: KoofrRESTEditorDraft, in expected: KoofrRESTFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> TextDocumentValue {
        let item = try checkedEditorOriginal(draft, in: expected)
        return try await runFileCopyWork(in: expected, allowingNestedFolder: true) { client, binding in
            try await client.requireDraftOriginal(draft, item: item, in: binding, confirming: current)
            return draft.contents
        }
    }

    public func saveOriginalText(_ contents: TextDocumentValue, of draft: KoofrRESTEditorDraft, in expected: KoofrRESTFolderPage,
        history: KoofrRESTOriginalTextHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTOriginalTextOutcome {
        try await saveOriginalText(contents, of: draft, in: expected, history: history, advancingDraft: false, confirming: current).outcome
    }

    public func saveOriginalTextAdvancingDraft(_ contents: TextDocumentValue, of draft: KoofrRESTEditorDraft,
        in expected: KoofrRESTFolderPage, history: KoofrRESTOriginalTextHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTOriginalTextSaveResult {
        try await saveOriginalText(contents, of: draft, in: expected, history: history, advancingDraft: true, confirming: current)
    }

    public func validateOriginalTextDraftForSave(_ draft: KoofrRESTEditorDraft, in expected: KoofrRESTFolderPage) throws {
        _ = try checkedOriginalText(draft, in: checkedPage(expected))
    }

    private func checkedOriginalText(_ draft: KoofrRESTEditorDraft, in shown: KoofrRESTFolderPage) throws
        -> (item: KoofrRESTListedItem, revision: KoofrRESTTextRevision, folderStamps: [Int64]) {
        guard let folderStamps = shown.originalTextFolderStamps else { throw KoofrRESTOriginalTextFailure.unavailable }
        guard let permit = draft.savePermit, let item = shown.saveItem(for: draft), let revision = item.textRevision,
              let grant = originalTextGrants[Data(item.name.utf8)], grant.id == permit.id, grant.revision == revision,
              draft.account == binding?.recordAccount else { throw KoofrRESTOriginalTextFailure.changed }
        return (item, revision, folderStamps)
    }

    private func saveOriginalText(_ contents: TextDocumentValue, of draft: KoofrRESTEditorDraft, in expected: KoofrRESTFolderPage,
        history: KoofrRESTOriginalTextHistory, advancingDraft: Bool,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTOriginalTextSaveResult {
        let shown = try checkedPage(expected)
        let (item, revision, folderStamps) = try checkedOriginalText(draft, in: shown)
        let bytes = contents.encoded
        guard contents.format.encoding == .utf8, contents.format.bom == draft.contents.format.bom,
              bytes.count <= Self.maximumEditorDraftBytes, let reopened = try? TextDocumentValue.original(bytes),
              reopened.format.encoding == .utf8, reopened.encoded == bytes else { throw KoofrRESTOriginalTextFailure.invalidText }
        guard bytes != draft.contents.encoded else { throw KoofrRESTOriginalTextFailure.unchanged }
        guard pending == nil else { throw KoofrRESTFailure.busy }
        originalTextGrants.removeValue(forKey: Data(item.name.utf8))
        let (outcome, verified, refreshed) = try await runFileCopyWork(in: shown, allowingNestedFolder: true,
            deliveringSettlement: true) { client, binding
            -> (KoofrRESTOriginalTextOutcome, KoofrRESTListedItem?, KoofrRESTMetadataClient.Observation?) in
            try await client.requireDraftOriginal(draft, item: item, in: binding, requiringExactPath: true, confirming: current)
            try Task.checkCancellation()
            let intent = KoofrRESTOriginalTextIntent(account: binding.recordAccount, name: item.name, folderNames: shown.folderNames,
                revision: revision, original: draft.contents.encoded, submitted: bytes)
            let (outcome, verified) = try await Self.submitOriginalText(bytes, intent: intent, using: client, in: binding,
                matchingFolderStamps: folderStamps, history: history, confirming: current)
            guard advancingDraft, verified != nil, !Task.isCancelled, await current()
            else { return (outcome, verified, nil) }
            let refreshed = try? await client.observe(shown.folderNames, selecting: nil, expecting: binding)
            guard !Task.isCancelled, await current() else { return (outcome, verified, nil) }
            return (outcome, verified, refreshed)
        }
        guard let refreshed, !Task.isCancelled, (try? checkedPage(shown)) != nil, binding == refreshed.binding
        else { return .init(outcome: outcome, refreshedPage: nil, nextDraft: nil) }
        var refreshedPage = refreshed.page
        if refreshedPage.matchesOriginalTextFolder(shown) {
            refreshedPage.originalTextScope = shown.originalTextScope
            originalTextGrants = refreshedPage.items.reduce(into: [:]) { retained, row in
                let key = Data(row.name.utf8)
                if let grant = originalTextGrants[key], row.textRevision == grant.revision { retained[key] = grant }
            }
        } else {
            originalTextGrants.removeAll()
        }
        page = refreshedPage
        let nextDraft: KoofrRESTEditorDraft?
        if outcome == .verified(localBackupRetained: false), let verified, let revision = verified.textRevision,
           refreshedPage.canOfferOriginalTextSave {
            let permit = KoofrRESTEditorDraft.SavePermit(id: UUID(), scope: refreshedPage.originalTextScope)
            let draft = KoofrRESTEditorDraft(account: refreshed.binding.recordAccount, folderNames: shown.folderNames,
                original: verified, savePermit: permit, contents: reopened)
            if refreshedPage.canSaveOriginal(from: draft) {
                originalTextGrants[Data(verified.name.utf8)] = .init(id: permit.id, revision: revision)
                nextDraft = draft
            } else { nextDraft = nil }
        } else { nextDraft = nil }
        return .init(outcome: outcome, refreshedPage: refreshedPage, nextDraft: nextDraft)
    }

    private static func submitOriginalText(_ bytes: Data, intent: KoofrRESTOriginalTextIntent, using client: KoofrRESTMetadataClient,
        in binding: KoofrRESTMetadataClient.Binding, matchingFolderStamps: [Int64], history: KoofrRESTOriginalTextHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> (KoofrRESTOriginalTextOutcome, KoofrRESTListedItem?) {
        guard await current() else { throw KoofrRESTOriginalTextFailure.changed }
        let held = try await history.add(intent)
        defer { withExtendedLifetime(held) {} }
        let request: URLRequest
        do {
            let copies = KoofrRESTFileCopyHistory(stateDirectory: history.stateDirectory)
            let renames = KoofrRESTFileRenameHistory(stateDirectory: history.stateDirectory)
            guard try await !copies.overlaps(intent),
                  try await !renames.contains(account: intent.account, name: intent.name, beneath: intent.folderNames) else {
                throw KoofrRESTOriginalTextFailure.awaitingReview
            }
            let reading = try await client.originalTextItem(intent, in: binding, matchingFolderStamps: matchingFolderStamps)
            guard reading.textRevision == intent.originalRevision else { throw KoofrRESTOriginalTextFailure.changed }
            try await history.revalidate(held)
            request = try client.makeOriginalTextUpload(bytes, intent: intent, in: binding)
            guard await current() else { throw KoofrRESTOriginalTextFailure.changed }
            try Task.checkCancellation()
        } catch {
            guard await history.retireSettled(held) else { return (.notSubmittedWithBackup, nil) }
            throw error
        }
        do {
            // The request carries the old server witnesses and is sent once.
            guard let reported = try await client.sendOriginalTextUpload(request, intent: intent) else {
                return (.conflict(localBackupRetained: !(await history.retireSettled(held))), nil)
            }
            // The accepted upload already owns this readback. Editor focus
            // still governs delivery of a refreshed page and another Save.
            try Task.checkCancellation()
            let item = try await client.originalTextItem(intent, in: binding)
            guard item.textRevision == reported else { return (.needsReview, nil) }
            let readback = try await client.download(item, beneath: intent.folderNames, binding: binding,
                requiringExactPath: true, confirming: { !Task.isCancelled })
            guard readback == bytes, intent.matchesSubmission(readback) else { return (.needsReview, nil) }
            try await history.revalidate(held)
            return (.verified(localBackupRetained: !(await history.retireSettled(held))), item)
        } catch { return (.needsReview, nil) }
    }

    public func pendingOriginalTextSaves(in expected: KoofrRESTFolderPage, history: KoofrRESTOriginalTextHistory) async throws
        -> [KoofrRESTOriginalTextReview] {
        let shown = try checkedPage(expected)
        guard let binding else { throw KoofrRESTFailure.closed }
        let entries = try await history.pending(binding.recordAccount)
        _ = try checkedPage(shown)
        return entries
    }

    public func checkOriginalTextSave(_ review: KoofrRESTOriginalTextReview, in expected: KoofrRESTFolderPage,
        history: KoofrRESTOriginalTextHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTOriginalTextState {
        try await runFileCopyWork(in: expected, allowingNestedFolder: true) { client, binding in
            let intent = review.intent
            guard binding.recordAccount == intent.account, await current() else { throw KoofrRESTOriginalTextFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            let item: KoofrRESTListedItem
            do { item = try await client.originalTextItem(intent, in: binding) }
            catch is CancellationError { throw CancellationError() }
            catch { return .unavailable }
            let data = try await client.download(item, beneath: intent.folderNames, binding: binding,
                requiringExactPath: true, confirming: current)
            try await history.revalidate(held)
            guard await current() else { throw KoofrRESTOriginalTextFailure.changed }
            if intent.matchesSubmission(data) { return .matchesSavedText }
            return data == intent.original ? .matchesPreviousText : .different
        }
    }

    public func originalTextBackup(_ review: KoofrRESTOriginalTextReview, in expected: KoofrRESTFolderPage,
        history: KoofrRESTOriginalTextHistory) async throws -> TextDocumentValue {
        let shown = try checkedPage(expected)
        guard binding?.recordAccount == review.intent.account else { throw KoofrRESTOriginalTextFailure.changed }
        let held = try await history.reserve(review)
        defer { withExtendedLifetime(held) {} }
        try await history.revalidate(held)
        _ = try checkedPage(shown)
        return try TextDocumentValue.original(review.intent.original)
    }

    public func clearOriginalTextSave(_ review: KoofrRESTOriginalTextReview, in expected: KoofrRESTFolderPage,
        history: KoofrRESTOriginalTextHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        try await runFileCopyWork(in: expected, allowingNestedFolder: true, deliveringSettlement: true) { _, binding in
            guard binding.recordAccount == review.intent.account, await current() else { throw KoofrRESTOriginalTextFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw KoofrRESTOriginalTextFailure.changed }
            try Task.checkCancellation()
            try await history.retire(held)
        }
    }

    public func publishTextCopy(_ contents: TextDocumentValue, named name: String, of draft: KoofrRESTEditorDraft,
        in expected: KoofrRESTFolderPage, history: KoofrRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileCopyOutcome {
        let item = try checkedEditorOriginal(draft, in: expected)
        guard let client, let binding else { throw KoofrRESTFailure.closed }
        guard Self.acceptsTextCopyName(name, differingFrom: draft.name) else { throw KoofrRESTFileCopyFailure.invalidName }
        let bytes = contents.encoded
        guard contents.format.encoding == .utf8, bytes.count <= Self.maximumEditorDraftBytes
        else { throw KoofrRESTFileCopyFailure.unsupportedText }
        return try await createFileCopy(named: name, in: expected, history: history, confirming: current,
            reading: { bytes }, validating: { _ in
                try await client.requireDraftOriginal(draft, item: item, in: binding,
                    requiringExactPath: !expected.folderNames.isEmpty, confirming: current)
            })
    }

    private func checkedEditorOriginal(_ draft: KoofrRESTEditorDraft, in expected: KoofrRESTFolderPage) throws -> KoofrRESTListedItem {
        let shown = try checkedPage(expected)
        guard binding?.recordAccount == draft.account,
              let item = shown.originalItem(for: draft) else { throw KoofrRESTFailure.changed }
        return item
    }

    public func createEmptyFile(named name: String, in expected: KoofrRESTFolderPage, history: KoofrRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileCopyOutcome {
        try await createFileCopy(named: name, in: expected, history: history, permittingNestedEmptyFile: true,
            settlingAfterFocusChange: true, confirming: current, reading: { Data() }, validating: { _ in })
    }

    public func createFolder(named name: String, in expected: KoofrRESTFolderPage, history: KoofrRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileCopyOutcome {
        try await createFileCopy(named: name, in: expected, history: history, creatingFolder: true, confirming: current,
            reading: { Data() }, validating: { _ in })
    }

    public func duplicateFile(id: UUID, named name: String, in expected: KoofrRESTFolderPage, history: KoofrRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileCopyOutcome {
        let shown = try checkedPage(expected)
        guard let client, let binding, let selected = shown.duplicateSource(id) else { throw KoofrRESTFileCopyFailure.unavailable }
        guard Self.acceptsTextCopyName(name, differingFrom: selected.name) else { throw KoofrRESTFileCopyFailure.invalidName }
        let read: @Sendable () async throws -> Data = {
            try await client.download(selected, beneath: shown.folderNames, binding: binding,
                requiringExactPath: !shown.folderNames.isEmpty, confirming: current)
        }
        return try await createFileCopy(named: name, in: shown, history: history, confirming: current, reading: read,
                                     validating: { bytes in
            guard try await read() == bytes else {
                throw KoofrRESTFailure.changed
            }
        })
    }

    public func copyFile(id: UUID, in sourcePage: KoofrRESTFolderPage, named name: String, to receiver: KoofrRESTSession,
        destination: KoofrRESTFolderPage, history: KoofrRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileCopyOutcome {
        guard receiver !== self else { throw KoofrRESTFileCopyFailure.unavailable }
        let shown = try checkedPage(sourcePage)
        guard let item = shown.items.first(where: { $0.id == id && $0.canOfferDownload }) else {
            throw KoofrRESTFileCopyFailure.unavailable
        }
        // Keep the sender occupied until the receiver has settled its existing
        // checked publisher. The receiver refuses an already busy session.
        return try await runFileCopyWork(in: shown, allowingNestedFolder: true, deliveringSettlement: true) { client, binding in
            let read: @Sendable () async throws -> Data = {
                try await client.download(item, beneath: shown.folderNames, binding: binding,
                    requiringExactPath: true, confirming: current)
            }
            return try await receiver.createFileCopy(named: name, in: destination, history: history, confirming: current,
                reading: read, validating: { bytes in
                    guard try await read() == bytes else { throw KoofrRESTFailure.changed }
                })
        }
    }

    public func uploadFileCopy(_ source: KoofrRESTUploadSelection, named name: String, in expected: KoofrRESTFolderPage,
        excluding roots: [URL], history: KoofrRESTFileCopyHistory,
        reportingReadback progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileCopyOutcome {
        try await createFileCopy(named: name, in: expected, history: history, settlingAfterFocusChange: true,
            maximumBytes: KoofrRESTUploadSelection.maximumSingleFileBytes, reportingReadback: progress, confirming: current,
            reading: { try await source.read(excluding: roots) }, validating: { bytes in
                guard try await source.read(excluding: roots) == bytes else { throw KoofrRESTFileCopyFailure.localFileChanged }
            })
    }

    public func uploadFileCopies(_ sources: [KoofrRESTUploadSelection], in expected: KoofrRESTFolderPage,
        excluding roots: [URL], history: KoofrRESTFileCopyHistory,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> CloudUploadGroupReport {
        let shown = try checkedPage(expected)
        guard shown.maximumUploadFiles > 1 else { throw KoofrRESTFileCopyFailure.unavailable }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        guard CloudUploadGroup.valid(files, acceptsName: Self.acceptsNewFileName, matches: {
            KoofrRESTFileCopyIntent.comparisonName($0) == KoofrRESTFileCopyIntent.comparisonName($1)
        }) else { throw KoofrRESTFileCopyFailure.invalidName }
        return try await runFileCopyWork(in: shown, deliveringSettlement: true) { client, binding in
            guard await current() else { throw CancellationError() }
            try await client.requireVacantWritableRoot(files.map(\.name), with: binding, creatingFolder: false)
            return await CloudUploadGroup.perform(files, checkingSlot: { _ in
                guard await current() else { throw CancellationError() }
            }, reporting: progress, writing: { file in
                let outcome = try await Self.publishFileCopy(named: file.name, creatingFolder: false, in: shown, client: client,
                    binding: binding, history: history, settlingAfterFocusChange: true, confirming: current, reading: {
                        try await file.source.read(excluding: roots)
                    }, validating: { contents in
                        guard try await file.source.read(excluding: roots) == contents else {
                            throw KoofrRESTFileCopyFailure.localFileChanged
                        }
                    })
                switch outcome {
                case .verified(false): return .verified
                case .verified(true): return .verifiedWithRecord
                case .nameInUse(false): throw KoofrRESTFileCopyFailure.nameInUse
                case .nameInUse(true), .notSubmitted: return .stoppedWithRecord
                case .needsReview: return .unconfirmed
                }
            }, message: { error in
                (error as? KoofrRESTFileCopyFailure)?.userMessage ?? "Traverse couldn’t verify the selected Koofr upload."
            })
        }
    }

    private func createFileCopy(named name: String, in expected: KoofrRESTFolderPage, history: KoofrRESTFileCopyHistory,
        creatingFolder: Bool = false, permittingNestedEmptyFile: Bool = false, settlingAfterFocusChange: Bool = false,
        maximumBytes: Int = KoofrRESTUploadSelection.maximumBytes, reportingReadback progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool, reading read: @escaping @Sendable () async throws -> Data,
        validating validate: @escaping @Sendable (Data) async throws -> Void) async throws -> KoofrRESTFileCopyOutcome {
        let shown = try checkedPage(expected)
        let permitsFile = permittingNestedEmptyFile ? shown.canOfferNewFile : shown.canOfferFileCopies
        guard creatingFolder ? shown.canOfferFolderCreation : permitsFile
        else { throw KoofrRESTFileCopyFailure.unavailable }
        guard Self.acceptsNewFileName(name), KoofrRESTPath.absolute(shown.folderNames + [name]).utf8.count <= KoofrRESTPath.maximumBytes
        else { throw KoofrRESTFileCopyFailure.invalidName }
        guard !KoofrRESTMetadataClient.contains(name, in: shown.items) else { throw KoofrRESTFileCopyFailure.nameInUse }
        return try await runFileCopyWork(in: shown, allowingNestedFolder: true, deliveringSettlement: true) { client, binding in
            try await Self.publishFileCopy(named: name, creatingFolder: creatingFolder, in: shown, client: client, binding: binding,
                history: history, settlingAfterFocusChange: settlingAfterFocusChange, maximumBytes: maximumBytes,
                reportingReadback: progress, confirming: current, reading: read, validating: validate)
        }
    }

    private static func publishFileCopy(named name: String, creatingFolder: Bool, in shown: KoofrRESTFolderPage, client: KoofrRESTMetadataClient,
        binding: KoofrRESTMetadataClient.Binding, history: KoofrRESTFileCopyHistory, settlingAfterFocusChange: Bool,
        maximumBytes: Int = KoofrRESTUploadSelection.maximumBytes, reportingReadback progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool, reading read: () async throws -> Data,
        validating validate: (Data) async throws -> Void) async throws -> KoofrRESTFileCopyOutcome {
        func requireVacancy() async throws {
            try await client.requireVacantDestination(name, in: shown, with: binding, creatingFolder: creatingFolder)
        }
        guard await current() else { throw KoofrRESTFailure.changed }
        try await requireVacancy()
        guard await current() else { throw KoofrRESTFailure.changed }
        let bytes = try await read()
        guard bytes.count <= maximumBytes else { throw KoofrRESTFailure.responseLimit }
        let intent = KoofrRESTFileCopyIntent(account: binding.recordAccount, name: name, bytes: bytes,
            creatingFolder: creatingFolder, folderNames: shown.folderNames)
        let held = try await history.add(intent)
        defer { withExtendedLifetime(held) {} }
        let request: URLRequest
        do {
            let saves = KoofrRESTOriginalTextHistory(stateDirectory: history.stateDirectory)
            let renames = KoofrRESTFileRenameHistory(stateDirectory: history.stateDirectory)
            guard try await !saves.overlaps(intent),
                  try await !renames.contains(account: intent.account, name: intent.name, beneath: intent.folderNames) else {
                throw KoofrRESTFileCopyFailure.awaitingReview
            }
            if shown.folderNames.isEmpty { try await requireVacancy() }
            try await validate(bytes)
            if !shown.folderNames.isEmpty { try await requireVacancy() }
            try await history.revalidate(held)
            request = try client.makeFileCopyRequest(intent, bytes: bytes, binding: binding)
            guard await current() else { throw KoofrRESTFailure.changed }
            try Task.checkCancellation()
        } catch {
            guard await retireFileCopy(held, in: history) else { return .notSubmitted }
            throw error
        }
        do {
            let reply = try await client.submitFileCopy(request, intent: intent)
            guard reply else { return .nameInUse(localRecordRetained: !(await retireFileCopy(held, in: history))) }
            try Task.checkCancellation()
            // The accepted local upload owns its readback. Focus still
            // governs admission of the next file, and Stop cancels readback.
            let verifyCurrent: @MainActor @Sendable () -> Bool = if settlingAfterFocusChange { { !Task.isCancelled } } else { current }
            let verified = try await client.confirmFileCopy(intent, in: binding, requireEmptyFolder: creatingFolder,
                uploadedBytes: bytes, reportingReadback: progress, confirming: verifyCurrent)
            guard verified == (creatingFolder ? .folderVisible : .matches) else { return .needsReview }
            try await history.revalidate(held)
            return .verified(localRecordRetained: !(await retireFileCopy(held, in: history)))
        } catch { return .needsReview }
    }

    public func pendingFileCopies(in expected: KoofrRESTFolderPage, history: KoofrRESTFileCopyHistory) async throws
        -> [KoofrRESTFileCopyReview] {
        let shown = try checkedPage(expected)
        guard let binding else { throw KoofrRESTFileCopyFailure.unavailable }
        let pending = try await history.pending(binding.recordAccount)
        _ = try checkedPage(shown)
        return pending.filter { $0.intent.isVisible(from: shown.folderNames) }
    }

    public func checkFileCopy(_ review: KoofrRESTFileCopyReview, in expected: KoofrRESTFolderPage,
        history: KoofrRESTFileCopyHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> KoofrRESTFileCopyState {
        try await runFileCopyWork(in: expected, allowingNestedFolder: true) { client, binding in
            guard binding.recordAccount == review.intent.account, review.intent.isVisible(from: expected.folderNames),
                  await current() else { throw KoofrRESTFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            let result = try await client.confirmFileCopy(held.intent, in: binding, confirming: current)
            try await history.revalidate(held)
            guard await current() else { throw KoofrRESTFailure.changed }
            return result
        }
    }

    public func clearFileCopyRecord(_ review: KoofrRESTFileCopyReview, in expected: KoofrRESTFolderPage,
        history: KoofrRESTFileCopyHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        try await runFileCopyWork(in: expected, allowingNestedFolder: true, deliveringSettlement: true) { _, binding in
            guard binding.recordAccount == review.intent.account, review.intent.isVisible(from: expected.folderNames),
                  await current() else { throw KoofrRESTFailure.changed }
            let held = try await history.reserve(review)
            guard await current() else { throw KoofrRESTFailure.changed }
            try await history.retire(held)
        }
    }

    private func runFileCopyWork<Value: Sendable>(in expected: KoofrRESTFolderPage, allowingNestedFolder: Bool = false,
        deliveringSettlement: Bool = false,
        _ use: @escaping @Sendable (KoofrRESTMetadataClient, KoofrRESTMetadataClient.Binding) async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        let shown = try checkedPage(expected)
        guard allowingNestedFolder || shown.folderNames.isEmpty, let client, let binding else { throw KoofrRESTFileCopyFailure.unavailable }
        guard pending == nil else { throw KoofrRESTFailure.busy }
        let worker = Task { try await use(client, binding) }
        pending = .init(cancel: { worker.cancel() }, drain: { _ = await worker.result })
        defer { pending = nil }
        let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
        if !deliveringSettlement {
            try Task.checkCancellation()
            _ = try checkedPage(shown)
        }
        return result
    }

    private static func retireFileCopy(_ held: KoofrRESTFileCopyHistory.Reservation, in history: KoofrRESTFileCopyHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(held); return true }
            catch { return false }
        }.value
    }
}

extension KoofrRESTSession {
    public func renameFile(id: UUID, to name: String, in expected: KoofrRESTFolderPage,
        history: KoofrRESTFileRenameHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> KoofrRESTFileRenameOutcome {
        let shown = try checkedPage(expected)
        guard let item = shown.renameSource(id) else { throw KoofrRESTFileRenameFailure.unavailable }
        guard shown.acceptsFileRenameName(name, differingFrom: item.name) else { throw KoofrRESTFileRenameFailure.invalidName }
        guard !shown.showsName(name) else { throw KoofrRESTFileRenameFailure.nameInUse }
        return try await relocateFile(item, as: name, in: shown, history: history, confirming: current)
    }

    public func moveFile(id: UUID, in expected: KoofrRESTFolderPage, to receiver: KoofrRESTSession,
        destination: KoofrRESTFolderPage, history: KoofrRESTFileRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileRenameOutcome {
        let shown = try checkedPage(expected)
        guard receiver !== self, shown.canMoveFile(id, to: destination), let item = shown.relocatableSource(id) else {
            throw KoofrRESTFileRenameFailure.unavailable
        }
        guard !destination.showsName(item.name) else { throw KoofrRESTFileRenameFailure.nameInUse }
        return try await receiver.runFileCopyWork(in: destination, allowingNestedFolder: true, deliveringSettlement: true) { client, binding in
            guard binding.recordAccount == shown.account else { throw KoofrRESTFileRenameFailure.changed }
            return try await self.relocateFile(item, as: item.name, in: shown, movingTo: (destination, client, binding),
                history: history, confirming: current)
        }
    }

    private typealias MoveTarget = (page: KoofrRESTFolderPage, client: KoofrRESTMetadataClient, binding: KoofrRESTMetadataClient.Binding)

    private func relocateFile(_ item: KoofrRESTListedItem, as name: String, in shown: KoofrRESTFolderPage,
        movingTo target: MoveTarget? = nil, history: KoofrRESTFileRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileRenameOutcome {
        let moving = target != nil
        guard let revision = item.renameRevision, let stamps = moving ? shown.fileMoveFolderStamps : shown.fileRenameFolderStamps else {
            throw KoofrRESTFileRenameFailure.unavailable
        }
        let folder = shown.folderNames
        return try await runFileCopyWork(in: shown, allowingNestedFolder: true, deliveringSettlement: true) { client, binding in
            func requirePlacement() async throws {
                try await client.requireRelocationSource(item, beneath: folder, stamps: stamps, in: binding,
                    vacantName: moving ? nil : name, moving: moving)
                if let target {
                    try await target.client.requireMoveDestination(target.page, name: name, in: target.binding)
                }
            }
            guard await current() else { throw KoofrRESTFileRenameFailure.changed }
            try await requirePlacement()
            let bytes = try await client.download(item, beneath: folder, binding: binding, requiringExactPath: true,
                requiringFolderStamps: stamps, confirming: current)
            guard await current() else { throw KoofrRESTFileRenameFailure.changed }
            try Task.checkCancellation()
            let intent = KoofrRESTFileRenameIntent(account: binding.recordAccount, beneath: folder, original: item.name, destination: name,
                movingTo: target?.page.folderNames, revision: revision, bytes: bytes)
            let held = try await history.add(intent)
            defer { withExtendedLifetime(held) {} }
            let request: URLRequest
            do {
                // All three Koofr writers reserve their own immutable record
                // before checking the other namespace. Overlapping writes
                // cannot both pass even in separate app processes.
                let copies = KoofrRESTFileCopyHistory(stateDirectory: history.stateDirectory)
                let saves = KoofrRESTOriginalTextHistory(stateDirectory: history.stateDirectory)
                guard try await !copies.overlaps(intent), try await !saves.overlaps(intent) else {
                    throw KoofrRESTFileRenameFailure.awaitingReview
                }
                try await history.revalidate(held)
                try await requirePlacement()
                request = try client.makeFileRename(intent, in: binding)
                guard await current() else { throw KoofrRESTFileRenameFailure.changed }
                try Task.checkCancellation()
            } catch {
                guard await history.retireSettled(held) else { return .notSubmitted }
                throw error
            }
            do {
                let accepted = try await client.submitFileRename(request, intent: intent)
                let observed = try await client.observeFileRename(intent, in: binding,
                    allowingUnrelatedDestination: !accepted, confirming: current)
                guard observed == (accepted ? .newName : .originalName) else { return .needsReview }
                try await history.revalidate(held)
                let retained = !(await history.retireSettled(held))
                return accepted ? .verified(localRecordRetained: retained) : .conflict(localRecordRetained: retained)
            } catch { return .needsReview }
        }
    }

    public func pendingFileRenames(in expected: KoofrRESTFolderPage, history: KoofrRESTFileRenameHistory) async throws
        -> [KoofrRESTFileRenameReview] {
        let shown = try checkedPage(expected)
        guard let binding else { throw KoofrRESTFailure.closed }
        let reviews = try await history.pending(binding.recordAccount)
        _ = try checkedPage(shown)
        return reviews
    }

    public func checkFileRename(_ review: KoofrRESTFileRenameReview, in expected: KoofrRESTFolderPage,
        history: KoofrRESTFileRenameHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> KoofrRESTFileRenameState {
        try await runFileCopyWork(in: expected, allowingNestedFolder: true) { client, binding in
            guard binding.recordAccount == review.intent.account, await current() else { throw KoofrRESTFileRenameFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            let result = try await client.observeFileRename(held.intent, in: binding, confirming: current)
            try await history.revalidate(held)
            guard await current() else { throw KoofrRESTFileRenameFailure.changed }
            return result
        }
    }

    public func clearFileRenameRecord(_ review: KoofrRESTFileRenameReview, in expected: KoofrRESTFolderPage,
        history: KoofrRESTFileRenameHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        try await runFileCopyWork(in: expected, allowingNestedFolder: true, deliveringSettlement: true) { _, binding in
            guard binding.recordAccount == review.intent.account, await current() else { throw KoofrRESTFileRenameFailure.changed }
            let held = try await history.reserve(review)
            guard await current() else { throw KoofrRESTFileRenameFailure.changed }
            try await history.retire(held)
        }
    }
}

private extension KoofrRESTMetadataClient {
    func requireRelocationSource(_ expected: KoofrRESTListedItem, beneath folder: [String], stamps: [Int64], in binding: Binding,
                                 vacantName: String?, moving: Bool) async throws {
        let (items, actualStamps) = try await renameItems(beneath: folder, in: binding, requiringWrite: true, moving: moving)
        guard actualStamps == stamps else { throw KoofrRESTFileRenameFailure.changed }
        if let vacantName, Self.contains(vacantName, in: items) { throw KoofrRESTFileRenameFailure.nameInUse }
        guard items.contains(where: {
            $0.name.utf8.elementsEqual(expected.name.utf8) && $0.renameRevision == expected.renameRevision
        }) else { throw KoofrRESTFileRenameFailure.changed }
        let parent = KoofrRESTPath.absolute(folder)
        let path = KoofrRESTPath.absolute(folder + [expected.name])
        let files = "/mounts/" + binding.mountID + "/files"
        let file = try await json(File.self, at: files + "/info", path: path, limit: Self.profileBytes)
        guard file.path?.utf8.elementsEqual(path.utf8) == true, file.name.utf8.elementsEqual(expected.name.utf8),
              try Self.items([file], parent: parent).first?.renameRevision == expected.renameRevision,
              folder.isEmpty || file.hash == expected.renameRevision?.md5,
              try await renameStamps(beneath: folder, at: files) == stamps
        else { throw KoofrRESTFileRenameFailure.changed }
    }

    func requireMoveDestination(_ page: KoofrRESTFolderPage, name: String, in binding: Binding) async throws {
        let observed = try await renameItems(beneath: page.folderNames, in: binding, requiringWrite: true, moving: true)
        guard observed.stamps == page.fileMoveFolderStamps else { throw KoofrRESTFileRenameFailure.changed }
        guard !Self.contains(name, in: observed.items) else { throw KoofrRESTFileRenameFailure.nameInUse }
    }

    func makeFileRename(_ intent: KoofrRESTFileRenameIntent, in binding: Binding) throws -> URLRequest {
        struct Move: Encodable {
            let toMountId: String
            let toPath: String
            let ifModified: Int64
            let ifSize: Int64
            let ifHash: String
        }
        try intent.validate()
        let permitted = intent.destinationFolder != nil ? permitsFileMove : permitsRename(in: intent.folderNames)
        guard permitted, intent.account == binding.recordAccount,
              let encoded = intent.originalPath.addingPercentEncoding(withAllowedCharacters: Self.queryUnreserved)
        else { throw KoofrRESTFileRenameFailure.changed }
        var address = URLComponents()
        address.scheme = "https"
        address.host = Self.host
        address.path = "/api/v2.1/mounts/" + binding.mountID + "/files/move"
        address.percentEncodedQuery = "path=" + encoded
        guard let url = address.url else { throw KoofrRESTFailure.unexpectedReply }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "PUT"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Move(toMountId: binding.mountID, toPath: intent.destinationPath,
            ifModified: intent.revision.modified, ifSize: intent.revision.size, ifHash: intent.revision.md5))
        return request
    }

    func submitFileRename(_ request: URLRequest, intent: KoofrRESTFileRenameIntent) async throws -> Bool {
        struct Accepted: Decodable { let name: String }
        try Task.checkCancellation()
        let reply = try await send(request, Self.profileBytes)
        if reply.status == 409 { return false }
        guard reply.status == 200, reply.body.count <= Self.profileBytes,
              let reported = try? JSONDecoder().decode(Accepted.self, from: reply.body),
              reported.name.utf8.elementsEqual(intent.destination.utf8) else { throw KoofrRESTFailure.unexpectedReply }
        return true
    }

    func observeFileRename(_ intent: KoofrRESTFileRenameIntent, in binding: Binding, allowingUnrelatedDestination: Bool = false,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileRenameState {
        guard intent.account == binding.recordAccount, await current() else { throw KoofrRESTFileRenameFailure.changed }
        let destination = KoofrRESTFileCopyIntent.comparisonName(intent.destination)
        func matchingPosition(source: [KoofrRESTListedItem], target: [KoofrRESTListedItem])
            -> (state: KoofrRESTFileRenameState, row: KoofrRESTListedItem)? {
            func exact(_ name: String, in rows: [KoofrRESTListedItem]) -> KoofrRESTListedItem? {
                rows.first { $0.name.utf8.elementsEqual(name.utf8) && $0.renameRevision == intent.revision }
            }
            if let old = exact(intent.original, in: source) {
                let slot = target.first { KoofrRESTFileCopyIntent.comparisonName($0.name) == destination }
                guard slot == nil || (allowingUnrelatedDestination && slot?.renameRevision != intent.revision) else { return nil }
                return (.originalName, old)
            }
            guard !Self.contains(intent.original, in: source), let renamed = exact(intent.destination, in: target) else { return nil }
            return (.newName, renamed)
        }
        func observePositions() async throws -> (position: (state: KoofrRESTFileRenameState, row: KoofrRESTListedItem)?,
                                                  source: [Int64], target: [Int64]) {
            let original = try await renameItems(beneath: intent.folderNames, in: binding)
            let target = if let folder = intent.destinationFolder { try await renameItems(beneath: folder, in: binding) } else { original }
            return (matchingPosition(source: original.items, target: target.items), original.stamps, target.stamps)
        }
        let before = try await observePositions()
        guard let (state, row) = before.position else { return .different }
        let folder = state == .originalName ? intent.folderNames : intent.targetFolderNames
        let actual = try await download(row, beneath: folder, binding: binding, requiringExactPath: true,
            requiringFolderStamps: state == .originalName ? before.source : before.target, confirming: current)
        let after = try await observePositions()
        guard await current() else { throw KoofrRESTFileRenameFailure.changed }
        return before.source == after.source && before.target == after.target && intent.matches(actual)
            && after.position?.state == state ? state : .different
    }

    func renameItems(beneath folder: [String], in binding: Binding, requiringWrite: Bool = false, moving: Bool = false) async throws
        -> (items: [KoofrRESTListedItem], stamps: [Int64]) {
        guard KoofrRESTPath.validFolderNames(folder), !requiringWrite || (moving ? permitsFileMove : permitsRename(in: folder))
        else { throw KoofrRESTFileRenameFailure.unavailable }
        _ = try await readBinding(expecting: binding, requiringWrite: requiringWrite)
        let route = "/mounts/" + binding.mountID
        let mount = try await json(Mount.self, at: route, limit: Self.mountBytes)
        guard mount.ownedPrimary(for: binding.userID) == binding,
              !requiringWrite || mount.permissions?.permitsUpload == true else { throw KoofrRESTFileRenameFailure.changed }
        let files = route + "/files"
        let path = KoofrRESTPath.absolute(folder)
        let before = try await renameStamps(beneath: folder, at: files)
        let list = try await json(FileList.self, at: files + "/list", path: path, limit: Self.listingBytes)
        guard list.files.count < Self.maxItems else { throw KoofrRESTFailure.responseLimit }
        let items = try Self.items(list.files, parent: path)
        guard try await renameStamps(beneath: folder, at: files) == before else { throw KoofrRESTFileRenameFailure.changed }
        _ = try await readBinding(expecting: binding, requiringWrite: requiringWrite)
        return (items, before)
    }

    func renameStamps(beneath folder: [String], at files: String) async throws -> [Int64] {
        let stamps = try await observeDirectories(folder, at: files).compactMap(\.writeStamp)
        guard stamps.count == folder.count else { throw KoofrRESTFileRenameFailure.changed }
        return stamps
    }
}

private extension KoofrRESTMetadataClient {
    func requireDraftOriginal(_ draft: KoofrRESTEditorDraft, item: KoofrRESTListedItem, in binding: Binding,
        requiringExactPath: Bool = false,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        guard binding.recordAccount == draft.account, await current() else { throw KoofrRESTFailure.changed }
        let bytes = try await download(item, beneath: draft.folderNames, binding: binding,
            requiringExactPath: requiringExactPath, confirming: current)
        guard await current(), bytes == draft.contents.encoded else { throw KoofrRESTFailure.changed }
    }

    static func contains(_ name: String, in items: [KoofrRESTListedItem]) -> Bool {
        let compared = KoofrRESTFileCopyIntent.comparisonName(name)
        return items.contains { KoofrRESTFileCopyIntent.comparisonName($0.name) == compared }
    }

    func requireVacantDestination(_ name: String, in shown: KoofrRESTFolderPage, with binding: Binding,
                                  creatingFolder: Bool) async throws {
        if shown.folderNames.isEmpty {
            try await requireVacantWritableRoot([name], with: binding, creatingFolder: creatingFolder)
            return
        }
        guard !creatingFolder, permitsNewFilesInFolders || permitsFileCopiesInFolders, let stamps = shown.newFileFolderStamps else {
            throw KoofrRESTFileCopyFailure.unavailable
        }
        _ = try await readBinding(expecting: binding, requiringWrite: true)
        let current = try await observe(shown.folderNames, selecting: nil, expecting: binding).page
        guard current.newFileFolderStamps == stamps else { throw KoofrRESTFailure.changed }
        guard !Self.contains(name, in: current.items) else { throw KoofrRESTFileCopyFailure.nameInUse }
    }

    func requireVacantWritableRoot(_ names: [String], with binding: Binding, creatingFolder: Bool) async throws {
        guard creatingFolder ? permitsNewFolders : permitsNewFiles else { throw KoofrRESTFileCopyFailure.unavailable }
        _ = try await readBinding(expecting: binding, requiringWrite: true)
        let route = "/mounts/" + binding.mountID
        let listed = try await json(FileList.self, at: route + "/files/list", path: "/", limit: Self.listingBytes)
        let items = try Self.items(listed.files, parent: "/")
        guard names.count <= Self.maxItems - items.count else { throw KoofrRESTFailure.responseLimit }
        guard names.allSatisfy({ !Self.contains($0, in: items) }) else { throw KoofrRESTFileCopyFailure.nameInUse }
        let mount = try await json(Mount.self, at: route, limit: Self.mountBytes)
        guard mount.ownedPrimary(for: binding.userID) == binding, mount.permissions?.permitsUpload == true
        else { throw KoofrRESTFileCopyFailure.unavailable }
    }

    func makeFileCopyRequest(_ intent: KoofrRESTFileCopyIntent, bytes: Data, binding: Binding) throws -> URLRequest {
        try intent.validate()
        if intent.createsFolder {
            struct Folder: Encodable { let name: String }
            guard permitsNewFolders, intent.account == binding.recordAccount, bytes.isEmpty
            else { throw KoofrRESTFailure.changed }
            var address = URLComponents()
            address.scheme = "https"
            address.host = Self.host
            address.path = "/api/v2/mounts/" + binding.mountID + "/files/folder"
            address.percentEncodedQuery = "path=%2F"
            guard let url = address.url else { throw KoofrRESTFailure.unexpectedReply }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "POST"
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(Folder(name: intent.name))
            return request
        }
        let allowed = switch intent.version {
        case 1: permitsNewFiles
        case 2: permitsNewFilesInFolders || permitsFileCopiesInFolders
        case 3: permitsFileCopiesInFolders
        default: false
        }
        guard allowed,
              intent.account == binding.recordAccount, intent.matches(bytes),
              let encodedName = intent.name.addingPercentEncoding(withAllowedCharacters: Self.queryUnreserved),
              let encodedPath = intent.folderPath.addingPercentEncoding(withAllowedCharacters: Self.queryUnreserved)
        else { throw KoofrRESTFailure.changed }
        let boundary = "Traverse-" + UUID().uuidString
        guard bytes.range(of: Data(("--" + boundary).utf8)) == nil else { throw KoofrRESTFailure.unexpectedReply }
        let opening = "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"file\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n"
        var form = Data(opening.utf8)
        form.append(bytes)
        form.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        var address = URLComponents()
        address.scheme = "https"
        address.host = Self.host
        address.path = "/content/api/v2/mounts/" + binding.mountID + "/files/put"
        let refuseOverwrite = intent.version == 3 ? "&overwrite=false" : ""
        address.percentEncodedQuery = "path=" + encodedPath + "&filename=" + encodedName + "&info=true&autorename=false" + refuseOverwrite
        guard let url = address.url else { throw KoofrRESTFailure.unexpectedReply }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        request.httpBody = form
        return request
    }

    func submitFileCopy(_ request: URLRequest, intent: KoofrRESTFileCopyIntent) async throws -> Bool {
        let response = try await send(request, Self.profileBytes)
        if response.status == 409 { return false }
        if intent.createsFolder {
            guard [200, 201].contains(response.status) else { throw KoofrRESTFailure.unexpectedReply }
            return true
        }
        guard response.status == 200, response.body.count <= Self.profileBytes,
              let file = try? JSONDecoder().decode(File.self, from: response.body),
              file.type == "file", file.name.utf8.elementsEqual(intent.name.utf8), file.size == Int64(intent.byteCount),
              Self.matchesPath(file.path, intent.itemPath), let modified = file.modified, modified >= 0,
              intent.folderNames.isEmpty || file.path?.utf8.elementsEqual(intent.itemPath.utf8) == true,
              Self.canonicalMD5(file.hash) == intent.md5 else { throw KoofrRESTFailure.unexpectedReply }
        return true
    }

    func confirmFileCopy(_ intent: KoofrRESTFileCopyIntent, in binding: Binding, requireEmptyFolder: Bool = false,
        uploadedBytes: Data? = nil, reportingReadback progress: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileCopyState {
        guard intent.account == binding.recordAccount, await current() else { throw KoofrRESTFailure.changed }
        let observed = try await observe(intent.folderNames, selecting: nil, expecting: binding)
        let key = KoofrRESTFileCopyIntent.comparisonName(intent.name)
        guard let item = observed.page.items.first(where: { KoofrRESTFileCopyIntent.comparisonName($0.name) == key })
        else { return .missing }
        guard item.name.utf8.elementsEqual(intent.name.utf8) else { return .different }
        if intent.createsFolder {
            guard item.isFolder else { return .different }
            if requireEmptyFolder {
                let child = try await observe([item.name], selecting: item, expecting: binding)
                guard child.page.items.isEmpty else { return .different }
            }
            guard await current() else { throw KoofrRESTFailure.changed }
            return .folderVisible
        }
        guard item.canOfferDownload || item.canStageDownload,
              item.byteCount == Int64(intent.byteCount), item.downloadMD5 == intent.md5 else { return .different }
        if item.canStageDownload {
            return try await confirmLargerUpload(item, intent: intent, in: binding, folderStamps: observed.folderStamps,
                uploadedBytes: uploadedBytes, reporting: progress, confirming: current)
        }
        let exactNestedCopy = intent.version == 3
        if exactNestedCopy, observed.folderStamps.count != intent.folderNames.count { throw KoofrRESTFailure.changed }
        let body = try await download(item, beneath: intent.folderNames, binding: binding, requiringExactPath: exactNestedCopy,
            requiringFolderStamps: exactNestedCopy ? observed.folderStamps : nil, confirming: current)
        guard await current() else { throw KoofrRESTFailure.changed }
        return intent.matches(body) ? .matches : .different
    }

    private func confirmLargerUpload(_ item: KoofrRESTListedItem, intent: KoofrRESTFileCopyIntent, in binding: Binding,
        folderStamps: [Int64], uploadedBytes: Data?, reporting progress: (@MainActor @Sendable (Int, Int) -> Void)?,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KoofrRESTFileCopyState {
        guard intent.byteCount <= KoofrRESTUploadSelection.maximumSingleFileBytes,
              folderStamps.count == intent.folderNames.count, uploadedBytes.map({ $0.count == intent.byteCount }) != false
        else { return .different }
        let digest = ProviderStreamDigest(length: intent.byteCount, changed: KoofrRESTFailure.unexpectedReply, expectedMD5: intent.md5)
        let result = try await receiveCheckedDownload(item, beneath: intent.folderNames, binding: binding, requiringExactPath: true,
            requiringFolderStamps: folderStamps, confirming: current) { request, count, _ in
            await progress?(0, count)
            try await receive(request, count, { reply in
                try Self.checkReadStatus(reply.status)
                try Self.checkDownloadHeaders(reply, length: count)
            }, { chunk, offset in
                try Task.checkCancellation()
                try await digest.append(chunk, at: offset)
                if let uploadedBytes {
                    let start = uploadedBytes.startIndex + offset
                    guard uploadedBytes[start..<start + chunk.count] == chunk else { throw KoofrRESTFailure.changed }
                }
                let received = offset + chunk.count
                if received == count || received >> 20 != offset >> 20 {
                    guard await current() else { throw KoofrRESTFailure.changed }
                    await progress?(received, count)
                }
            })
            return try await digest.digest()
        }
        guard await current() else { throw KoofrRESTFailure.changed }
        return result == intent.sha256 ? .matches : .different
    }
}

private extension KoofrRESTMetadataClient {
    func originalTextItem(_ intent: KoofrRESTOriginalTextIntent, in binding: Binding,
                          matchingFolderStamps expected: [Int64]? = nil) async throws -> KoofrRESTListedItem {
        let requiringWrite = expected != nil
        guard binding.recordAccount == intent.account, !requiringWrite || permitsTextSave(in: intent.folderNames)
        else { throw KoofrRESTOriginalTextFailure.unavailable }
        _ = try await readBinding(expecting: binding, requiringWrite: requiringWrite)
        let root = "/mounts/" + binding.mountID
        if requiringWrite {
            let mount = try await json(Mount.self, at: root, limit: Self.mountBytes)
            guard mount.ownedPrimary(for: binding.userID) == binding, mount.permissions?.permitsUpload == true
            else { throw KoofrRESTOriginalTextFailure.unavailable }
        }
        let files = root + "/files"
        let prior = try await observeDirectories(intent.folderNames, at: files)
        let stamps = prior.compactMap(\.writeStamp)
        guard stamps.count == intent.folderNames.count, expected.map({ $0 == stamps }) != false else {
            throw KoofrRESTOriginalTextFailure.changed
        }
        let file = try await json(File.self, at: files + "/info", path: intent.itemPath, limit: Self.profileBytes)
        guard file.type == "file", file.name.utf8.elementsEqual(intent.nameBytes),
              file.path?.utf8.elementsEqual(intent.itemPath.utf8) == true,
              let item = try Self.items([file], parent: intent.folderPath).first, let revision = item.textRevision,
              revision.md5 == file.hash else { throw KoofrRESTOriginalTextFailure.changed }
        guard try await observeDirectories(intent.folderNames, at: files) == prior else { throw KoofrRESTOriginalTextFailure.changed }
        return item
    }

    func makeOriginalTextUpload(_ bytes: Data, intent: KoofrRESTOriginalTextIntent, in binding: Binding) throws -> URLRequest {
        try intent.validate()
        guard permitsTextSave(in: intent.folderNames), binding.recordAccount == intent.account, intent.matchesSubmission(bytes),
              let path = intent.folderPath.addingPercentEncoding(withAllowedCharacters: Self.queryUnreserved),
              let name = intent.name.addingPercentEncoding(withAllowedCharacters: Self.queryUnreserved)
        else { throw KoofrRESTOriginalTextFailure.changed }
        let old = intent.originalRevision
        var address = URLComponents()
        address.scheme = "https"
        address.host = Self.host
        address.path = "/content/api/v2.1/mounts/" + binding.mountID + "/files/put"
        // A server that doesn't recognize the conditional parameters receives
        // no permission to overwrite or choose a different name.
        address.percentEncodedQuery = "path=\(path)&filename=\(name)&autorename=false&overwrite=false&info=true&size=\(bytes.count)"
            + "&overwriteIfSize=\(old.bytes)&overwriteIfModified=\(old.modified)&overwriteIfHash=\(old.md5)"
        guard let url = address.url else { throw KoofrRESTFailure.unexpectedReply }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = bytes
        return request
    }

    func sendOriginalTextUpload(_ request: URLRequest, intent: KoofrRESTOriginalTextIntent) async throws -> KoofrRESTTextRevision? {
        let response = try await send(request, Self.profileBytes)
        if response.status == 409 { return nil }
        guard response.status == 200, response.body.count <= Self.profileBytes,
              let file = try? JSONDecoder().decode(File.self, from: response.body), file.type == "file",
              file.name.utf8.elementsEqual(intent.nameBytes), Self.matchesPath(file.path, intent.itemPath),
              file.size == Int64(intent.submittedSize), Self.canonicalMD5(file.hash) == intent.submittedMD5,
              let modified = file.modified, modified > 0 else { throw KoofrRESTFailure.unexpectedReply }
        return .init(bytes: intent.submittedSize, modified: modified, md5: intent.submittedMD5)
    }

    func download(_ item: KoofrRESTListedItem, beneath trail: [String], binding: Binding,
                  requiringExactPath: Bool = false, requiringFolderStamps: [Int64]? = nil,
                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        guard item.canOfferDownload else { throw KoofrRESTFailure.changed }
        return try await receiveCheckedDownload(item, beneath: trail, binding: binding, requiringExactPath: requiringExactPath,
            requiringFolderStamps: requiringFolderStamps, confirming: current) { request, count, md5 in
                let response = try await get(request, limit: count)
                try Self.checkDownloadHeaders(response, length: count)
                guard response.body.count == count,
                      Insecure.MD5.hash(data: response.body).map({ String(format: "%02x", Int($0)) }).joined() == md5
                else { throw KoofrRESTFailure.unexpectedReply }
                return response.body
            }
    }

    func stageDownload(_ item: KoofrRESTListedItem, beneath trail: [String], binding: Binding, folderStamps: [Int64],
        in stateDirectory: URL, progress: (@MainActor @Sendable (Int, Int) -> Void)?,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ProviderStagedTransferBody {
        guard item.canStageDownload, let size = item.byteCount, let bytes = Int(exactly: size), let md5 = item.downloadMD5
        else { throw KoofrRESTFailure.changed }
        let spool = try await ProviderTransferSpool.openKoofrDownload(in: stateDirectory, expectedBytes: bytes, md5: md5)
        do {
            return try await receiveCheckedDownload(item, beneath: trail, binding: binding, requiringExactPath: true,
                requiringFolderStamps: folderStamps, confirming: current) { request, count, _ in
                    try await receive(request, count, { reply in
                        try Self.checkReadStatus(reply.status)
                        try Self.checkDownloadHeaders(reply, length: count)
                    }, { chunk, offset in
                        try Task.checkCancellation()
                        try await spool.append(chunk, offset: offset)
                        let received = offset + chunk.count
                        if received == count || received >> 20 != offset >> 20 {
                            guard await current() else { throw KoofrRESTFailure.changed }
                            await progress?(received, count)
                        }
                    })
                    return try await spool.seal(expectedSHA256: nil)
                }
        } catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    private static func checkDownloadHeaders(_ response: BoundedProviderHTTPS.Reply, length: Int) throws {
        guard response.headers["Content-Length"] == String(length), response.headers["Content-Range"] == nil,
              response.headers["Transfer-Encoding"] == nil,
              (response.headers["Content-Encoding"]?.lowercased() ?? "identity") == "identity"
        else { throw KoofrRESTFailure.unexpectedReply }
    }

    private func receiveCheckedDownload<Body: Sendable>(_ item: KoofrRESTListedItem,
        beneath trail: [String], binding: Binding, requiringExactPath: Bool, requiringFolderStamps: [Int64]?,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        receive: (URLRequest, Int, String) async throws -> Body) async throws -> Body {
        guard let size = item.byteCount, let count = Int(exactly: size), let md5 = item.downloadMD5
        else { throw KoofrRESTFailure.changed }
        let route = "/mounts/" + binding.mountID
        let files = route + "/files"
        let path = "/" + (trail + [item.name]).joined(separator: "/")
        guard path.utf8.count <= KoofrRESTPath.maximumBytes else { throw KoofrRESTFailure.responseLimit }

        func checkFile() async throws {
            let file = try await json(File.self, at: files + "/info", path: path, limit: Self.profileBytes)
            guard file.type == "file", file.name.utf8.elementsEqual(item.name.utf8),
                  file.size == item.byteCount, file.modified == item.modifiedMilliseconds,
                  Self.matchesPath(file.path, path), !requiringExactPath || file.path?.utf8.elementsEqual(path.utf8) == true,
                  Self.canonicalMD5(file.hash) == md5 else {
                throw KoofrRESTFailure.changed
            }
        }

        _ = try await readBinding(expecting: binding)
        let mount = try await json(Mount.self, at: route, limit: Self.mountBytes)
        guard mount.ownedPrimary(for: binding.userID) == binding else { throw KoofrRESTFailure.changed }
        let directories = try await observeDirectories(trail, at: files)
        guard !requiringExactPath || directories.allSatisfy({ $0.writeStamp != nil }),
              requiringFolderStamps.map({ $0 == directories.compactMap(\.writeStamp) }) != false
        else { throw KoofrRESTFailure.changed }
        try await checkFile()
        guard await current() else { throw KoofrRESTFailure.changed }
        let body = try await receive(readRequest(files + "/get", path: path, content: true), count, md5)
        try Task.checkCancellation()
        try await checkFile()
        let after = try await observeDirectories(trail, at: files)
        guard requiringExactPath ? after == directories : after.map(\.modified) == directories.map(\.modified)
        else { throw KoofrRESTFailure.changed }
        _ = try await readBinding(expecting: binding)
        return body
    }

    static func canonicalMD5(_ value: String?) -> String? {
        guard let value, value.utf8.count == 32, value.utf8.allSatisfy({
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }) else { return nil }
        return value.lowercased()
    }
}
