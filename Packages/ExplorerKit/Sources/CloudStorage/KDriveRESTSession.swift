import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ArchiveProduction) import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum KDriveRESTFailure: Error, Equatable, Sendable {
    case invalidGrant, changed, busy, unavailable, responseLimit, unexpectedReply
    case accessDenied, folderDownloadUnavailable, downloadStagingUnavailable
}

@_spi(ApplicationOwnership)
public struct KDriveRESTItem: Identifiable, Sendable {
    public let id: Int64
    public let name: String
    public let isFolder: Bool
    public let byteCount: Int64?
    fileprivate let contentRevisedAt: Int64?

    public var canOfferTextDraft: Bool {
        !isFolder && KDriveRESTTextRules.textName(name)
            && byteCount.map({ (0...Int64(KDriveRESTTextRules.maximumBytes)).contains($0) }) == true
    }

    public var canDownload: Bool {
        canBrowseVersions && byteCount.map { $0 <= Int64(KDriveRESTSession.maximumDownloadBytes) } == true
    }

    public var canDownloadToMac: Bool { canDownload || canStageDownload }

    fileprivate var canStageDownload: Bool {
        canBrowseVersions && contentRevisedAt.map { $0 > 0 } == true
            && byteCount.flatMap(Int.init(exactly:)).map(KDriveRESTSession.stagedDownloadSizes.contains) == true
    }

    public var canBrowseVersions: Bool {
        !isFolder && id > 1 && KDriveRESTTextRules.validName(name) && name != "." && name != ".." && !name.contains("\\")
            && byteCount.map { $0 >= 0 } == true
    }

    public var canOfferRename: Bool {
        canBrowseVersions && KDriveRESTFileCopyIntent.validName(name) && contentRevisedAt.map { $0 > 0 } == true
    }
}

@_spi(ApplicationOwnership)
public typealias KDriveRESTDirectory = KDriveFolderLocation.Directory

struct KDriveRESTAccount: Equatable, Sendable {
    let userID: Int64
    let organizationID: Int64
    let driveID: Int64
}

@_spi(ApplicationOwnership)
public struct KDriveRESTStorageUsage: Equatable, Sendable {
    public let usedBytes: UInt64
    public let limitBytes: UInt64
}

@_spi(ApplicationOwnership)
public struct KDriveRESTVersion: Decodable, Equatable, Identifiable, Sendable {
    public let id: Int64
    public let byteCount: Int64
    public let keepForever: Bool
    fileprivate let mimeType: String?
    fileprivate let createdAt: Int64

    public var date: Date { Date(timeIntervalSince1970: TimeInterval(createdAt)) }
    public var canDownload: Bool { (0...Int64(KDriveRESTSession.maximumDownloadBytes)).contains(byteCount) }

    private enum CodingKeys: String, CodingKey {
        case id, byteCount = "size", keepForever = "keep_forever", mimeType = "mime_type", createdAt = "created_at"
    }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTVersionHistory: Sendable {
    public let fileName: String
    public let versions: [KDriveRESTVersion]
    public let hasMore: Bool
    fileprivate let fileID: Int64
    fileprivate let pageID: UUID
    fileprivate let currentRevision: KDriveRESTClient.DownloadRevision

    public func canOpenText(_ version: KDriveRESTVersion) -> Bool {
        KDriveRESTTextRules.textName(fileName)
            && (0...Int64(KDriveRESTSession.maximumOriginalTextBytes)).contains(version.byteCount)
    }

    public func canCompareText(_ version: KDriveRESTVersion) -> Bool {
        canOpenText(version) && (0...KDriveRESTSession.maximumOriginalTextBytes).contains(currentRevision.bytes)
    }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTTrashReport: Sendable, CustomReflectable {
    public struct Item: Sendable {
        public let name: String
        public let isFolder: Bool
        public let byteCount: Int64?
        public let deletedAt: Date?
    }

    public let items: [Item]
    public let withheldItems: Int
    public let hasMore: Bool

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTPage: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let connectionID: UUID
    let account: KDriveRESTAccount
    public var driveID: Int64 { account.driveID }
    public let driveName: String
    public let accountLabel: String?
    public let storageUsage: KDriveRESTStorageUsage?
    public let trail: [KDriveRESTDirectory]
    public let items: [KDriveRESTItem]
    public let isFirstPage: Bool
    fileprivate let nextCursor: String?
    public let permitsOriginalTextSave: Bool
    fileprivate let permitsFileCopies: Bool
    fileprivate let permitsFileRenames: Bool
    fileprivate let permitsEmptyFolderRenames: Bool
    fileprivate let permitsFileTrash: Bool
    fileprivate let permitsFileMoves: Bool
    fileprivate let folderAllowsCreation: Bool
    public var hasMore: Bool { nextCursor != nil }
    public var isCompleteListing: Bool { isFirstPage && !hasMore }
    public var canOfferOriginalTextDraft: Bool {
        permitsOriginalTextSave && isCompleteListing && KDriveRESTTextRules.privateTrail(trail)
    }
    public var canOfferNewFiles: Bool { permitsFileCopies && isCompleteListing && canOfferFileDownload }
    public var canOfferNewFolders: Bool { canOfferNewFiles && folderAllowsCreation && trail.count < 8 }
    public var canOfferFileRename: Bool { permitsFileRenames && isCompleteListing && canOfferFileDownload }
    public var canOfferFileTrash: Bool { permitsFileTrash && isCompleteListing && canOfferFileDownload }
    public var canOfferFileMove: Bool { permitsFileMoves && isCompleteListing && canOfferFileDownload }
    public var canOfferEmptyFolderRename: Bool {
        permitsEmptyFolderRenames && isCompleteListing && KDriveRESTRenameIntent.acceptsEmptyFolderParent(trail)
    }
    public var canOfferTextDraft: Bool { canOfferOriginalTextDraft || canOfferNewFiles }
    public var canOfferFileDownload: Bool { KDriveRESTTextRules.privateTrail(trail) }
    public func canOpenFolderInNewTab(_ id: Int64) -> Bool {
        trail.count < 8 && !trail.contains(where: { $0.id == id }) && items.contains { $0.id == id && $0.isFolder }
    }
    public func canOfferFolderDownload(_ item: KDriveRESTItem) -> Bool {
        canOfferFileDownload && trail.count < 8 && item.isFolder && item.id > 1 && !trail.contains(where: { $0.id == item.id })
            && DownloadTreeManifest.localName(Data(item.name.utf8)) != nil && !item.name.contains("\\")
    }

    public func canReceiveFileCopy(from source: KDriveRESTPage) -> Bool {
        canOfferNewFiles && source.canOfferFileDownload && connectionID != source.connectionID
            && (driveID != source.driveID || trail.last?.id != source.trail.last?.id)
    }

    public func canReceiveFileMove(from source: KDriveRESTPage) -> Bool {
        source.canOfferFileMove && canOfferNewFiles && connectionID != source.connectionID && account == source.account
            && KDriveRESTPaneMoveBinding.samePrivateSpace(source.trail, trail)
    }

    public var location: KDriveFolderLocation { .init(connectionID: connectionID, driveName: driveName, trail: trail) }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTFolderTab: Sendable, CustomReflectable {
    public let session: KDriveRESTSession
    public let page: KDriveRESTPage
    fileprivate let originID: UUID
    fileprivate let folderID: Int64

    public func matches(folder id: Int64, from origin: KDriveRESTPage) -> Bool {
        origin.id == originID && id == folderID && origin.canOpenFolderInNewTab(id)
            && page.account == origin.account && page.connectionID != origin.connectionID
            && page.trail.dropLast().elementsEqual(origin.trail) && page.trail.last?.id == id
    }

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

/// A metadata-only observation issued by the selected file's own connection.
@_spi(ApplicationOwnership)
public struct KDriveRESTPaneCopySource: Sendable, CustomReflectable {
    fileprivate enum Content: Sendable {
        case current(KDriveRESTClient.DownloadRevision)
        case earlier(KDriveRESTVersion, current: KDriveRESTClient.DownloadRevision)
    }

    fileprivate let owner: KDriveRESTSession
    fileprivate let page: KDriveRESTPage
    fileprivate let item: KDriveRESTItem
    fileprivate let content: Content

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTFolderDownload: Sendable, CustomReflectable {
    fileprivate let pageID: UUID
    fileprivate let snapshot: KDriveRESTFolderInventory

    public var name: String { snapshot.root.name }
    public var fileCount: Int { snapshot.manifest.files }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

fileprivate struct KDriveRESTFolderInventory: Sendable, Equatable {
    struct StoredFile: Sendable, Equatable {
        let id: Int64
        let trail: [KDriveRESTDirectory]
        let name: Data
        let revision: KDriveRESTClient.DownloadRevision

        var item: KDriveRESTItem {
            .init(id: id, name: String(decoding: name, as: UTF8.self), isFolder: false,
                byteCount: Int64(revision.bytes), contentRevisedAt: nil)
        }
    }

    let root: KDriveRESTDirectory
    let folders: [KDriveRESTDirectory]
    let files: [StoredFile]
    let manifest: DownloadTreeManifest
}

@_spi(ApplicationOwnership)
public actor KDriveRESTSession {
    private let send: KDriveRESTClient.Transport
    private let receive: KDriveRESTClient.Stream
    private var client: KDriveRESTClient?
    private var page: KDriveRESTPage?
    private var slot = ProviderSessionSlot()
    private enum TextDraftAuthority: Equatable { case issued(UUID), saving(UUID) }
    private var originalTextDrafts: [Int64: TextDraftAuthority] = [:]
    private var issuedFileTrash: UUID?
    private var canRememberConnection = false

    public init() {
        let transport = BoundedProviderHTTPS()
        let streaming = BoundedProviderHTTPS(resourceTimeout: 300)
        send = { request, reading, limit in
            let client = (request.httpMethod == "POST" || request.httpMethod == "PUT") ? streaming : transport
            return try await client.send(request, reading: reading, limit: limit,
                headers: KDriveRESTClient.contentHeaders)
        }
        receive = { request, length, verify, consume in
            do {
                try await streaming.receive(request, exactly: length, chunkBytes: ProviderTransferSpool.chunkBytes,
                    headers: KDriveRESTClient.contentHeaders, verify: verify, consume: consume)
            } catch BoundedProviderHTTPS.Failure.responseLimit { throw KDriveRESTFailure.responseLimit }
            catch BoundedProviderHTTPS.Failure.unavailable { throw KDriveRESTFailure.unavailable }
            catch is BoundedProviderHTTPS.Failure { throw KDriveRESTFailure.unexpectedReply }
        }
    }

    private init(send: @escaping KDriveRESTClient.Transport, receive: @escaping KDriveRESTClient.Stream,
                 client: KDriveRESTClient, page: KDriveRESTPage) {
        self.send = send
        self.receive = receive
        self.client = client
        self.page = page
    }

    #if DEBUG
    @_spi(Qualification)
    public init(generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data)) {
        self.init(generatedHTTPReply: { request, limit in
            let (status, bytes) = try await generatedRequest(request, limit)
            return (status, bytes, [:])
        })
    }

    @_spi(Qualification)
    public init(generatedHTTPReply: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String])) {
        send = { request, _, limit in
            let (status, bytes, headers) = try await generatedHTTPReply(request, limit)
            return .init(status: status, headers: headers, body: bytes)
        }
        receive = { request, length, verify, consume in
            let (status, bytes, headers) = try await generatedHTTPReply(request, length)
            try verify(.init(status: status, headers: headers))
            guard bytes.count == length else { throw KDriveRESTFailure.unexpectedReply }
            for offset in stride(from: 0, to: length, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                try await consume(bytes.subdata(in: offset..<min(length, offset + ProviderTransferSpool.chunkBytes)), offset)
            }
        }
    }
    #endif

    /// Write permissions are independently enabled for this session.
    public func connect(token: String, driveID: Int64, permittingOriginalTextSave: Bool = false,
                        permittingFileCopies: Bool = false, permittingFileRenames: Bool = false,
                        permittingEmptyFolderRenames: Bool = false, permittingFileTrash: Bool = false,
                        permittingFileMoves: Bool = false) async throws -> KDriveRESTPage {
        guard client == nil, page == nil else { throw KDriveRESTFailure.busy }
        let expectedGeneration = slot.generation
        let authorized = try KDriveRESTClient(token: token, driveID: driveID,
            permitsOriginalTextSave: permittingOriginalTextSave, permitsFileCopies: permittingFileCopies,
            permitsFileRenames: permittingFileRenames, permitsEmptyFolderRenames: permittingEmptyFolderRenames,
            permitsFileTrash: permittingFileTrash, permitsFileMoves: permittingFileMoves, send: send, receive: receive)
        let opened = try await run { try await authorized.openRoot() }
        guard expectedGeneration == slot.generation, client == nil else { throw KDriveRESTFailure.changed }
        client = authorized
        page = opened
        canRememberConnection = true
        return opened
    }

    /// Reopen the exact account and its explicitly remembered permissions.
    public func connectSaved(_ shortcut: KDriveSavedConnection.SavedShortcut,
                             from vault: KDriveSavedConnection) async throws -> KDriveRESTPage {
        guard client == nil, page == nil else { throw KDriveRESTFailure.busy }
        let expectedGeneration = slot.generation
        let (authorized, opened) = try await run { [send, receive] in
            let saved = try await vault.load(matching: shortcut)
            let account = saved.grant.account
            let authorized = try KDriveRESTClient(token: saved.grant.token, driveID: account.driveID,
                permitsOriginalTextSave: false, permitsFileCopies: saved.permitsFileCopies,
                permitsFileRenames: saved.permitsFileRenames, permitsEmptyFolderRenames: saved.permitsEmptyFolderRenames,
                permitsFileTrash: false, send: send, receive: receive)
            let opened = try await authorized.openRoot(expecting: account)
            try await vault.requireCurrent(saved)
            return (authorized, opened)
        }
        guard expectedGeneration == slot.generation, client == nil, page == nil else { throw KDriveRESTFailure.changed }
        client = authorized
        page = opened
        return opened
    }

    /// Save the verified grant from this manual connection after an explicit opt-in.
    @discardableResult
    public func rememberConnection(in vault: KDriveSavedConnection, from expected: KDriveRESTPage,
        nickname: String? = nil, permittingFileCopies: Bool = false, permittingFileRenames: Bool = false,
        permittingEmptyFolderRenames: Bool = false)
        async throws -> KDriveSavedConnection.SavedShortcut {
        let (client, page) = try checkedPage(expected)
        guard !slot.isBusy else { throw KDriveRESTFailure.busy }
        guard canRememberConnection, !permittingFileCopies || client.permitsFileCopies,
              !permittingFileRenames || client.permitsFileRenames,
              !permittingEmptyFolderRenames || permittingFileRenames && client.permitsEmptyFolderRenames
        else { throw KDriveRESTFailure.changed }
        canRememberConnection = false
        do {
            return try await run(deliveringSettlement: true) {
                let grant = try await client.grantForRemembering(account: page.account)
                return try await vault.remember(grant, nickname: nickname, permittingFileCopies: permittingFileCopies,
                    permittingFileRenames: permittingFileRenames, permittingEmptyFolderRenames: permittingEmptyFolderRenames)
            }
        } catch {
            if self.client?.connectionID == page.connectionID { canRememberConnection = true }
            throw error
        }
    }

    public func openFolder(_ id: Int64, in expected: KDriveRESTPage) async throws -> KDriveRESTPage {
        let (client, displayed) = try checkedPage(expected)
        guard displayed.trail.count < 8, let parent = displayed.trail.last,
              !displayed.trail.contains(where: { $0.id == id }),
              let selected = displayed.items.first(where: { $0.id == id && $0.isFolder }) else {
            throw KDriveRESTFailure.changed
        }
        let opened = try await run {
            let fresh = try await client.directory(id, beneath: parent.id)
            guard fresh.name.utf8.elementsEqual(selected.name.utf8) else { throw KDriveRESTFailure.changed }
            return try await client.list(account: displayed.account, driveName: displayed.driveName,
                accountLabel: displayed.accountLabel, storageUsage: displayed.storageUsage, trail: displayed.trail + [fresh])
        }
        _ = try checkedPage(expected)
        page = opened
        originalTextDrafts.removeAll()
        return opened
    }

    public func openFolderInNewTab(_ id: Int64, in expected: KDriveRESTPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFolderTab {
        let (client, displayed) = try checkedPage(expected)
        guard displayed.canOpenFolderInNewTab(id), let selected = displayed.items.first(where: { $0.id == id })
        else { throw KDriveRESTFailure.changed }
        let (branch, opened) = try await run {
            guard await current() else { throw KDriveRESTFailure.changed }
            let observation = try await client.openFolderInSeparateTab(selected, in: displayed)
            guard await current() else { throw KDriveRESTFailure.changed }
            return observation
        }
        _ = try checkedPage(displayed)
        return .init(session: .init(send: send, receive: receive, client: branch, page: opened),
            page: opened, originID: displayed.id, folderID: id)
    }

    public func refresh(_ expected: KDriveRESTPage) async throws -> KDriveRESTPage {
        try await reopen(expected.location, from: expected)
    }

    public func openParent(in expected: KDriveRESTPage) async throws -> KDriveRESTPage {
        guard let parent = expected.location.parent else { throw KDriveRESTFailure.changed }
        return try await reopen(parent, from: expected)
    }

    public func reopen(_ location: KDriveFolderLocation, from expected: KDriveRESTPage) async throws -> KDriveRESTPage {
        let (client, displayed) = try checkedPage(expected)
        let trail = location.trail
        guard location.connectionID == displayed.connectionID,
              location.driveName.utf8.elementsEqual(displayed.driveName.utf8),
              (1...8).contains(trail.count), trail.first == displayed.trail.first,
              Set(trail.map(\.id)).count == trail.count else { throw KDriveRESTFailure.changed }
        let opened = try await run {
            try await client.list(account: displayed.account, driveName: displayed.driveName,
                accountLabel: displayed.accountLabel, storageUsage: displayed.storageUsage, trail: trail)
        }
        _ = try checkedPage(expected)
        page = opened
        originalTextDrafts.removeAll()
        return opened
    }

    public func nextPage(in expected: KDriveRESTPage) async throws -> KDriveRESTPage {
        let (client, displayed) = try checkedPage(expected)
        guard let cursor = displayed.nextCursor else { throw KDriveRESTFailure.changed }
        let opened = try await run {
            try await client.list(account: displayed.account, driveName: displayed.driveName,
                accountLabel: displayed.accountLabel, storageUsage: displayed.storageUsage, trail: displayed.trail, after: cursor)
        }
        _ = try checkedPage(expected)
        page = opened
        originalTextDrafts.removeAll()
        return opened
    }

    public func readStorageUsage(in expected: KDriveRESTPage) async throws -> KDriveRESTStorageUsage? {
        let (client, displayed) = try checkedPage(expected)
        let usage = try await run { try await client.checkedStorage(for: displayed.account) }
        _ = try checkedPage(expected)
        return usage
    }

    private func checkedPage(_ expected: KDriveRESTPage) throws -> (KDriveRESTClient, KDriveRESTPage) {
        try Task.checkCancellation()
        guard let client, let page, client.connectionID == expected.connectionID, page.id == expected.id else {
            throw KDriveRESTFailure.changed
        }
        return (client, page)
    }

    public func disconnect() async {
        let stopping = slot.invalidate()
        client = nil
        page = nil
        originalTextDrafts.removeAll()
        issuedFileTrash = nil
        canRememberConnection = false
        await stopping?.drain()
        slot.finishDrain(stopping)
    }

    private func run<Value: Sendable>(deliveringSettlement: Bool = false, deliveringToOtherConnection: Bool = false,
                                       _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let lease = try slot.start(busyError: KDriveRESTFailure.busy, work)
        defer { slot.finish(id: lease.id) }
        let value = try await ProviderSessionSlot.awaitTask(lease.task, deliveringSettlement: deliveringSettlement)
        // A paired operation can still report its outcome to the initiating pane after this connection closes.
        guard slot.generation == lease.expectedGeneration || deliveringToOtherConnection else { throw KDriveRESTFailure.changed }
        return value
    }
}

private struct KDriveRESTClient: Sendable {
    typealias Transport = @Sendable (URLRequest, Set<Int>, Int) async throws -> BoundedProviderHTTPS.Reply
    typealias Stream = @Sendable (URLRequest, Int, (BoundedProviderHTTPS.Reply) throws -> Void,
                                (Data, Int) async throws -> Void) async throws -> Void
    static let contentHeaders = ["Content-Length", "Content-Encoding", "Content-Type", "Content-Range", "Location"]
    private static let rootID: Int64 = 1
    private static let maximumRows = 64
    let connectionID = UUID()
    let permitsOriginalTextSave: Bool
    let permitsFileCopies: Bool
    let permitsFileRenames: Bool
    let permitsEmptyFolderRenames: Bool
    let permitsFileTrash: Bool
    let permitsFileMoves: Bool
    private let driveID: Int64
    private let token: String
    private let send: Transport
    private let receive: Stream

    private struct Reply<Body: Decodable>: Decodable {
        let result: String
        let data: Body
    }

    private struct Drive: Decodable {
        let id: Int64
        let name: String
        let account_id: Int64
        let in_maintenance: Bool
        let is_locked: Bool
        let storageUsage: KDriveRESTStorageUsage?

        private enum CodingKeys: String, CodingKey { case id, name, account_id, in_maintenance, is_locked, size, used_size }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(Int64.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            account_id = try values.decode(Int64.self, forKey: .account_id)
            in_maintenance = try values.decode(Bool.self, forKey: .in_maintenance)
            is_locked = try values.decode(Bool.self, forKey: .is_locked)
            let used = try? values.decode(UInt64.self, forKey: .used_size)
            let limit = try? values.decode(UInt64.self, forKey: .size)
            storageUsage = if let used, let limit, limit > 0 { .init(usedBytes: used, limitBytes: limit) } else { nil }
        }
    }

    private struct Entry: Decodable {
        enum Kind: String, Decodable { case dir, file }
        struct Capabilities: Decodable {
            let can_read: Bool
            let can_write: Bool?
            let can_rename: Bool?
            let can_delete: Bool?
            let can_move: Bool?
            let can_download: Bool?
            let can_create_file: Bool?
            let can_create_directory: Bool?
            let can_upload: Bool?
        }
        let id: Int64
        let drive_id: Int64
        let parent_id: Int64
        let name: String
        let type: Kind
        let created_by: Int64?
        let created_at: Int64?
        let status: String?
        let visibility: String
        let size: Int64?
        let revised_at: Int64?
        let deleted_at: Int64?
        let capabilities: Capabilities?

        var isAvailable: Bool { status == nil || status == "ok" }
        var listedItem: KDriveRESTItem {
            .init(id: id, name: name, isFolder: type == .dir, byteCount: size, contentRevisedAt: revised_at)
        }
    }

    private struct Children: Decodable {
        let result: String
        let data: [Entry]
        let cursor: String?
        let has_more: Bool
        let response_at: Int64
    }

    init(token: String, driveID: Int64, permitsOriginalTextSave: Bool, permitsFileCopies: Bool,
         permitsFileRenames: Bool, permitsEmptyFolderRenames: Bool, permitsFileTrash: Bool, permitsFileMoves: Bool = false,
         send: @escaping Transport, receive: @escaping Stream) throws {
        guard driveID > 0, KDriveSavedGrant.validToken(token), !permitsEmptyFolderRenames || permitsFileRenames
        else { throw KDriveRESTFailure.invalidGrant }
        self.driveID = driveID
        self.token = token
        self.permitsOriginalTextSave = permitsOriginalTextSave
        self.permitsFileCopies = permitsFileCopies
        self.permitsFileRenames = permitsFileRenames
        self.permitsEmptyFolderRenames = permitsEmptyFolderRenames
        self.permitsFileTrash = permitsFileTrash
        self.permitsFileMoves = permitsFileMoves
        self.send = send
        self.receive = receive
    }

    func openRoot(expecting expected: KDriveRESTAccount? = nil) async throws -> KDriveRESTPage {
        let observed = try await readAccount(matching: expected)
        let root = try await directory(Self.rootID, beneath: nil)
        return try await list(account: observed.account, driveName: observed.driveName,
            accountLabel: observed.accountLabel, storageUsage: observed.storageUsage, trail: [root])
    }

    func grantForRemembering(account: KDriveRESTAccount) async throws -> KDriveSavedGrant {
        let observed = try await readAccount(matching: account)
        return .init(account: observed.account, token: token)
    }

    func checkedStorage(for account: KDriveRESTAccount) async throws -> KDriveRESTStorageUsage? {
        try await readAccount(matching: account).storageUsage
    }

    private func readAccount(matching expected: KDriveRESTAccount? = nil) async throws
        -> (account: KDriveRESTAccount, driveName: String, accountLabel: String?, storageUsage: KDriveRESTStorageUsage?) {
        guard expected.map({ $0.driveID == driveID }) != false else { throw KDriveRESTFailure.changed }
        let user: Reply<KDriveRESTProfile> = try await get("/2/profile", limit: 32 << 10)
        guard user.result == "success", user.data.id > 0,
              expected.map({ $0.userID == user.data.id }) != false else { throw KDriveRESTFailure.changed }
        let drive: Reply<Drive> = try await get("/2/drive/\(driveID)", limit: 32 << 10)
        guard drive.result == "success", drive.data.id == driveID, drive.data.account_id > 0,
              Self.validName(drive.data.name), !drive.data.is_locked, !drive.data.in_maintenance else {
            throw KDriveRESTFailure.changed
        }
        let account = KDriveRESTAccount(userID: user.data.id, organizationID: drive.data.account_id, driveID: driveID)
        guard expected.map({ $0 == account }) != false else { throw KDriveRESTFailure.changed }
        return (account, drive.data.name, user.data.accountLabel, drive.data.storageUsage)
    }

    enum Creation { case file, folder }

    func directory(_ id: Int64, beneath parent: Int64?) async throws -> KDriveRESTDirectory {
        try await observeDirectory(id, beneath: parent).location
    }

    func openFolderInSeparateTab(_ selected: KDriveRESTItem, in page: KDriveRESTPage) async throws
        -> (KDriveRESTClient, KDriveRESTPage) {
        guard page.connectionID == connectionID, let parent = page.trail.last else { throw KDriveRESTFailure.changed }
        let observed = try await readAccount(matching: page.account)
        let child = try await directory(selected.id, beneath: parent.id)
        guard child.name.utf8.elementsEqual(selected.name.utf8) else { throw KDriveRESTFailure.changed }
        let branch = try KDriveRESTClient(token: token, driveID: driveID, permitsOriginalTextSave: permitsOriginalTextSave,
            permitsFileCopies: permitsFileCopies, permitsFileRenames: permitsFileRenames, permitsEmptyFolderRenames: permitsEmptyFolderRenames,
            permitsFileTrash: permitsFileTrash, permitsFileMoves: permitsFileMoves, send: send, receive: receive)
        let opened = try await branch.list(account: observed.account, driveName: observed.driveName,
            accountLabel: observed.accountLabel, storageUsage: observed.storageUsage, trail: page.trail + [child])
        _ = try await branch.readAccount(matching: observed.account)
        try await branch.verify(opened.trail)
        return (branch, opened)
    }

    private func observeDirectory(_ id: Int64, beneath parent: Int64?, requiring creation: Creation? = nil) async throws
        -> (location: KDriveRESTDirectory, allowsFolderCreation: Bool) {
        let reply: Reply<Entry> = try await get(itemPath(id), query: [.init(name: "with", value: "capabilities")], limit: 64 << 10)
        let item = reply.data
        guard reply.result == "success", item.id == id, item.drive_id == driveID, item.type == .dir, item.isAvailable,
              Self.validName(item.name), item.capabilities?.can_read == true else { throw KDriveRESTFailure.changed }
        let allowsFolderCreation = item.capabilities?.can_create_directory == true
        switch creation {
        case .file where item.capabilities?.can_create_file != true || item.capabilities?.can_upload != true:
            throw KDriveRESTFileCopyFailure.unavailable
        case .folder where !allowsFolderCreation: throw KDriveRESTFileCopyFailure.folderUnavailable
        default: break
        }
        if let parent {
            guard item.parent_id == parent, item.visibility != "is_root", id != Self.rootID else {
                throw KDriveRESTFailure.changed
            }
        } else {
            guard id == Self.rootID, item.visibility == "is_root" else { throw KDriveRESTFailure.changed }
        }
        return (.init(id: item.id, name: item.name, parentID: parent, visibility: item.visibility), allowsFolderCreation)
    }

    func list(account: KDriveRESTAccount, driveName: String, accountLabel: String?, storageUsage: KDriveRESTStorageUsage?,
              trail: [KDriveRESTDirectory], after cursor: String? = nil) async throws -> KDriveRESTPage {
        guard account.driveID == driveID, let folder = trail.last else { throw KDriveRESTFailure.changed }
        try await verify(trail)
        let children = try await children(in: folder.id, after: cursor)
        let next: String?
        if children.has_more {
            guard let token = children.cursor, token != cursor, (1...4096).contains(token.utf8.count),
                  !token.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw KDriveRESTFailure.unexpectedReply
            }
            next = token
        } else { next = nil }
        let items = children.data.filter(\.isAvailable).map(\.listedItem)
        let allowsFolderCreation = try await verify(trail)
        return .init(id: UUID(), connectionID: connectionID, account: account, driveName: driveName,
            accountLabel: accountLabel, storageUsage: storageUsage, trail: trail, items: items, isFirstPage: cursor == nil, nextCursor: next,
            permitsOriginalTextSave: permitsOriginalTextSave, permitsFileCopies: permitsFileCopies,
            permitsFileRenames: permitsFileRenames, permitsEmptyFolderRenames: permitsEmptyFolderRenames,
            permitsFileTrash: permitsFileTrash, permitsFileMoves: permitsFileMoves, folderAllowsCreation: allowsFolderCreation)
    }

    private func children(in folder: Int64, after cursor: String? = nil) async throws -> Children {
        var query = [URLQueryItem(name: "limit", value: String(Self.maximumRows))]
        if let cursor { query.append(.init(name: "cursor", value: cursor)) }
        let children: Children = try await get(itemPath(folder) + "/files", query: query, limit: 192 << 10)
        guard children.result == "success", children.response_at > 0, children.data.count <= Self.maximumRows else {
            throw KDriveRESTFailure.unexpectedReply
        }
        var identifiers: Set<Int64> = []
        for entry in children.data {
            guard entry.id > Self.rootID, entry.id != folder, identifiers.insert(entry.id).inserted,
                  entry.drive_id == driveID, entry.parent_id == folder, Self.validName(entry.name),
                  entry.type == .dir || entry.size.map({ $0 >= 0 }) == true else { throw KDriveRESTFailure.changed }
        }
        return children
    }

    @discardableResult
    private func verify(_ trail: [KDriveRESTDirectory], requiring creation: Creation? = nil) async throws -> Bool {
        var parent: Int64?
        var allowsFolderCreation = false
        for location in trail {
            let observed = try await observeDirectory(location.id, beneath: parent,
                requiring: location.id == trail.last?.id ? creation : nil)
            guard observed.location == location, observed.location.name.utf8.elementsEqual(location.name.utf8)
            else { throw KDriveRESTFailure.changed }
            parent = location.id
            allowsFolderCreation = observed.allowsFolderCreation
        }
        return allowsFolderCreation
    }

    private func itemPath(_ id: Int64) -> String { "/3/drive/\(driveID)/files/\(id)" }

    private func get<Value: Decodable>(_ path: String, query: [URLQueryItem] = [], limit: Int) async throws -> Value {
        let request = try makeRequest(path, query: query, accept: "application/json")
        let response = try await perform(request, reading: [200], limit: limit)
        switch response.status {
        case 401, 403: throw KDriveRESTFailure.accessDenied
        case 200: break
        default: throw KDriveRESTFailure.unexpectedReply
        }
        guard let value = try? JSONDecoder().decode(Value.self, from: response.body) else {
            throw KDriveRESTFailure.unexpectedReply
        }
        return value
    }

    private func makeRequest(_ path: String, query: [URLQueryItem] = [], accept: String) throws -> URLRequest {
        var address = URLComponents()
        address.scheme = "https"
        address.host = "api.infomaniak.com"
        address.path = path
        address.queryItems = query.isEmpty ? nil : query
        guard let url = address.url else { throw KDriveRESTFailure.unexpectedReply }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(accept, forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        return request
    }

    private func perform(_ request: URLRequest, reading: Set<Int>, limit: Int,
                         deliveringCompletedResponse: Bool = false) async throws -> BoundedProviderHTTPS.Reply {
        try Task.checkCancellation()
        let response: BoundedProviderHTTPS.Reply
        do { response = try await send(request, reading, limit) }
        catch BoundedProviderHTTPS.Failure.responseLimit { throw KDriveRESTFailure.responseLimit }
        catch is CancellationError { throw CancellationError() }
        catch { throw KDriveRESTFailure.unavailable }
        if !deliveringCompletedResponse { try Task.checkCancellation() }
        guard response.body.count <= limit else { throw KDriveRESTFailure.responseLimit }
        return response
    }

    private static func validName(_ name: String) -> Bool {
        (1...255).contains(name.utf8.count) && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

extension KDriveRESTSession {
    public static let maximumDownloadBytes = 4 << 20
    public static let maximumSingleDownloadBytes = 64 << 20
    static var stagedDownloadSizes: ClosedRange<Int> { (maximumDownloadBytes + 1)...maximumSingleDownloadBytes }

    public func readTrash(in expected: KDriveRESTPage, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> KDriveRESTTrashReport {
        let (client, page) = try checkedPage(expected)
        let report = try await run { try await client.readTrash(account: page.account, confirming: current) }
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try checkedPage(page)
        return report
    }

    public func prepareFileTrash(_ id: Int64, in expected: KDriveRESTPage, history: KDriveRESTFileTrashHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFileTrashOffer {
        let (client, page) = try checkedPage(expected)
        guard page.canOfferFileTrash, let item = page.items.first(where: { $0.id == id && $0.canOfferRename })
        else { throw KDriveRESTFileTrashFailure.unavailable }
        let account = KDriveRESTTextRules.accountBinding(page.account)
        let intent = try await run {
            guard await current() else { throw KDriveRESTFailure.changed }
            guard try await !history.overlaps(account: account, fileID: id, name: item.name, in: page.trail) else {
                throw KDriveRESTFileTrashFailure.awaitingReview
            }
            let revision = try await client.checkFileBeforeTrash(item, in: page)
            return KDriveFileTrashIntent(version: 1, id: UUID(), account: account, storedTrail: page.trail.map(KDriveRESTTextFolder.init),
                fileID: id, nameBytes: Data(item.name.utf8), revision: revision)
        }
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try checkedPage(page)
        issuedFileTrash = intent.id
        return .init(pageID: page.id, intent: intent)
    }

    public func moveFileToTrash(_ offer: KDriveRESTFileTrashOffer, in expected: KDriveRESTPage, history: KDriveRESTFileTrashHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFileTrashOutcome {
        let (client, page) = try checkedPage(expected)
        let intent = offer.intent
        guard issuedFileTrash == intent.id, page.id == offer.pageID, page.canOfferFileTrash,
              intent.account == KDriveRESTTextRules.accountBinding(page.account),
              intent.storedTrail == page.trail.map(KDriveRESTTextFolder.init),
              let item = page.items.first(where: { $0.id == intent.fileID && $0.canOfferRename })
        else { throw KDriveRESTFailure.changed }
        guard !slot.isBusy else { throw KDriveRESTFailure.busy }
        issuedFileTrash = nil
        return try await run(deliveringSettlement: true) {
            let request = try client.makeFileTrashRequest(intent)
            let outcome: ProviderWriteSettlement<Void, KDriveFileTrashIntent> = try await history.journal.executeCustodiedWrite(
                intent,
                confirming: current,
                preflight: { _ in
                    let renames = KDriveRESTRenameHistory(stateDirectory: history.stateDirectory)
                    let saves = KDriveRESTTextSaveHistory(stateDirectory: history.stateDirectory)
                    let copies = KDriveRESTFileCopyHistory(stateDirectory: history.stateDirectory)
                    guard try await !renames.overlaps(account: intent.account, name: intent.name, in: intent.trail, fileID: intent.fileID),
                          try await !saves.overlaps(intent), try await !copies.overlaps(intent) else {
                        throw KDriveRESTFileTrashFailure.awaitingReview
                    }
                    guard try await client.checkFileBeforeTrash(item, in: page) == intent.revision else {
                        throw KDriveRESTFailure.changed
                    }
                },
                submit: { _ in
                    try await client.submitFileTrash(request) ? .acknowledged(()) : .uncertain
                },
                verify: { _, _ in
                    try await client.observeFileTrash(intent, account: page.account) == .inTrash ? () : nil
                }
            )
            return switch outcome {
            case .verified(_, let retained): .moved(localRecordRetained: retained)
            case .notSubmitted(let retained), .declined(let retained): .notSubmitted(localRecordRetained: retained)
            case .needsReview: .needsReview
            }
        }
    }

    public func pendingFileTrash(in expected: KDriveRESTPage, history: KDriveRESTFileTrashHistory) async throws
        -> [KDriveRESTFileTrashReview] {
        let (_, page) = try checkedPage(expected)
        let records = try await history.pending(account: KDriveRESTTextRules.accountBinding(page.account))
        _ = try checkedPage(page)
        return records
    }

    public func checkFileTrash(_ review: KDriveRESTFileTrashReview, in expected: KDriveRESTPage, history: KDriveRESTFileTrashHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFileTrashStatus {
        let (client, page) = try checkedPage(expected)
        guard review.intent.account == KDriveRESTTextRules.accountBinding(page.account) else { throw KDriveRESTFailure.changed }
        return try await run(deliveringSettlement: true) {
            try await history.journal.readBackPending(
                review.intent,
                confirming: current,
                lostCustodyError: KDriveRESTFailure.changed,
                observe: { held in try await client.observeFileTrash(held.intent, account: page.account) },
                shouldRetire: { $0 == .inTrash }
            )
        }
    }

    public func clearFileTrash(_ review: KDriveRESTFileTrashReview, in expected: KDriveRESTPage, history: KDriveRESTFileTrashHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (_, page) = try checkedPage(expected)
        guard review.intent.account == KDriveRESTTextRules.accountBinding(page.account) else { throw KDriveRESTFailure.changed }
        try await run(deliveringSettlement: true) {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw KDriveRESTFailure.changed }
            try await history.retire(held)
        }
    }

    public func versionHistory(for id: Int64, in expected: KDriveRESTPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTVersionHistory {
        let (client, shown) = try checkedPage(expected)
        guard shown.canOfferFileDownload, let item = shown.items.first(where: { $0.id == id && $0.canBrowseVersions }),
              await current() else { throw KDriveRESTFailure.changed }
        let history = try await run { try await client.readVersionHistory(for: item, in: shown, confirming: current) }
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try checkedPage(shown)
        return history
    }

    public func readVersionText(_ id: Int64, from history: KDriveRESTVersionHistory, in expected: KDriveRESTPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> TextDocumentValue {
        guard let version = history.versions.first(where: { $0.id == id }), history.canOpenText(version)
        else { throw KDriveRESTFailure.changed }
        let bytes = try await versionBytes(id, from: history, in: expected, confirming: current)
        guard let text = try? TextDocumentValue.original(bytes) else { throw KDriveRESTTextSaveFailure.invalidText }
        return text
    }

    public func compareVersionText(_ id: Int64, from history: KDriveRESTVersionHistory, in expected: KDriveRESTPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> TextComparisonDocuments {
        let (client, page, item, version) = try checkedVersion(id, from: history, in: expected)
        guard history.canCompareText(version), await current() else { throw KDriveRESTFailure.changed }
        let documents = try await run {
            try await client.readVersionComparison(version, of: item, in: page, expecting: history.currentRevision, confirming: current)
        }
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try checkedPage(page)
        return documents
    }

    public func restoreEarlierTextVersion(_ id: Int64, from versions: KDriveRESTVersionHistory, in expected: KDriveRESTPage,
        history: KDriveRESTTextSaveHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> KDriveRESTTextSaveOutcome {
        let (client, page, item, version) = try checkedVersion(id, from: versions, in: expected)
        guard page.canOfferOriginalTextDraft, item.canOfferTextDraft, versions.canCompareText(version),
              let parent = page.trail.last else { throw KDriveRESTTextSaveFailure.unavailable }
        let file = KDriveRESTTextFile(id: item.id, parentID: parent.id, nameBytes: Data(item.name.utf8))
        let previousDraft = originalTextDrafts[file.id]
        let (outcome, retainedBackup) = try await run(deliveringSettlement: true) {
            guard await current() else { throw KDriveRESTTextSaveFailure.changed }
            try await client.verifyTextRoute(account: page.account, trail: page.trail)
            let live = try await client.observeText(file, requiringWrite: true)
            let reviewed = versions.currentRevision
            guard live.etag == reviewed.tag, live.byteCount == reviewed.bytes, await current()
            else { throw KDriveRESTTextSaveFailure.changed }
            let earlier = try await client.readVersion(version, of: item, in: page, expecting: reviewed, confirming: current)
            guard let contents = try? TextDocumentValue.original(earlier) else { throw KDriveRESTTextSaveFailure.invalidText }
            return try await Self.writeOriginalText(contents, to: file, expecting: live, in: page, using: client, history: history,
                validatingRestoredVersion: {
                    guard try await client.readVersion(version, of: item, in: page, expecting: reviewed,
                                                       confirming: current) == earlier else { throw KDriveRESTFailure.changed }
                }, confirming: current)
        }
        defer { withExtendedLifetime(retainedBackup) {} }
        if case .notSubmitted = outcome { return outcome }
        if originalTextDrafts[file.id] == previousDraft { originalTextDrafts[file.id] = nil }
        return outcome
    }

    public func prepareVersionDownload(_ id: Int64, from history: KDriveRESTVersionHistory, in expected: KDriveRESTPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan {
        try await prepareDownload(in: expected, to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            confirming: current) {
            let bytes = try await self.versionBytes(id, from: history, in: expected, confirming: current)
            return .init(body: bytes, access: access)
        }
    }

    private func versionBytes(_ id: Int64, from history: KDriveRESTVersionHistory, in expected: KDriveRESTPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        let (client, shown, item, version) = try checkedVersion(id, from: history, in: expected)
        guard await current() else { throw KDriveRESTFailure.changed }
        let data = try await run { try await client.readVersion(version, of: item, in: shown, confirming: current) }
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try checkedPage(shown)
        return data
    }

    private func checkedVersion(_ id: Int64, from history: KDriveRESTVersionHistory, in expected: KDriveRESTPage)
        throws -> (KDriveRESTClient, KDriveRESTPage, KDriveRESTItem, KDriveRESTVersion) {
        let (client, shown) = try checkedPage(expected)
        guard history.pageID == shown.id, shown.canOfferFileDownload,
              let item = shown.items.first(where: { $0.id == history.fileID && $0.canBrowseVersions }),
              item.name.utf8.elementsEqual(history.fileName.utf8),
              let version = history.versions.first(where: { $0.id == id && $0.canDownload }) else { throw KDriveRESTFailure.changed }
        return (client, shown, item, version)
    }

    public func prepareFileDownload(id: Int64, in expected: KDriveRESTPage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@MainActor @Sendable (Int, Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan {
        let (client, shown) = try checkedPage(expected)
        guard shown.canOfferFileDownload, let item = shown.items.first(where: { $0.id == id && $0.canDownloadToMac })
        else { throw KDriveRESTFailure.changed }
        guard !item.canStageDownload || stateDirectory != nil else { throw KDriveRESTFailure.downloadStagingUnavailable }
        return try await prepareDownload(in: shown, to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            confirming: current) {
            try await self.run {
                if item.canStageDownload, let stateDirectory {
                    let body = try await client.stageDownload(item, in: shown, stagingIn: stateDirectory,
                        reporting: receivedBytes, confirming: current)
                    return CloudDownloadProducer(staged: body, access: access)
                }
                let bytes = try await client.readDownload(item, in: shown, confirming: current)
                return CloudDownloadProducer(body: bytes, access: access)
            }
        }
    }

    public func inspectFolderDownload(_ id: Int64, in expected: KDriveRESTPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFolderDownload {
        let (client, page) = try checkedPage(expected)
        guard let item = page.items.first(where: { $0.id == id }), page.canOfferFolderDownload(item)
        else { throw KDriveRESTFailure.changed }
        let snapshot = try await run {
            try await client.captureDownloadFolder(item, in: page, deadline: .now + .seconds(60), confirming: current)
        }
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try checkedPage(page)
        return .init(pageID: page.id, snapshot: snapshot)
    }

    public func prepareFolderDownload(_ download: KDriveRESTFolderDownload, in expected: KDriveRESTPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil, progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedDirectoryPlan {
        let (client, page) = try checkedPage(expected)
        guard destination.isFileURL, download.pageID == page.id,
              let item = page.items.first(where: { $0.id == download.snapshot.root.id }),
              page.canOfferFolderDownload(item), item.name.utf8.elementsEqual(download.name.utf8), await current()
        else { throw KDriveRESTFailure.changed }
        let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
            chosenCloudRoots: chosenCloudRoots)
        let name = destination.lastPathComponent
        try await operations.checkLocalFolderDownload(target, name: name,
            longestPathBytes: download.snapshot.manifest.longestPathBytes, observing: directorySelection)
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try checkedPage(page)
        let contents = try await run {
            try await client.readDownloadFolder(download.snapshot, of: item, in: page,
                retaining: access, progress: progress, confirming: current)
        }
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try checkedPage(page)
        let producer = CloudFolderDownloadProducer(manifest: download.snapshot.manifest, contents: contents, access: access)
        let plan = try await operations.prepareLocalFolderDownload(target, name: name) { check in
            try check()
            return producer
        }
        do {
            guard await current() else { throw KDriveRESTFailure.changed }
            _ = try checkedPage(page)
            return plan
        } catch {
            await operations.discardUnusedReceivedDirectory(plan)
            throw error
        }
    }

    private func prepareDownload(in shown: KDriveRESTPage, to destination: URL, using operations: RecoverableFileOperations,
        chosenCloudRoots: [URL], confirming current: @escaping @MainActor @Sendable () -> Bool,
        loading: () async throws -> CloudDownloadProducer) async throws -> ReceivedFilePlan {
        guard destination.isFileURL, await current() else { throw KDriveRESTFailure.changed }
        let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
            chosenCloudRoots: chosenCloudRoots)
        let name = destination.lastPathComponent
        try await operations.checkLocalDownloadDestinations(target, names: [name])
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try checkedPage(shown)
        let producer = try await loading()
        let plan: ReceivedFilePlan
        do {
            try Task.checkCancellation()
            guard await current() else { throw KDriveRESTFailure.changed }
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
            try Task.checkCancellation()
            guard await current() else { throw KDriveRESTFailure.changed }
            _ = try checkedPage(shown)
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    public static var maximumOriginalTextBytes: Int { KDriveRESTTextRules.maximumBytes }

    public func readOriginalTextDraft(_ item: KDriveRESTItem, in expected: KDriveRESTPage) async throws -> KDriveRESTTextDraft {
        let (client, page) = try checkedPage(expected)
        guard page.canOfferTextDraft, let parent = page.trail.last else { throw KDriveRESTTextSaveFailure.unavailable }
        guard let selected = page.items.first(where: { $0.id == item.id }), selected.canOfferTextDraft,
              selected.name.utf8.elementsEqual(item.name.utf8), selected.byteCount == item.byteCount,
              let byteCount = selected.byteCount, !item.isFolder else { throw KDriveRESTTextSaveFailure.changed }
        let file = KDriveRESTTextFile(id: selected.id, parentID: parent.id, nameBytes: Data(selected.name.utf8))
        let original = try await run {
            try await client.readText(file, account: page.account, trail: page.trail,
                                      requiringWrite: page.canOfferOriginalTextDraft, expectedCount: Int(byteCount))
        }
        _ = try checkedPage(page)
        let draft = KDriveRESTTextDraft(id: UUID(), account: page.account, connectionID: page.connectionID,
                                       pageID: page.id, file: file, original: original)
        originalTextDrafts[file.id] = .issued(draft.id)
        return draft
    }

    public func readPreviewBytes(id: Int64, in expected: KDriveRESTPage, limit: Int = 25 * 1024 * 1024,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        let (client, page) = try checkedPage(expected)
        guard let item = page.items.first(where: { $0.id == id && !$0.isFolder }) else {
            throw KDriveRESTFailure.changed
        }
        return try await run {
            try await client.readPreviewBytes(id: item.id, limit: limit, confirming: current)
        }
    }

    public func readCurrentOriginalText(from draft: KDriveRESTTextDraft, in expected: KDriveRESTPage) async throws -> TextDocumentValue {
        let (client, page) = try checkedPage(expected)
        guard page.canOfferTextDraft, draft.account == page.account, draft.connectionID == page.connectionID,
              draft.pageID == page.id else { throw KDriveRESTTextSaveFailure.changed }
        let observed = try await run {
            try await client.readText(draft.file, account: page.account, trail: page.trail, requiringWrite: false)
        }
        _ = try checkedPage(page)
        return observed.contents
    }

    public func validateOriginalTextDraftForSave(_ draft: KDriveRESTTextDraft, in expected: KDriveRESTPage) throws {
        let (_, page) = try checkedPage(expected)
        try requireIssuedDraft(draft, on: page)
    }

    private func requireIssuedDraft(_ draft: KDriveRESTTextDraft, on page: KDriveRESTPage) throws {
        guard page.canOfferOriginalTextDraft else { throw KDriveRESTTextSaveFailure.unavailable }
        guard originalTextDrafts[draft.file.id] == .issued(draft.id), draft.account == page.account,
              draft.connectionID == page.connectionID, draft.pageID == page.id else { throw KDriveRESTTextSaveFailure.changed }
    }

    public func saveOriginalText(_ contents: TextDocumentValue, from draft: KDriveRESTTextDraft, in expected: KDriveRESTPage,
        history: KDriveRESTTextSaveHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> KDriveRESTTextSaveOutcome {
        let (client, page) = try checkedPage(expected)
        try requireIssuedDraft(draft, on: page)
        try Self.validateOriginalTextChange(contents, from: draft.contents)
        guard !slot.isBusy else { throw KDriveRESTFailure.busy }
        let attempt = UUID(), fileID = draft.file.id
        originalTextDrafts[fileID] = .saving(attempt)
        defer { if originalTextDrafts[fileID] == .saving(attempt) { originalTextDrafts[fileID] = nil } }

        let (outcome, retainedBackup) = try await run(deliveringSettlement: true) {
            try await Self.writeOriginalText(contents, to: draft.file, expecting: draft.original.revision, opened: draft.original,
                in: page, using: client, history: history, confirming: current)
        }
        defer { withExtendedLifetime(retainedBackup) {} }
        guard case .verified(let result) = outcome, let next = result.nextDraft else { return outcome }
        guard !slot.isBusy, originalTextDrafts[fileID] == .saving(attempt), (try? checkedPage(page)) != nil else {
            return .verified(.init(review: result.review, nextDraft: nil, backupSettled: result.backupSettled))
        }
        originalTextDrafts[fileID] = .issued(next.id)
        return outcome
    }

    private static func validateOriginalTextChange(_ contents: TextDocumentValue, from original: TextDocumentValue) throws {
        guard contents.format.encoding == .utf8, contents.format.bom == original.format.bom,
              contents.encoded.count <= KDriveRESTTextRules.maximumBytes,
              let reopened = try? TextDocumentValue.original(contents.encoded),
              reopened.format.bom == contents.format.bom, reopened.text.utf8.elementsEqual(contents.text.utf8)
        else { throw KDriveRESTTextSaveFailure.invalidText }
        guard contents.encoded != original.encoded else { throw KDriveRESTTextSaveFailure.unchanged }
    }

    private static func writeOriginalText(_ contents: TextDocumentValue, to file: KDriveRESTTextFile,
        expecting revision: KDriveRESTTextRevision, opened: KDriveRESTTextObservation? = nil, in page: KDriveRESTPage,
        using client: KDriveRESTClient, history: KDriveRESTTextSaveHistory,
        validatingRestoredVersion: (@Sendable () async throws -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> (KDriveRESTTextSaveOutcome, KDriveRESTTextSaveHistory.ReviewReservation?) {
        guard await current() else { throw KDriveRESTTextSaveFailure.changed }
        let before = try await client.readText(file, account: page.account, trail: page.trail,
                                               requiringWrite: true, expecting: revision)
        guard opened.map({ $0 == before }) != false, await current() else { throw KDriveRESTTextSaveFailure.changed }
        if opened == nil { try validateOriginalTextChange(contents, from: before.contents) }
        try Task.checkCancellation()
        let original = before.contents.encoded
        let intent = KDriveRESTTextSaveIntent(version: 1, id: UUID(), account: KDriveRESTTextRules.accountBinding(page.account),
            driveID: page.driveID, storedTrail: page.trail.map(KDriveRESTTextFolder.init), file: file,
            originalRevision: before.revision,
            original: original, originalDigest: KDriveRESTTextRules.digest(original),
            submittedSize: contents.encoded.count, submittedDigest: KDriveRESTTextRules.digest(contents.encoded))
        let held = try await history.add(intent)
        defer { withExtendedLifetime(held) {} }
        let review = KDriveRESTTextSaveReview(intent: held.intent)
        // Reservations in both namespaces precede their cross-checks,
        // including when another app instance is operating on this file.
        do {
            let renames = KDriveRESTRenameHistory(stateDirectory: history.stateDirectory)
            guard try await !renames.overlaps(account: intent.account, name: intent.file.name,
                in: intent.trail, fileID: intent.file.id) else { throw KDriveRESTRenameFailure.awaitingReview }
            let trash = KDriveRESTFileTrashHistory(stateDirectory: history.stateDirectory)
            guard try await !trash.overlaps(account: intent.account, fileID: intent.file.id, name: intent.file.name,
                in: intent.trail) else { throw KDriveRESTFileTrashFailure.awaitingReview }
        } catch {
            guard await history.retireUnsubmitted(held) else { return (.notSubmitted(review), nil) }
            throw error
        }
        let request: URLRequest
        do {
            try await validatingRestoredVersion?()
            try await client.verifyTextRoute(account: page.account, trail: held.intent.trail)
            guard try await client.observeText(held.intent.file, requiringWrite: true) == before.revision
            else { throw KDriveRESTTextSaveFailure.changed }
            try await history.revalidate(held)
            request = try client.makeOriginalTextUpload(contents.encoded, intent: held.intent, account: page.account)
            guard await current() else { throw KDriveRESTTextSaveFailure.changed }
            try Task.checkCancellation()
        } catch {
            if validatingRestoredVersion != nil, await history.retireUnsubmitted(held) { throw error }
            return (.notSubmitted(review), nil)
        }

        // Custody is durable before this one submission. An interrupted
        // or unexpected reply can only be settled by a later read.
        let verified: KDriveRESTTextObservation
        do {
            switch try await client.submitOriginalText(request, intent: held.intent) {
            case .preconditionFailure: return (.sawPreconditionFailure(review), nil)
            case .unconfirmed: return (.needsReview(review), nil)
            case .acknowledged: break
            }
            verified = try await client.readText(held.intent.file, account: page.account, trail: held.intent.trail,
                                                 requiringWrite: false, expectedCount: held.intent.submittedSize)
            guard held.intent.check(verified) == .matchingSubmission,
                  verified.contents.encoded == contents.encoded else { return (.needsReview(review), nil) }
        } catch { return (.needsReview(review), nil) }

        let archived: KDriveRESTTextSaveHistory.ReviewReservation
        do { archived = try await history.settle(held, after: verified) }
        catch { return (.verified(.init(review: review, nextDraft: nil, backupSettled: false)), nil) }

        let settled = KDriveRESTVerifiedTextSave(review: archived.review, nextDraft: nil, backupSettled: true)
        guard opened != nil, await current(), !Task.isCancelled else { return (.verified(settled), archived) }
        let checked: KDriveRESTTextObservation
        do {
            checked = try await client.readText(held.intent.file, account: page.account, trail: held.intent.trail,
                                                requiringWrite: true, expecting: verified.revision)
            guard checked == verified else { return (.verified(settled), archived) }
        } catch { return (.verified(settled), archived) }
        do { try await history.revalidate(archived) }
        catch is CancellationError { return (.verified(settled), archived) }
        catch { return (.verified(.init(review: archived.review, nextDraft: nil, backupSettled: false)), archived) }
        guard await current(), !Task.isCancelled else { return (.verified(settled), archived) }
        let next = KDriveRESTTextDraft(id: UUID(), account: page.account, connectionID: page.connectionID,
                                      pageID: page.id, file: held.intent.file, original: checked)
        return (.verified(.init(review: archived.review, nextDraft: next, backupSettled: true)), archived)
    }

    public func originalTextSaveActivity(in expected: KDriveRESTPage,
                                         history: KDriveRESTTextSaveHistory) async throws -> KDriveRESTTextSaveActivity {
        let (_, page) = try checkedPage(expected)
        let report = try await history.activity(account: KDriveRESTTextRules.accountBinding(page.account))
        _ = try checkedPage(page)
        return .init(reviews: report.reviews.filter { $0.intent.driveID == page.driveID },
                     hasUnavailableRecords: report.hasUnavailableRecords)
    }

    public func pendingOriginalTextSaves(in expected: KDriveRESTPage,
                                         history: KDriveRESTTextSaveHistory) async throws -> [KDriveRESTTextSaveReview] {
        let report = try await originalTextSaveActivity(in: expected, history: history)
        guard !report.reviews.isEmpty || !report.hasUnavailableRecords else { throw KDriveRESTTextSaveFailure.backupUnavailable }
        return report.reviews
    }

    public func checkOriginalTextSave(_ review: KDriveRESTTextSaveReview, in expected: KDriveRESTPage,
                                       history: KDriveRESTTextSaveHistory) async throws -> KDriveRESTTextSaveStatus {
        let (client, page) = try checkedTextReview(review, in: expected)
        return try await run {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            let observed = try await client.readText(held.intent.file, account: page.account, trail: held.intent.trail,
                                                     requiringWrite: false)
            try await history.revalidate(held)
            return held.intent.check(observed)
        }
    }

    public func readOriginalTextSaveBackup(_ review: KDriveRESTTextSaveReview, in expected: KDriveRESTPage,
                                            history: KDriveRESTTextSaveHistory) async throws -> TextDocumentValue {
        _ = try checkedTextReview(review, in: expected)
        return try await run {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            try await history.revalidate(held)
            return try TextDocumentValue.original(held.intent.original)
        }
    }

    public func retireOriginalTextSaveBackup(_ review: KDriveRESTTextSaveReview, in expected: KDriveRESTPage,
        history: KDriveRESTTextSaveHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        _ = try checkedTextReview(review, in: expected)
        try await run(deliveringSettlement: true) {
            guard await current() else { throw KDriveRESTTextSaveFailure.changed }
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw KDriveRESTTextSaveFailure.changed }
            try await history.retire(held)
        }
    }

    private func checkedTextReview(_ review: KDriveRESTTextSaveReview, in expected: KDriveRESTPage) throws
        -> (KDriveRESTClient, KDriveRESTPage) {
        let (client, page) = try checkedPage(expected)
        guard review.intent.driveID == page.driveID,
              review.intent.account == KDriveRESTTextRules.accountBinding(page.account) else { throw KDriveRESTTextSaveFailure.changed }
        return (client, page)
    }
}

private extension KDriveRESTClient {
    func readTrash(account: KDriveRESTAccount, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> KDriveRESTTrashReport {
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try await readAccount(matching: account)
        var items: [KDriveRESTTrashReport.Item] = []
        var identifiers: Set<Int64> = []
        var cursors: Set<String> = []
        var cursor: String?
        // Display a bounded set of the newest entries without making the user load each page.
        for _ in 0..<4 {
            guard await current() else { throw KDriveRESTFailure.changed }
            var query = [URLQueryItem(name: "limit", value: String(Self.maximumRows)),
                         .init(name: "order_by", value: "deleted_at"), .init(name: "order", value: "desc")]
            if let cursor { query.append(.init(name: "cursor", value: cursor)) }
            let batch: Children = try await get("/3/drive/\(driveID)/trash", query: query, limit: 192 << 10)
            guard batch.result == "success", batch.response_at > 0, batch.data.count <= Self.maximumRows else {
                throw KDriveRESTFailure.unexpectedReply
            }
            for entry in batch.data {
                guard entry.drive_id == driveID, entry.id > Self.rootID, identifiers.insert(entry.id).inserted,
                      Self.validName(entry.name), entry.size.map({ $0 >= 0 }) != false,
                      entry.deleted_at.map({ (1...253_402_300_799).contains($0) }) != false else {
                    throw KDriveRESTFailure.unexpectedReply
                }
                guard entry.status == "trashed", entry.visibility == "is_in_private_space" else { continue }
                items.append(.init(name: entry.name, isFolder: entry.type == .dir,
                    byteCount: entry.type == .file ? entry.size : nil,
                    deletedAt: entry.deleted_at.map { Date(timeIntervalSince1970: TimeInterval($0)) }))
            }
            guard batch.has_more else { cursor = nil; break }
            guard let next = batch.cursor, (1...4096).contains(next.utf8.count),
                  !next.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains), cursors.insert(next).inserted else {
                throw KDriveRESTFailure.unexpectedReply
            }
            cursor = next
        }
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try await readAccount(matching: account)
        return .init(items: items, withheldItems: identifiers.count - items.count, hasMore: cursor != nil)
    }

    func checkFileBeforeTrash(_ item: KDriveRESTItem, in page: KDriveRESTPage) async throws -> KDriveNamespaceFileRevision {
        guard page.canOfferFileTrash, page.connectionID == connectionID, let parent = page.trail.last?.id
        else { throw KDriveRESTFileTrashFailure.unavailable }
        try await verifyTextRoute(account: page.account, trail: page.trail)
        let listing = try await children(in: parent)
        guard !listing.has_more, let named = Self.uniqueRenameName(item.name, kind: .file, in: listing.data), named.id == item.id,
              named.revised_at == item.contentRevisedAt, named.size == item.byteCount
        else { throw KDriveRESTFailure.changed }
        guard let head = try await namespaceFileHead(id: item.id, name: Data(item.name.utf8), parent: parent, requiring: .trash),
              head.creation.createdBy == page.account.userID else { throw KDriveRESTFileTrashFailure.unavailable }
        guard head.content.revisedAt == item.contentRevisedAt, head.content.byteCount == item.byteCount
        else { throw KDriveRESTFailure.changed }
        return head
    }

    private enum NamespaceFilePermission { case trash, move }

    private func namespaceFileHead(id: Int64, name: Data, parent: Int64,
                                   requiring permission: NamespaceFilePermission? = nil) async throws -> KDriveNamespaceFileRevision? {
        let response: Reply<RenameEntry> = try await get(itemPath(id),
            query: [.init(name: "with", value: "capabilities,etag,lock,hash")], limit: 64 << 10)
        let observed = response.data.item
        let entry = observed.entry
        guard response.result == "success", observed.matches(id: id, parent: parent, name: name, driveID: driveID),
              entry.capabilities?.can_read == true,
              permission != .trash || entry.capabilities?.can_delete == true,
              permission != .move || entry.capabilities?.can_move == true,
              let owner = entry.created_by, let created = entry.created_at, let time = entry.revised_at, let size = entry.size,
              let tag = observed.etag, let hash = response.data.hash else { return nil }
        let revision = KDriveNamespaceFileRevision(creation: .init(createdBy: owner, createdAt: created),
                                               content: .init(byteCount: size, revisedAt: time, hash: hash), etag: tag)
        return revision.isValid ? revision : nil
    }

    func observeFileTrash(_ intent: KDriveFileTrashIntent, account: KDriveRESTAccount) async throws -> KDriveRESTFileTrashStatus {
        guard intent.account == KDriveRESTTextRules.accountBinding(account), let parent = intent.parentID else {
            throw KDriveRESTFailure.changed
        }
        try await verifyTextRoute(account: account, trail: intent.trail)
        let listing = try await children(in: parent)
        guard !listing.has_more else { return .unconfirmed }
        let request = try makeRequest("/3/drive/\(driveID)/trash/\(intent.fileID)", accept: "application/json")
        let reply = try await perform(request, reading: [200], limit: 64 << 10)
        switch reply.status {
        case 200:
            guard let payload = try? JSONDecoder().decode(Reply<RenameEntry>.self, from: reply.body), payload.result == "success" else {
                throw KDriveRESTFailure.unexpectedReply
            }
            let item = payload.data.item.entry
            let stamp = intent.revision
            guard !listing.data.contains(where: { $0.id == intent.fileID }),
                  item.id == intent.fileID, item.drive_id == driveID, item.parent_id == parent,
                  item.type == .file, Data(item.name.utf8) == intent.nameBytes, item.status == "trashed",
                  item.visibility == "is_in_private_space", item.deleted_at.map({ $0 > 0 }) == true,
                  item.created_by == stamp.creation.createdBy, item.created_at == stamp.creation.createdAt,
                  item.revised_at == stamp.content.revisedAt, item.size == stamp.content.byteCount,
                  payload.data.hash.map({ $0 == stamp.content.hash }) != false else { return .unconfirmed }
            return .inTrash
        case 404:
            guard let row = Self.uniqueRenameName(intent.name, kind: .file, in: listing.data), row.id == intent.fileID,
                  row.revised_at == intent.revision.content.revisedAt, row.size == intent.revision.content.byteCount,
                  try await namespaceFileHead(id: intent.fileID, name: intent.nameBytes, parent: parent) == intent.revision
            else { return .unconfirmed }
            return .inOriginalFolder
        case 401, 403: throw KDriveRESTFailure.accessDenied
        default: throw KDriveRESTFailure.unexpectedReply
        }
    }

    func makeFileTrashRequest(_ intent: KDriveFileTrashIntent) throws -> URLRequest {
        try intent.validate()
        guard permitsFileTrash else { throw KDriveRESTFileTrashFailure.unavailable }
        // The files endpoint moves to Trash. The distinct trash DELETE permanently removes data.
        var request = try makeRequest("/2/drive/\(driveID)/files/\(intent.fileID)", accept: "application/json")
        request.httpMethod = "DELETE"
        return request
    }

    func submitFileTrash(_ request: URLRequest) async throws -> Bool {
        let reply = try await perform(request, reading: [200], limit: 16 << 10)
        guard reply.status == 200,
              let accepted = try? JSONDecoder().decode(Reply<RenameAcknowledgement>.self, from: reply.body)
        else { return false }
        return accepted.result == "success" && accepted.data.isValid
    }
}

private extension KDriveRESTClient {
    private struct TextEntry: Decodable {
        let entry: Entry
        let mimeType: String?
        let etag: String?
        let available: Bool

        private enum CodingKeys: String, CodingKey { case status, lock, mime_type, etag }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            entry = try Entry(from: decoder)
            mimeType = try values.decodeIfPresent(String.self, forKey: .mime_type)
            etag = try values.decodeIfPresent(String.self, forKey: .etag)
            let hasLock = try values.contains(.lock) && !values.decodeNil(forKey: .lock)
            available = values.contains(.status) && entry.isAvailable && !hasLock
        }

        func matches(_ file: KDriveRESTTextFile, driveID: Int64) -> Bool {
            matches(id: file.id, parent: file.parentID, name: file.nameBytes, driveID: driveID)
        }

        func matches(id: Int64, parent: Int64, name: Data, driveID: Int64, kind: Entry.Kind = .file) -> Bool {
            entry.id == id && entry.drive_id == driveID && entry.parent_id == parent
                && name == Data(entry.name.utf8) && entry.type == kind
                && entry.visibility == "is_in_private_space" && available
        }
    }

    struct DownloadRevision: Equatable, Sendable {
        let tag: String
        let bytes: Int
        let mediaType: String
    }

    private struct VersionPage: Decodable {
        let result: String
        let data: [KDriveRESTVersion]
        let total: Int
        let page: Int
        let pages: Int
        let items_per_page: Int
    }

    private func listVersions(for id: Int64) async throws -> (versions: [KDriveRESTVersion], hasMore: Bool) {
        let maximum = 100
        let response: VersionPage = try await get(itemPath(id) + "/versions", query: [
            .init(name: "page", value: "1"), .init(name: "per_page", value: String(maximum)),
            .init(name: "total", value: "true"), .init(name: "order_by", value: "created_at"), .init(name: "order", value: "desc")
        ], limit: 256 << 10)
        guard response.result == "success", response.page == 1, (1...maximum).contains(response.items_per_page),
              response.total >= response.data.count, response.data.count == min(response.total, response.items_per_page)
        else { throw KDriveRESTFailure.unexpectedReply }
        let (pages, remainder) = response.total.quotientAndRemainder(dividingBy: response.items_per_page)
        guard response.pages == pages + (remainder == 0 ? 0 : 1) || response.total == 0 && response.pages == 1,
              Set(response.data.map(\.id)).count == response.data.count,
              response.data.allSatisfy({ $0.id > 0 && $0.byteCount >= 0 && (1...253_402_300_799).contains($0.createdAt) &&
                  ($0.mimeType == nil || $0.mimeType.flatMap(Self.regularMediaType) != nil) })
        else { throw KDriveRESTFailure.unexpectedReply }
        let versions = response.data.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }
        return (versions, response.pages > 1)
    }

    func readVersionHistory(for item: KDriveRESTItem, in page: KDriveRESTPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTVersionHistory {
        let before = try await observeDownload(item, in: page, requiringPermission: true, checkingVersion: true)
        guard await current() else { throw KDriveRESTFailure.changed }
        let history = try await listVersions(for: item.id)
        guard await current(), try await observeDownload(item, in: page, requiringPermission: true, checkingVersion: true) == before,
              await current() else { throw KDriveRESTFailure.changed }
        return .init(fileName: item.name, versions: history.versions, hasMore: history.hasMore, fileID: item.id,
            pageID: page.id, currentRevision: before)
    }

    func readVersion(_ version: KDriveRESTVersion, of item: KDriveRESTItem, in page: KDriveRESTPage,
        expecting revision: DownloadRevision? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        try await checkedVersionBody(version, of: item, in: page, expecting: revision, confirming: current).bytes
    }

    func readVersionComparison(_ version: KDriveRESTVersion, of item: KDriveRESTItem, in page: KDriveRESTPage,
        expecting revision: DownloadRevision, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> TextComparisonDocuments {
        let earlier = try await checkedVersionBody(version, of: item, in: page, expecting: revision, confirming: current).bytes
        guard let left = try? TextDocumentValue.original(earlier) else { throw KDriveRESTTextSaveFailure.invalidText }
        let latest = try await checkedDownload(item, in: page, requiringPermission: true, expecting: revision, confirming: current).bytes
        guard await current(), try await listVersions(for: item.id).versions.contains(version),
              try await observeDownload(item, in: page, requiringPermission: true, checkingVersion: true) == revision,
              await current() else { throw KDriveRESTFailure.changed }
        guard let right = try? TextDocumentValue.original(latest) else { throw KDriveRESTTextSaveFailure.invalidText }
        return .init(left: left, right: right)
    }

    func prepareVersionCopy(_ version: KDriveRESTVersion, of item: KDriveRESTItem, in page: KDriveRESTPage,
        expecting revision: DownloadRevision? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTCopyPayload {
        let checked = try await checkedVersionBody(version, of: item, in: page, expecting: revision, confirming: current)
        return .init(checked.bytes, validating: {
            guard await current(), try await self.listVersions(for: item.id).versions.contains(version),
                  try await self.observeDownload(item, in: page, requiringPermission: true, checkingVersion: true) == checked.file,
                  await current() else { throw KDriveRESTFailure.changed }
        })
    }

    private func checkedVersionBody(_ version: KDriveRESTVersion, of item: KDriveRESTItem, in page: KDriveRESTPage,
        expecting file: DownloadRevision? = nil, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> (bytes: Data, file: DownloadRevision) {
        guard await current() else { throw KDriveRESTFailure.changed }
        let before = try await observeDownload(item, in: page, requiringPermission: true, checkingVersion: true)
        guard file.map({ $0 == before }) != false, await current(), try await listVersions(for: item.id).versions.contains(version),
              await current() else { throw KDriveRESTFailure.changed }
        var request = try makeRequest("/2/drive/\(driveID)/files/\(item.id)/versions/\(version.id)/download",
            accept: "application/octet-stream")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let reply = try await perform(request, reading: [200], limit: Int(version.byteCount))
        if [401, 403].contains(reply.status) { throw KDriveRESTFailure.accessDenied }
        guard reply.status == 200, reply.headers["Content-Range"] == nil,
              reply.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) != false,
              let mime = reply.headers["Content-Type"].flatMap(Self.regularMediaType),
              mime == "application/octet-stream" || mime == version.mimeType.flatMap(Self.regularMediaType),
              reply.body.count == version.byteCount else { throw KDriveRESTFailure.unexpectedReply }
        guard await current(), try await listVersions(for: item.id).versions.contains(version),
              try await observeDownload(item, in: page, requiringPermission: true, checkingVersion: true) == before,
              await current() else { throw KDriveRESTFailure.changed }
        return (reply.body, before)
    }

    private static func regularMediaType(_ value: String) -> String? {
        guard (3...255).contains(value.utf8.count), !value.contains(","),
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              let first = value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first else { return nil }
        let mime = first.trimmingCharacters(in: .whitespaces).lowercased()
        let parts = mime.split(separator: "/", omittingEmptySubsequences: false)
        let punctuation = "!#$&-.^_+".utf8
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy {
            (97...122).contains($0) || (48...57).contains($0) || punctuation.contains($0)
        } }), parts[0] != "inode", mime != "application/x-macos" else { return nil }
        return mime
    }

    func observeDownload(_ item: KDriveRESTItem, in page: KDriveRESTPage, requiringPermission: Bool,
        checkingVersion: Bool = false, checkingDisplayedRevision: Bool = false) async throws -> DownloadRevision {
        let readable = if checkingVersion { item.canBrowseVersions }
            else if checkingDisplayedRevision { item.canStageDownload }
            else { item.canDownload }
        guard page.connectionID == connectionID, page.canOfferFileDownload, readable,
              let parent = page.trail.last, !page.trail.contains(where: { $0.id == item.id }) else { throw KDriveRESTFailure.changed }
        _ = try await readAccount(matching: page.account)
        try await verify(page.trail)
        return try await observeDownloadEntry(item, beneath: parent.id, requiringPermission: requiringPermission,
            checkingDisplayedRevision: checkingDisplayedRevision)
    }

    private func observeDownloadEntry(_ item: KDriveRESTItem, beneath parent: Int64,
        requiringPermission: Bool, checkingDisplayedRevision: Bool = false) async throws -> DownloadRevision {
        let reply: Reply<TextEntry> = try await contentMetadata(item.id)
        let observed = reply.data
        guard reply.result == "success", observed.matches(id: item.id, parent: parent, name: Data(item.name.utf8), driveID: driveID),
              observed.entry.capabilities?.can_read == true, let count = observed.entry.size, count == item.byteCount,
              !checkingDisplayedRevision || observed.entry.revised_at == item.contentRevisedAt,
              let bytes = Int(exactly: count), let tag = observed.etag,
              KDriveRESTTextRules.validator(tag), let mime = observed.mimeType.flatMap(Self.regularMediaType)
        else { throw KDriveRESTFailure.changed }
        let reportedPermission = observed.entry.capabilities?.can_download
        guard reportedPermission != false, !requiringPermission || reportedPermission == true else { throw KDriveRESTFailure.accessDenied }
        return .init(tag: tag, bytes: bytes, mediaType: mime)
    }

    func readDownload(_ item: KDriveRESTItem, in page: KDriveRESTPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        try await checkedDownload(item, in: page, requiringPermission: false, confirming: current).bytes
    }

    func prepareDuplicate(_ item: KDriveRESTItem, in page: KDriveRESTPage, expecting revision: DownloadRevision? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTCopyPayload {
        let checked = try await checkedDownload(item, in: page, requiringPermission: true, expecting: revision, confirming: current)
        return .init(checked.bytes, validating: {
            guard await current(), try await self.observeDownload(item, in: page, requiringPermission: true) == checked.revision,
                  await current() else { throw KDriveRESTFailure.changed }
        })
    }

    private func checkedDownload(_ item: KDriveRESTItem, in page: KDriveRESTPage, requiringPermission: Bool,
        expecting revision: DownloadRevision? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> (bytes: Data, revision: DownloadRevision) {
        try await checkedDownload(id: item.id, expecting: revision, confirming: current) {
            try await observeDownload(item, in: page, requiringPermission: requiringPermission)
        }
    }

    private func checkedDownload(id: Int64, expecting revision: DownloadRevision?,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        observing observe: () async throws -> DownloadRevision) async throws -> (bytes: Data, revision: DownloadRevision) {
        guard await current() else { throw KDriveRESTFailure.changed }
        let before = try await observe()
        guard revision.map({ $0 == before }) != false, await current() else { throw KDriveRESTFailure.changed }
        let reply = try await contentBody(id, limit: before.bytes, confirming: current)
        try Self.requireDownloadResponse(reply, revision: before)
        guard reply.body.count == before.bytes else { throw KDriveRESTFailure.unexpectedReply }
        guard await current() else { throw KDriveRESTFailure.changed }
        guard try await observe() == before, await current()
        else { throw KDriveRESTFailure.changed }
        return (reply.body, before)
    }

    func stageDownload(_ item: KDriveRESTItem, in page: KDriveRESTPage, stagingIn stateDirectory: URL,
        reporting progress: (@MainActor @Sendable (Int, Int) -> Void)?,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ProviderStagedTransferBody {
        guard await current() else { throw KDriveRESTFailure.changed }
        let revision = try await observeDownload(item, in: page, requiringPermission: true, checkingDisplayedRevision: true)
        guard await current() else { throw KDriveRESTFailure.changed }
        let spool = try await ProviderTransferSpool.openKDriveDownload(in: stateDirectory, expectedBytes: revision.bytes)
        do {
            guard await current() else { throw KDriveRESTFailure.changed }
            await progress?(0, revision.bytes)
            try await withContentRequest(item.id, confirming: current) { request, permitsHandoff in
                try await receive(request, revision.bytes, { reply in
                    if permitsHandoff, reply.status == 302 { throw try ContentHandoff(reply) }
                    try Self.requireDownloadResponse(reply, revision: revision)
                }, { chunk, offset in
                    try Task.checkCancellation()
                    try await spool.append(chunk, offset: offset)
                    let received = offset + chunk.count
                    if received == revision.bytes || received >> 20 != offset >> 20 {
                        guard await current() else { throw KDriveRESTFailure.changed }
                        await progress?(received, revision.bytes)
                    }
                })
            }
            guard await current(),
                  try await observeDownload(item, in: page, requiringPermission: true, checkingDisplayedRevision: true) == revision,
                  await current() else { throw KDriveRESTFailure.changed }
            return try await spool.seal(expectedSHA256: nil)
        } catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    private static func requireDownloadResponse(_ reply: BoundedProviderHTTPS.Reply, revision: DownloadRevision) throws {
        if [401, 403].contains(reply.status) { throw KDriveRESTFailure.accessDenied }
        guard reply.status == 200, reply.headers["Content-Range"] == nil,
              reply.headers["Content-Length"].map({ $0 == String(revision.bytes) }) != false,
              reply.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) != false,
              let mime = reply.headers["Content-Type"].flatMap(Self.regularMediaType),
              mime == "application/octet-stream" || mime == revision.mediaType
        else { throw KDriveRESTFailure.unexpectedReply }
    }

    func captureDownloadFolder(_ item: KDriveRESTItem, in page: KDriveRESTPage, deadline: ContinuousClock.Instant,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFolderInventory {
        guard page.connectionID == connectionID, page.canOfferFolderDownload(item), let parent = page.trail.last
        else { throw KDriveRESTFailure.changed }
        try await checkFolderRead(before: deadline, confirming: current)
        _ = try await readAccount(matching: page.account)
        try await verify(page.trail)
        let root = try await directory(item.id, beneath: parent.id)
        guard root.visibility == "is_in_private_space", root.name.utf8.elementsEqual(item.name.utf8)
        else { throw KDriveRESTFailure.changed }

        var nodes: [DownloadTreeManifest.Node] = [.init(components: [], size: nil)]
        var folders = [root]
        var files: [KDriveRESTFolderInventory.StoredFile] = []
        var seen = Set(page.trail.map(\.id) + [root.id])
        var remainingBytes = KDriveRESTSession.maximumDownloadBytes
        func walk(_ folder: KDriveRESTDirectory, path: [Data], trail: [KDriveRESTDirectory]) async throws {
            try await checkFolderRead(before: deadline, confirming: current)
            let reply = try await children(in: folder.id)
            guard !reply.has_more,
                  reply.data.count <= CloudFolderDownloadProducer.maximumFiles + CloudFolderDownloadProducer.maximumFolders
            else { throw KDriveRESTFailure.folderDownloadUnavailable }
            for entry in reply.data.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
                try await checkFolderRead(before: deadline, confirming: current)
                let name = Data(entry.name.utf8)
                guard entry.isAvailable, entry.visibility == "is_in_private_space", seen.insert(entry.id).inserted
                else { throw KDriveRESTFailure.changed }
                guard DownloadTreeManifest.localName(name) != nil, !entry.name.contains("\\"),
                      path.count < CloudFolderDownloadProducer.maximumDepth
                else { throw KDriveRESTFailure.folderDownloadUnavailable }
                let relative = path + [name]
                if entry.type == .dir {
                    guard folders.count <= CloudFolderDownloadProducer.maximumFolders, trail.count < 8
                    else { throw KDriveRESTFailure.folderDownloadUnavailable }
                    let child = try await directory(entry.id, beneath: folder.id)
                    guard child.visibility == entry.visibility, child.name.utf8.elementsEqual(name)
                    else { throw KDriveRESTFailure.changed }
                    folders.append(child)
                    nodes.append(.init(components: relative, size: nil))
                    try await walk(child, path: relative, trail: trail + [child])
                } else {
                    let row = entry.listedItem
                    guard row.canDownload, files.count < CloudFolderDownloadProducer.maximumFiles,
                          let size = entry.size, size <= remainingBytes else { throw KDriveRESTFailure.folderDownloadUnavailable }
                    let revision = try await observeDownloadEntry(row, beneath: folder.id, requiringPermission: true)
                    remainingBytes -= revision.bytes
                    files.append(.init(id: entry.id, trail: trail, name: name, revision: revision))
                    nodes.append(.init(components: relative, size: UInt64(revision.bytes)))
                }
            }
        }
        try await walk(root, path: [], trail: page.trail + [root])
        _ = try await readAccount(matching: page.account)
        try await verify(page.trail + [root])
        try await checkFolderRead(before: deadline, confirming: current)
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw KDriveRESTFailure.folderDownloadUnavailable }
        return .init(root: root, folders: folders, files: files, manifest: manifest)
    }

    func readDownloadFolder(_ expected: KDriveRESTFolderInventory, of item: KDriveRESTItem, in page: KDriveRESTPage,
        retaining access: any Sendable, progress: (@MainActor @Sendable (Int) -> Void)?,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> [CloudDownloadProducer] {
        let deadline = ContinuousClock.now + .seconds(60)
        func requireInventory() async throws {
            let fresh = try await captureDownloadFolder(item, in: page, deadline: deadline, confirming: current)
            guard fresh == expected else { throw KDriveRESTFailure.changed }
        }
        try await requireInventory()
        var contents: [CloudDownloadProducer] = []
        for (index, file) in expected.files.enumerated() {
            try await checkFolderRead(before: deadline, confirming: current)
            guard let parent = file.trail.last else { throw KDriveRESTFailure.changed }
            let checked = try await checkedDownload(id: file.id, expecting: file.revision, confirming: current) {
                try await checkFolderRead(before: deadline, confirming: current)
                _ = try await readAccount(matching: page.account)
                try await verify(file.trail)
                return try await observeDownloadEntry(file.item, beneath: parent.id, requiringPermission: true)
            }
            contents.append(.init(body: checked.bytes, access: access))
            await progress?(index + 1)
        }
        try await requireInventory()
        return contents
    }

    private func checkFolderRead(before deadline: ContinuousClock.Instant,
        confirming current: @MainActor @Sendable () -> Bool) async throws {
        try Task.checkCancellation()
        guard .now < deadline else { throw KDriveRESTFailure.unavailable }
        guard await current() else { throw KDriveRESTFailure.changed }
    }

    private func contentMetadata(_ id: Int64) async throws -> Reply<TextEntry> {
        try await get(itemPath(id), query: [.init(name: "with", value: "capabilities,etag,lock")], limit: 64 << 10)
    }

    func readPreviewBytes(id: Int64, limit: Int, confirming current: (@MainActor @Sendable () -> Bool)?) async throws -> Data {
        let reply = try await contentBody(id, limit: limit, confirming: current)
        guard reply.status == 200 else { throw KDriveRESTFailure.unexpectedReply }
        return reply.body
    }

    private func contentBody(_ id: Int64, limit: Int, confirming current: (@MainActor @Sendable () -> Bool)? = nil)
        async throws -> BoundedProviderHTTPS.Reply {
        try await withContentRequest(id, confirming: current) { request, permitsHandoff in
            let reply = try await perform(request, reading: [200], limit: limit)
            if permitsHandoff, reply.status == 302 { throw try ContentHandoff(reply) }
            return reply
        }
    }

    private func withContentRequest<Value>(_ id: Int64, confirming current: (@MainActor @Sendable () -> Bool)?,
        loading load: (URLRequest, Bool) async throws -> Value) async throws -> Value {
        if let current, !(await current()) { throw KDriveRESTFailure.changed }
        try Task.checkCancellation()
        var request = try makeRequest("/2/drive/\(driveID)/files/\(id)/download", accept: "application/octet-stream")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        do { return try await load(request, true) }
        catch let handoff as ContentHandoff {
            try Task.checkCancellation()
            if let current, !(await current()) { throw KDriveRESTFailure.changed }
            return try await load(handoff.request, false)
        }
    }

    /// One explicit v2 delivery handoff. The transport itself refuses redirects.
    private struct ContentHandoff: Error {
        private static let deliveryHost = "download.kdrive.infomaniakusercontent.com"
        let request: URLRequest

        init(_ reply: BoundedProviderHTTPS.Reply) throws {
            guard let raw = reply.headers["Location"], (1...8192).contains(raw.utf8.count),
                  raw.utf8.allSatisfy({ (0x21...0x7e).contains($0) && $0 != 0x5c }),
                  let address = URLComponents(string: raw), address.scheme == "https",
                  address.user == nil, address.password == nil, address.port == nil, address.fragment == nil,
                  let host = address.host?.lowercased(), address.encodedHost?.lowercased() == host,
                  Self.isDeliveryHost(host), address.percentEncodedPath.hasPrefix("/"), address.percentEncodedPath.count > 1,
                  let url = address.url, url.absoluteString == raw else { throw KDriveRESTFailure.unexpectedReply }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "GET"
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            self.request = request
        }

        private static func isDeliveryHost(_ host: String) -> Bool {
            if host == deliveryHost { return true }
            guard host.hasSuffix("." + deliveryHost) else { return false }
            let label = host.dropLast(deliveryHost.count + 1).utf8
            func isLetterOrDigit(_ byte: UInt8) -> Bool { (97...122).contains(byte) || (48...57).contains(byte) }
            return (1...63).contains(label.count) && label.first.map(isLetterOrDigit) == true
                && label.last.map(isLetterOrDigit) == true && label.allSatisfy { isLetterOrDigit($0) || $0 == 0x2d }
        }
    }

    private struct UploadError: Decodable {
        struct Reason: Decodable { let code: String }
        let result: String
        let error: Reason
    }

    enum OriginalTextAcknowledgement { case acknowledged, preconditionFailure, unconfirmed }

    func verifyTextRoute(account: KDriveRESTAccount, trail: [KDriveRESTDirectory]) async throws {
        guard KDriveRESTTextRules.privateTrail(trail) else { throw KDriveRESTTextSaveFailure.changed }
        let observed = try await readAccount()
        guard observed.account == account else { throw KDriveRESTTextSaveFailure.changed }
        try await verify(trail)
    }

    func observeText(_ file: KDriveRESTTextFile, requiringWrite: Bool) async throws -> KDriveRESTTextRevision {
        guard file.isValid, !requiringWrite || permitsOriginalTextSave else { throw KDriveRESTTextSaveFailure.unavailable }
        let response = try await contentMetadata(file.id)
        let observed = response.data
        guard response.result == "success", observed.matches(file, driveID: driveID),
              observed.entry.capabilities?.can_read == true, !requiringWrite || observed.entry.capabilities?.can_write == true,
              let count = observed.entry.size, (0...Int64(KDriveRESTTextRules.maximumBytes)).contains(count),
              let tag = observed.etag, let mime = observed.mimeType else { throw KDriveRESTTextSaveFailure.changed }
        let revision = KDriveRESTTextRevision(etag: tag, byteCount: Int(count), mimeType: mime)
        guard revision.isValid else { throw KDriveRESTTextSaveFailure.unavailable }
        return revision
    }

    func readText(_ file: KDriveRESTTextFile, account: KDriveRESTAccount, trail: [KDriveRESTDirectory],
                  requiringWrite: Bool, expectedCount: Int? = nil,
                  expecting expectedRevision: KDriveRESTTextRevision? = nil) async throws -> KDriveRESTTextObservation {
        guard trail.last?.id == file.parentID, !trail.contains(where: { $0.id == file.id }) else {
            throw KDriveRESTTextSaveFailure.changed
        }
        try await verifyTextRoute(account: account, trail: trail)
        let before = try await observeText(file, requiringWrite: requiringWrite)
        guard expectedCount.map({ $0 == before.byteCount }) != false,
              expectedRevision.map({ $0 == before }) != false else { throw KDriveRESTTextSaveFailure.changed }
        let reply = try await contentBody(file.id, limit: before.byteCount)
        guard reply.status == 200, reply.headers["Content-Range"] == nil,
              reply.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) != false,
              reply.body.count == before.byteCount else { throw KDriveRESTTextSaveFailure.changed }
        guard let contents = try? TextDocumentValue.original(reply.body) else { throw KDriveRESTTextSaveFailure.invalidText }
        try await verifyTextRoute(account: account, trail: trail)
        guard try await observeText(file, requiringWrite: requiringWrite) == before else { throw KDriveRESTTextSaveFailure.changed }
        return .init(revision: before, contents: contents)
    }

    func makeOriginalTextUpload(_ bytes: Data, intent: KDriveRESTTextSaveIntent, account: KDriveRESTAccount) throws -> URLRequest {
        try intent.validate()
        guard permitsOriginalTextSave, intent.driveID == driveID, intent.account == KDriveRESTTextRules.accountBinding(account),
              bytes.count == intent.submittedSize, KDriveRESTTextRules.digest(bytes) == intent.submittedDigest else {
            throw KDriveRESTTextSaveFailure.changed
        }
        let hash = intent.submittedDigest.map { String(format: "%02x", $0) }.joined()
        var request = try makeRequest("/3/drive/\(driveID)/upload", query: [
            .init(name: "file_id", value: String(intent.file.id)),
            .init(name: "total_size", value: String(bytes.count)),
            .init(name: "total_chunk_hash", value: "sha256:" + hash)
        ], accept: "application/json")
        request.httpMethod = "POST"
        request.httpBody = bytes
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue(intent.originalRevision.etag, forHTTPHeaderField: "If-Match")
        return request
    }

    func submitOriginalText(_ request: URLRequest, intent: KDriveRESTTextSaveIntent) async throws -> OriginalTextAcknowledgement {
        let reply = try await perform(request, reading: [200, 412], limit: 64 << 10)
        switch reply.status {
        case 412:
            guard let failure = try? JSONDecoder().decode(UploadError.self, from: reply.body),
                  failure.result == "error", failure.error.code == "file_concurrent_modification_error"
            else { return .unconfirmed }
            return .preconditionFailure
        case 200:
            guard let positive = try? JSONDecoder().decode(Reply<TextEntry>.self, from: reply.body),
                  positive.result == "success", positive.data.matches(intent.file, driveID: driveID),
                  positive.data.entry.size == Int64(intent.submittedSize),
                  positive.data.mimeType == intent.originalRevision.mimeType else { return .unconfirmed }
            return .acknowledged
        default: return .unconfirmed
        }
    }
}

extension KDriveRESTSession {
    public static func acceptsNewFileName(_ name: String, differingFrom original: String? = nil) -> Bool {
        KDriveRESTFileCopyIntent.validName(name) && original.map {
            KDriveRESTFileCopyIntent.comparisonName($0) != KDriveRESTFileCopyIntent.comparisonName(name)
        } != false
    }

    public func createEmptyFile(named name: String, in expected: KDriveRESTPage, history: KDriveRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFileCopyOutcome {
        try await publishFileCopy(named: name, in: expected, history: history, confirming: current, loading: { .init(Data()) })
    }

    public func createFolder(named name: String, in expected: KDriveRESTPage, history: KDriveRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFileCopyOutcome {
        try await publishFileCopy(named: name, in: expected, history: history, creating: .folder,
            confirming: current, loading: { .init(Data()) })
    }

    public func uploadLocalFile(_ source: KDriveRESTUploadSelection, named name: String, in expected: KDriveRESTPage,
        excluding roots: [URL], history: KDriveRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFileCopyOutcome {
        try await publishFileCopy(named: name, in: expected, history: history, confirming: current, loading: {
            .init(try await source.read(excluding: roots), validating: { try await source.validate(excluding: roots) })
        })
    }

    public func uploadLocalFiles(_ sources: [KDriveRESTUploadSelection], in expected: KDriveRESTPage, excluding roots: [URL],
        history: KDriveRESTFileCopyHistory, reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> CloudUploadGroupReport {
        let (client, page) = try checkedPage(expected)
        guard page.canOfferNewFiles else { throw KDriveRESTFileCopyFailure.unavailable }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        let normalized: @Sendable (String) -> String = KDriveRESTFileCopyIntent.comparisonName
        guard CloudUploadGroup.valid(files, acceptsName: { Self.acceptsNewFileName($0) },
            matches: { normalized($0) == normalized($1) }) else { throw KDriveRESTFileCopyFailure.invalidName }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw CancellationError() }
            let existingNames = try await client.namesForUploadGroup(in: page, adding: files.count)
            return await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw CancellationError() }
                guard !existingNames.contains(normalized(file.name)) else { throw FileOperationFailure.conflict }
            }, reporting: progress, writing: { file in
                guard await current() else { throw CancellationError() }
                let outcome = try await Self.publishFileCopy(named: file.name, in: page, on: client, history: history,
                    creating: .file, confirming: current, loading: {
                        .init(try await file.source.read(excluding: roots), validating: { try await file.source.validate(excluding: roots) })
                    })
                switch outcome {
                case .verified(let actual, let retained):
                    guard actual.utf8.elementsEqual(file.name.utf8) else {
                        return .verifiedUnderDifferentName(actual: actual, localRecordRetained: retained)
                    }
                    return retained ? .verifiedWithRecord : .verified
                case .nameInUse(false): throw FileOperationFailure.conflict
                case .nameInUse(true), .notSubmitted(true): return .stoppedWithRecord
                case .notSubmitted(false):
                    try Task.checkCancellation()
                    throw KDriveRESTFailure.changed
                case .needsReview: return .unconfirmed
                }
            }, message: { error in
                if let file = error as? FileOperationFailure { return file.userMessage }
                if let copy = error as? KDriveRESTFileCopyFailure { return copy.userMessage }
                return "Traverse couldn’t verify the selected kDrive file or folder."
            })
        }
    }

    public func duplicateFile(id: Int64, named name: String, in expected: KDriveRESTPage, history: KDriveRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFileCopyOutcome {
        let (client, page) = try checkedPage(expected)
        guard let item = page.items.first(where: { $0.id == id && $0.canDownload }) else { throw KDriveRESTFailure.changed }
        guard Self.acceptsNewFileName(name, differingFrom: item.name) else { throw KDriveRESTFileCopyFailure.invalidName }
        return try await publishFileCopy(named: name, in: page, history: history, confirming: current, loading: {
            try await client.prepareDuplicate(item, in: page, confirming: current)
        })
    }

    public func observeFileForPaneCopy(_ id: Int64, in expected: KDriveRESTPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTPaneCopySource {
        let (client, page) = try checkedPage(expected)
        guard let item = page.items.first(where: { $0.id == id && $0.canDownload }), await current() else {
            throw KDriveRESTFailure.changed
        }
        let revision = try await run {
            try await client.observeDownload(item, in: page, requiringPermission: true)
        }
        guard await current() else { throw KDriveRESTFailure.changed }
        _ = try checkedPage(page)
        return .init(owner: self, page: page, item: item, content: .current(revision))
    }

    public func versionSourceForPaneCopy(_ id: Int64, from history: KDriveRESTVersionHistory, in expected: KDriveRESTPage) throws
        -> KDriveRESTPaneCopySource {
        let (_, page, item, version) = try checkedVersion(id, from: history, in: expected)
        return .init(owner: self, page: page, item: item, content: .earlier(version, current: history.currentRevision))
    }

    public func copyFileFromPane(_ source: KDriveRESTPaneCopySource, named name: String, in expected: KDriveRESTPage,
        history: KDriveRESTFileCopyHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> KDriveRESTFileCopyOutcome {
        let (_, page) = try checkedPage(expected)
        guard source.owner !== self, page.canReceiveFileCopy(from: source.page) else { throw KDriveRESTFileCopyFailure.unavailable }
        return try await publishFileCopy(named: name, in: page, history: history, fromAnotherPane: true,
            confirming: current, loading: {
            try await source.owner.loadFileForPaneCopy(source, confirming: current)
        })
    }

    private func loadFileForPaneCopy(_ source: KDriveRESTPaneCopySource,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTCopyPayload {
        let (client, page) = try checkedPage(source.page)
        let payload = try await run {
            switch source.content {
            case .current(let revision):
                try await client.prepareDuplicate(source.item, in: page, expecting: revision, confirming: current)
            case .earlier(let version, let revision):
                try await client.prepareVersionCopy(version, of: source.item, in: page, expecting: revision, confirming: current)
            }
        }
        _ = try checkedPage(page)
        return .init(payload.bytes, validating: {
            try await self.revalidatePaneCopyPayload(payload, in: page)
        })
    }

    private func revalidatePaneCopyPayload(_ payload: KDriveRESTCopyPayload, in page: KDriveRESTPage) async throws {
        _ = try checkedPage(page)
        try await run { try await payload.validate() }
        _ = try checkedPage(page)
    }

    public func copyVersion(_ id: Int64, from versions: KDriveRESTVersionHistory, named name: String,
        in expected: KDriveRESTPage, history: KDriveRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFileCopyOutcome {
        let (client, page, item, version) = try checkedVersion(id, from: versions, in: expected)
        guard Self.acceptsNewFileName(name, differingFrom: item.name) else { throw KDriveRESTFileCopyFailure.invalidName }
        return try await publishFileCopy(named: name, in: page, history: history, confirming: current, loading: {
            try await client.prepareVersionCopy(version, of: item, in: page, confirming: current)
        })
    }

    public func publishTextCopy(_ contents: TextDocumentValue, named name: String, from draft: KDriveRESTTextDraft,
        in expected: KDriveRESTPage, history: KDriveRESTFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFileCopyOutcome {
        let (_, page) = try checkedPage(expected)
        guard draft.account == page.account, draft.connectionID == page.connectionID, draft.pageID == page.id,
              draft.file.parentID == page.trail.last?.id else { throw KDriveRESTFailure.changed }
        guard Self.acceptsNewFileName(name, differingFrom: draft.name) else { throw KDriveRESTFileCopyFailure.invalidName }
        guard contents.format.encoding == .utf8, contents.encoded.count <= KDriveRESTTextRules.maximumBytes,
              let reopened = try? TextDocumentValue.original(contents.encoded), reopened.format.bom == contents.format.bom,
              reopened.text.utf8.elementsEqual(contents.text.utf8) else { throw KDriveRESTFileCopyFailure.invalidText }
        return try await publishFileCopy(named: name, in: expected, history: history, confirming: current, loading: { .init(contents.encoded) })
    }

    private func publishFileCopy(named name: String, in expected: KDriveRESTPage, history: KDriveRESTFileCopyHistory,
        creating creation: KDriveRESTClient.Creation = .file, fromAnotherPane: Bool = false,
        confirming current: @escaping @MainActor @Sendable () -> Bool, loading: @escaping @Sendable () async throws -> KDriveRESTCopyPayload) async throws
        -> KDriveRESTFileCopyOutcome {
        let (client, page) = try checkedPage(expected)
        switch creation {
        case .file where !page.canOfferNewFiles: throw KDriveRESTFileCopyFailure.unavailable
        case .folder where !page.canOfferNewFolders: throw KDriveRESTFileCopyFailure.folderUnavailable
        default: break
        }
        guard Self.acceptsNewFileName(name) else { throw KDriveRESTFileCopyFailure.invalidName }
        return try await run(deliveringSettlement: true, deliveringToOtherConnection: fromAnotherPane) {
            try await Self.publishFileCopy(named: name, in: page, on: client, history: history,
                creating: creation, fromAnotherPane: fromAnotherPane, confirming: current, loading: loading)
        }
    }

    private static func publishFileCopy(named name: String, in page: KDriveRESTPage, on client: KDriveRESTClient,
        history: KDriveRESTFileCopyHistory, creating creation: KDriveRESTClient.Creation, fromAnotherPane: Bool = false,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        loading: @Sendable () async throws -> KDriveRESTCopyPayload) async throws -> KDriveRESTFileCopyOutcome {
        guard await current() else { return .notSubmitted(localRecordRetained: false) }
        let initial = try await client.fileCopyInventory(for: name, in: page, requiring: creation)
        guard initial.matches.isEmpty else { return .nameInUse(localRecordRetained: false) }
        guard await current() else { return .notSubmitted(localRecordRetained: false) }
        let payload = try await loading()
        let bytes = payload.bytes
        guard bytes.count <= KDriveRESTUploadSelection.maximumBytes, await current() else {
            return .notSubmitted(localRecordRetained: false)
        }
        let intent = KDriveRESTFileCopyIntent(account: page.account, trail: page.trail, name: name, contents: bytes,
            creatingFolder: creation == .folder)
        let held = try await history.add(intent)
        defer { withExtendedLifetime(held) {} }
        func keepRecordIfRetirementFails() async -> Bool {
            do { try await history.retire(held); return false }
            catch { return true }
        }
        let latest: KDriveRESTClient.FileCopyInventory
        let request: URLRequest
        do {
            let renames = KDriveRESTRenameHistory(stateDirectory: history.stateDirectory)
            guard try await !renames.overlaps(account: intent.account, name: intent.name, in: intent.trail) else {
                guard !(await keepRecordIfRetirementFails()) else { return .notSubmitted(localRecordRetained: true) }
                throw KDriveRESTRenameFailure.awaitingReview
            }
            let trash = KDriveRESTFileTrashHistory(stateDirectory: history.stateDirectory)
            guard try await !trash.overlaps(account: intent.account, name: intent.name, in: intent.trail) else {
                guard !(await keepRecordIfRetirementFails()) else { return .notSubmitted(localRecordRetained: true) }
                throw KDriveRESTFileTrashFailure.awaitingReview
            }
            // Finish the separate source connection's lookups before the receiving folder's last check.
            if fromAnotherPane { try await payload.validate() }
            latest = try await client.fileCopyInventory(for: name, in: page, requiring: creation)
            guard latest.matches.isEmpty else { return .nameInUse(localRecordRetained: await keepRecordIfRetirementFails()) }
            if !fromAnotherPane { try await payload.validate() }
            try await history.revalidate(held)
            request = try client.makeCreationRequest(bytes, intent: held.intent, page: page)
            guard await current() else { return .notSubmitted(localRecordRetained: await keepRecordIfRetirementFails()) }
            try Task.checkCancellation()
        } catch KDriveRESTRenameFailure.awaitingReview {
            throw KDriveRESTRenameFailure.awaitingReview
        } catch KDriveRESTFileTrashFailure.awaitingReview {
            throw KDriveRESTFileTrashFailure.awaitingReview
        } catch {
            return .notSubmitted(localRecordRetained: await keepRecordIfRetirementFails())
        }
        do {
            switch try await client.submitCreation(request, in: page, intent: held.intent) {
            case .nameInUse: return .nameInUse(localRecordRetained: await keepRecordIfRetirementFails())
            case .unconfirmed: return .needsReview
            case .created(let item):
                guard !initial.identifiers.contains(item.id), !latest.identifiers.contains(item.id) else { return .needsReview }
                // The acknowledged item belongs to this request. Keep checking it through the retained connection
                // when the initiating pane loses focus. Stop and disconnect still cancel this worker.
                if creation == .file { try await history.acknowledge(item, for: held) }
                try Task.checkCancellation()
                if creation == .folder {
                    let visible = try await client.fileCopyInventory(for: name, in: page)
                    guard visible.matches.count == 1, visible.matches.first?.id == item.id,
                          try await client.confirmsCreatedFolder(item, in: page) else { return .needsReview }
                } else {
                    let readback = try await client.readDownload(item, in: page, confirming: { !Task.isCancelled })
                    guard readback == bytes else { return .needsReview }
                }
                try Task.checkCancellation()
                return .verified(name: item.name, localRecordRetained: await keepRecordIfRetirementFails())
            }
        } catch { return .needsReview }
    }

    public func pendingFileCopies(in expected: KDriveRESTPage, history: KDriveRESTFileCopyHistory) async throws -> [KDriveRESTFileCopyReview] {
        let (_, page) = try checkedPage(expected)
        let result = try await history.pending(in: page)
        _ = try checkedPage(expected)
        return result
    }

    public func checkFileCopy(_ record: KDriveRESTFileCopyReview, in expected: KDriveRESTPage,
        history: KDriveRESTFileCopyHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTFileCopyState {
        let (client, page) = try checkedPage(expected)
        guard record.canCheck(in: page) else { throw KDriveRESTFailure.changed }
        return try await run {
            let held = try await history.reserve(record)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw KDriveRESTFailure.changed }
            let acknowledgement = try await history.acknowledgement(for: held)
            guard await current() else { throw KDriveRESTFailure.changed }
            let name = acknowledgement?.name ?? held.intent.name
            let different: KDriveRESTFileCopyState = acknowledgement.map { .acknowledgedFile(name: $0.name, matches: false) } ?? .different
            let inventory = try await client.fileCopyInventory(for: name, in: page)
            guard await current() else { throw KDriveRESTFailure.changed }
            guard !inventory.matches.isEmpty else { return acknowledgement == nil ? .missing : different }
            guard inventory.matches.count == 1, let item = inventory.matches.first,
                  item.name.utf8.elementsEqual(name.utf8), item.isFolder == held.intent.createsFolder,
                  acknowledgement.map({ item.id == $0.fileID }) != false
            else { return different }
            if held.intent.createsFolder {
                let visible = try await client.confirmsCreatedFolder(item, in: page)
                try await history.revalidate(held)
                guard await current() else { throw KDriveRESTFailure.changed }
                return visible ? .folderVisible : .different
            }
            guard item.byteCount == Int64(held.intent.byteCount) else { return different }
            let bytes = try await client.readDownload(item, in: page, confirming: current)
            guard try await history.acknowledgement(for: held) == acknowledgement else { throw KDriveRESTFailure.changed }
            guard await current() else { throw KDriveRESTFailure.changed }
            if let acknowledgement { return .acknowledgedFile(name: acknowledgement.name, matches: held.intent.matches(bytes)) }
            return held.intent.matches(bytes) ? .matchingContents : .different
        }
    }

    public func clearFileCopy(_ record: KDriveRESTFileCopyReview, in expected: KDriveRESTPage,
        history: KDriveRESTFileCopyHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (_, page) = try checkedPage(expected)
        guard record.intent.belongs(to: page) else { throw KDriveRESTFailure.changed }
        try await run(deliveringSettlement: true) {
            let held = try await history.reserve(record)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw KDriveRESTFailure.changed }
            try await history.retire(held)
        }
    }
}

private extension KDriveRESTClient {
    struct FileCopyInventory {
        let matches: [KDriveRESTItem]
        let identifiers: Set<Int64>
    }

    func fileCopyInventory(for name: String, in page: KDriveRESTPage, requiring creation: Creation? = nil) async throws -> FileCopyInventory {
        let children = try await fileCopyChildren(in: page, requiring: creation)
        let comparedName = KDriveRESTFileCopyIntent.comparisonName(name)
        let matches = children.filter { KDriveRESTFileCopyIntent.comparisonName($0.name) == comparedName }.map(\.listedItem)
        return .init(matches: matches, identifiers: Set(children.map(\.id)))
    }

    func namesForUploadGroup(in page: KDriveRESTPage, adding count: Int) async throws -> Set<String> {
        let children = try await fileCopyChildren(in: page, requiring: .file)
        guard children.count <= Self.maximumRows - count else { throw KDriveRESTFileCopyFailure.unavailable }
        return Set(children.map { KDriveRESTFileCopyIntent.comparisonName($0.name) })
    }

    private func fileCopyChildren(in page: KDriveRESTPage, requiring creation: Creation?) async throws -> [Entry] {
        guard page.connectionID == connectionID, page.canOfferFileDownload, let folder = page.trail.last,
              creation == nil || permitsFileCopies else { throw KDriveRESTFileCopyFailure.unavailable }
        _ = try await readAccount(matching: page.account)
        try await verify(page.trail, requiring: creation)
        let children = try await children(in: folder.id)
        guard !children.has_more else { throw KDriveRESTFileCopyFailure.unavailable }
        try await verify(page.trail, requiring: creation)
        return children.data
    }

    func confirmsCreatedFolder(_ item: KDriveRESTItem, in page: KDriveRESTPage) async throws -> Bool {
        guard item.isFolder, let parent = page.trail.last else { return false }
        let fresh = try await directory(item.id, beneath: parent.id)
        return fresh.name.utf8.elementsEqual(item.name.utf8) && fresh.visibility == "is_in_private_space"
    }

    func makeCreationRequest(_ bytes: Data, intent: KDriveRESTFileCopyIntent, page: KDriveRESTPage) throws -> URLRequest {
        try intent.validate()
        guard permitsFileCopies, page.connectionID == connectionID, intent.belongs(to: page), let parent = page.trail.last,
              parent.id == intent.trail.last?.id, intent.matches(bytes) else { throw KDriveRESTFailure.changed }
        if intent.createsFolder {
            var request = try makeRequest(itemPath(parent.id) + "/directory", accept: "application/json")
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(["name": intent.name])
            return request
        }
        let checksum = intent.sha256.map { String(format: "%02x", $0) }.joined()
        var request = try makeRequest("/3/drive/\(driveID)/upload", query: [
            .init(name: "directory_id", value: String(parent.id)), .init(name: "file_name", value: intent.name),
            .init(name: "conflict", value: "error"), .init(name: "client_token", value: intent.id.uuidString.lowercased()),
            .init(name: "total_size", value: String(bytes.count)), .init(name: "total_chunk_hash", value: "sha256:" + checksum)
        ], accept: "application/json")
        request.httpMethod = "POST"
        request.httpBody = bytes
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        return request
    }

    enum CreationAcknowledgement { case nameInUse, unconfirmed, created(KDriveRESTItem) }

    func submitCreation(_ request: URLRequest, in page: KDriveRESTPage, intent: KDriveRESTFileCopyIntent) async throws -> CreationAcknowledgement {
        let reply = try await perform(request, reading: intent.createsFolder ? [200] : [200, 409], limit: 64 << 10,
                                      deliveringCompletedResponse: !intent.createsFolder)
        if !intent.createsFolder, reply.status == 409, let error = try? JSONDecoder().decode(UploadError.self, from: reply.body),
           error.result == "error", error.error.code == "file_already_exists_error" { return .nameInUse }
        guard reply.status == 200, let acknowledgement = try? JSONDecoder().decode(Reply<Entry>.self, from: reply.body),
              acknowledgement.result == "success" else { return .unconfirmed }
        let item = acknowledgement.data
        // The upload route can assign a new filename. Folder creation requires the requested name.
        guard item.id > Self.rootID, !page.trail.contains(where: { $0.id == item.id }), item.drive_id == driveID,
              item.parent_id == page.trail.last?.id, item.type == (intent.createsFolder ? .dir : .file), item.isAvailable,
              item.visibility == "is_in_private_space", KDriveRESTFileCopyIntent.validName(item.name),
              intent.createsFolder ? item.name.utf8.elementsEqual(intent.name.utf8) : item.size == Int64(intent.byteCount)
        else { return .unconfirmed }
        return .created(item.listedItem)
    }
}

extension KDriveRESTSession {
    public static func acceptsRename(_ name: String, differingFrom original: String) -> Bool {
        KDriveRESTRenameIntent.accepts(name, differingFrom: original)
    }

    public func renameFile(id: Int64, to name: String, in expected: KDriveRESTPage, history: KDriveRESTRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTRenameOutcome {
        let (client, page) = try checkedPage(expected)
        guard page.canOfferFileRename, let item = page.items.first(where: { $0.id == id && $0.canOfferRename }) else {
            throw KDriveRESTRenameFailure.unavailable
        }
        guard Self.acceptsRename(name, differingFrom: item.name) else { throw KDriveRESTRenameFailure.invalidName }
        return try await run(deliveringSettlement: true) {
            try await Self.renameItem(item, to: name, in: page, on: client, history: history, confirming: current)
        }
    }

    public func renameEmptyFolder(id: Int64, to name: String, in expected: KDriveRESTPage, history: KDriveRESTRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTRenameOutcome {
        let (client, page) = try checkedPage(expected)
        let item = try Self.selectedEmptyFolder(id, in: page)
        guard Self.acceptsRename(name, differingFrom: item.name) else { throw KDriveRESTRenameFailure.invalidName }
        return try await run(deliveringSettlement: true) {
            try await Self.renameItem(item, to: name, in: page, on: client, history: history, confirming: current)
        }
    }

    public func moveFileToPane(_ id: Int64, in expected: KDriveRESTPage, to receiver: KDriveRESTSession,
        in destination: KDriveRESTPage, history: KDriveRESTRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTRenameOutcome {
        let (sourceClient, source) = try checkedPage(expected)
        guard destination.canReceiveFileMove(from: source), let item = source.items.first(where: { $0.id == id && $0.canOfferRename })
        else { throw KDriveRESTFailure.unavailable }
        return try await run(deliveringSettlement: true) {
            try await receiver.receivePaneMove(item, from: source, on: sourceClient, in: destination, history: history, confirming: current)
        }
    }

    private func receivePaneMove(_ item: KDriveRESTItem, from source: KDriveRESTPage, on sourceClient: KDriveRESTClient,
        in expected: KDriveRESTPage, history: KDriveRESTRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTRenameOutcome {
        let (targetClient, target) = try checkedPage(expected)
        guard target.canReceiveFileMove(from: source) else { throw KDriveRESTFailure.changed }
        return try await run(deliveringSettlement: true) {
            try await Self.performPaneMove(item, from: source, on: sourceClient, to: target, on: targetClient,
                history: history, confirming: current)
        }
    }

    private static func performPaneMove(_ item: KDriveRESTItem, from source: KDriveRESTPage, on sourceClient: KDriveRESTClient,
        to target: KDriveRESTPage, on targetClient: KDriveRESTClient, history: KDriveRESTRenameHistory,
        confirming current: @MainActor @Sendable () -> Bool) async throws -> KDriveRESTRenameOutcome {
        let initial: KDriveRESTClient.PaneMoveSource
        let held: KDriveRESTRenameHistory.Reservation
        do {
            guard await current() else { return .notSubmitted(localRecordRetained: false) }
            initial = try await sourceClient.checkPaneMoveSource(item, in: source)
            let destination = try await targetClient.checkPaneMoveDestination(for: item.name, in: target)
            guard await current() else { return .notSubmitted(localRecordRetained: false) }
            try Task.checkCancellation()
            guard !destination.occupied else { return .nameInUse(localRecordRetained: false) }
            held = try await history.add(.init(moving: item, from: source, to: target,
                                              sourceParent: initial.parent, targetParent: destination.parent, file: initial.file))
        } catch is CancellationError { return .notSubmitted(localRecordRetained: false) }
        defer { withExtendedLifetime(held) {} }
        let intent = held.intent
        let request: URLRequest
        do {
            try await history.requireNoOtherFileActivity(intent)
            try await history.revalidate(held)
            let destination = try await targetClient.checkPaneMoveDestination(for: item.name, in: target)
            guard destination.parent == intent.move?.destinationParent else { throw KDriveRESTFailure.changed }
            guard !destination.occupied else { return .nameInUse(localRecordRetained: !(await history.retireSettled(held))) }
            let latest = try await sourceClient.checkPaneMoveSource(item, in: source)
            try await history.revalidate(held)
            guard latest == initial, await current() else { throw KDriveRESTFailure.changed }
            request = try sourceClient.makePaneMove(intent, from: source, to: target)
            try Task.checkCancellation()
        } catch {
            guard await history.retireSettled(held) else { return .notSubmitted(localRecordRetained: true) }
            if error is CancellationError { return .notSubmitted(localRecordRetained: false) }
            throw error
        }
        do {
            let acknowledgement = try await sourceClient.submitNamespaceMutation(request)
            guard acknowledgement != .unconfirmed else { return .needsReview }
            try Task.checkCancellation()
            let observed = try await sourceClient.observePaneMove(intent, account: source.account, receiving: targetClient)
            try await history.revalidate(held)
            try Task.checkCancellation()
            switch acknowledgement {
            case .accepted where observed.state == .destinationFolder:
                return .verified(localRecordRetained: !(await history.retireSettled(held)))
            case .conflict where observed.state == .originalFolder && observed.occupied:
                return .nameInUse(localRecordRetained: !(await history.retireSettled(held)))
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    public func checkEmptyFolderForRename(id: Int64, in expected: KDriveRESTPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (client, page) = try checkedPage(expected)
        let item = try Self.selectedEmptyFolder(id, in: page)
        try await run {
            guard await current() else { throw KDriveRESTRenameFailure.changed }
            _ = try await client.checkRenameSource(item, to: nil, in: page)
            guard await current() else { throw KDriveRESTRenameFailure.changed }
        }
        _ = try checkedPage(page)
    }

    private static func selectedEmptyFolder(_ id: Int64, in page: KDriveRESTPage) throws -> KDriveRESTItem {
        guard page.canOfferEmptyFolderRename, let item = page.items.first(where: {
            $0.id == id && $0.isFolder && KDriveRESTFileCopyIntent.validName($0.name)
        }) else { throw KDriveRESTRenameFailure.folderUnavailable }
        return item
    }

    private static func renameItem(_ item: KDriveRESTItem, to name: String, in page: KDriveRESTPage, on client: KDriveRESTClient,
        history: KDriveRESTRenameHistory, confirming current: @MainActor @Sendable () -> Bool) async throws -> KDriveRESTRenameOutcome {
        let initial: KDriveRESTClient.RenameHead
        let held: KDriveRESTRenameHistory.Reservation
        do {
            guard await current() else { return .notSubmitted(localRecordRetained: false) }
            guard let head = try await client.checkRenameSource(item, to: name, in: page) else {
                return .nameInUse(localRecordRetained: false)
            }
            guard await current() else { return .notSubmitted(localRecordRetained: false) }
            try Task.checkCancellation()
            initial = head
            let intent = KDriveRESTRenameIntent(account: page.account, trail: page.trail, item: item, name: name,
                                              witness: head.witness)
            held = try await history.add(intent)
        } catch is CancellationError {
            return .notSubmitted(localRecordRetained: false)
        }
        let intent = held.intent
        defer { withExtendedLifetime(held) {} }
        let request: URLRequest
        do {
            try await history.requireNoOtherFileActivity(intent)
            try await history.revalidate(held)
            guard let latest = try await client.checkRenameSource(item, to: name, in: page) else {
                return .nameInUse(localRecordRetained: !(await history.retireSettled(held)))
            }
            try await history.revalidate(held)
            guard latest == initial, await current() else { throw KDriveRESTRenameFailure.changed }
            request = try client.makeRename(intent, in: page)
            try Task.checkCancellation()
        } catch {
            guard await history.retireSettled(held) else { return .notSubmitted(localRecordRetained: true) }
            if error is CancellationError { return .notSubmitted(localRecordRetained: false) }
            throw error
        }
        do {
            let acknowledgement = try await client.submitNamespaceMutation(request)
            guard acknowledgement != .unconfirmed else { return .needsReview }
            // Acknowledged work settles through its retained account even if the
            // presenting pane loses focus. Stop or disconnect still cancels it.
            try Task.checkCancellation()
            let observed = try await client.observeRename(intent, in: page, checkingEmptiness: intent.isFolder)
            try await history.revalidate(held)
            try Task.checkCancellation()
            switch acknowledgement {
            case .accepted where observed.state == .requestedName && observed.empty:
                return .verified(localRecordRetained: !(await history.retireSettled(held)))
            case .conflict where observed.state == .originalName && observed.nameOccupied:
                return .nameInUse(localRecordRetained: !(await history.retireSettled(held)))
            default: return .needsReview
            }
        } catch { return .needsReview }
    }

    public func pendingRenames(in expected: KDriveRESTPage, history: KDriveRESTRenameHistory) async throws -> [KDriveRESTRenameReview] {
        let (_, page) = try checkedPage(expected)
        let entries = try await history.pending(in: page)
        _ = try checkedPage(page)
        return entries
    }

    public func checkRename(_ review: KDriveRESTRenameReview, in expected: KDriveRESTPage, history: KDriveRESTRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> KDriveRESTRenameState {
        let (client, page) = try checkedPage(expected)
        guard review.canCheck(in: page) else { throw KDriveRESTRenameFailure.changed }
        return try await run {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw KDriveRESTRenameFailure.changed }
            let state: KDriveRESTRenameState
            if held.intent.move != nil {
                state = try await client.observePaneMove(held.intent, account: page.account, receiving: client).state
            } else {
                state = try await client.observeRename(held.intent, in: page).state
            }
            try await history.revalidate(held)
            guard await current() else { throw KDriveRESTRenameFailure.changed }
            if state == .destinationFolder { _ = await history.retireSettled(held) }
            return state
        }
    }

    public func clearRename(_ review: KDriveRESTRenameReview, in expected: KDriveRESTPage, history: KDriveRESTRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        let (_, page) = try checkedPage(expected)
        guard review.intent.belongs(to: page) else { throw KDriveRESTRenameFailure.changed }
        try await run(deliveringSettlement: true) {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            guard await current() else { throw KDriveRESTRenameFailure.changed }
            try await history.retire(held)
        }
    }
}

private extension KDriveRESTClient {
    struct RenameHead: Equatable, Sendable {
        let nameBytes: Data
        let witness: KDriveRESTRenameWitness
        let etag: String?
        let mayRename: Bool
    }

    private struct RenameEntry: Decodable {
        let item: TextEntry
        let hash: String?

        private enum CodingKeys: String, CodingKey { case hash }

        init(from decoder: Decoder) throws {
            item = try TextEntry(from: decoder)
            hash = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .hash)
        }
    }

    private struct RenameAcknowledgement: Decodable {
        let cancel_id: String
        let valid_until: Int64

        var isValid: Bool {
            (1...255).contains(cancel_id.utf8.count) && valid_until > 0
                && !cancel_id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }
    }

    private struct RenameBody: Encodable { let name: String }
    private struct MoveBody: Encodable { let conflict = "error" }
    enum RenameSubmission: Equatable { case accepted, conflict, unconfirmed }

    struct PaneMoveSource: Equatable, Sendable {
        let parent: KDriveRESTRenameFolderStamp
        let file: KDriveNamespaceFileRevision
    }

    func checkPaneMoveSource(_ item: KDriveRESTItem, in page: KDriveRESTPage) async throws -> PaneMoveSource {
        guard permitsFileMoves, page.canOfferFileMove, page.connectionID == connectionID, let folder = page.trail.last else {
            throw KDriveRESTFailure.unavailable
        }
        try await verifyTextRoute(account: page.account, trail: page.trail)
        let listing = try await children(in: folder.id)
        guard !listing.has_more, let row = Self.uniqueRenameName(item.name, kind: .file, in: listing.data),
              row.id == item.id, row.revised_at == item.contentRevisedAt, row.size == item.byteCount else {
            throw KDriveRESTFailure.changed
        }
        let parent = try await paneMoveFolder(folder, owner: page.account.userID)
        guard let file = try await namespaceFileHead(id: item.id, name: Data(item.name.utf8), parent: folder.id, requiring: .move),
              file.creation.createdBy == page.account.userID else { throw KDriveRESTFailure.accessDenied }
        guard file.content.revisedAt == item.contentRevisedAt, file.content.byteCount == item.byteCount else {
            throw KDriveRESTFailure.changed
        }
        return .init(parent: parent, file: file)
    }

    func checkPaneMoveDestination(for name: String, in page: KDriveRESTPage) async throws
        -> (parent: KDriveRESTRenameFolderStamp, occupied: Bool) {
        guard permitsFileCopies, page.canOfferNewFiles, page.connectionID == connectionID, let folder = page.trail.last else {
            throw KDriveRESTFailure.unavailable
        }
        try await verifyTextRoute(account: page.account, trail: page.trail)
        let listing = try await children(in: folder.id)
        guard !listing.has_more else { throw KDriveRESTFailure.changed }
        let parent = try await paneMoveFolder(folder, owner: page.account.userID, requiringChildCreation: true)
        return (parent, listing.data.contains { Self.renameName($0.name, matches: name) })
    }

    private func paneMoveFolder(_ directory: KDriveRESTDirectory, owner: Int64, requiringChildCreation: Bool = false) async throws
        -> KDriveRESTRenameFolderStamp {
        let response: Reply<Entry> = try await get(itemPath(directory.id), query: [.init(name: "with", value: "capabilities")], limit: 64 << 10)
        let entry = response.data
        guard response.result == "success", directory.id > Self.rootID, entry.id == directory.id, entry.drive_id == driveID,
              entry.parent_id == directory.parentID, entry.type == .dir, entry.name.utf8.elementsEqual(directory.name.utf8),
              entry.visibility == directory.visibility, entry.isAvailable, entry.created_by == owner,
              let created = entry.created_at, created > 0, entry.capabilities?.can_read == true else { throw KDriveRESTFailure.changed }
        guard !requiringChildCreation || (entry.capabilities?.can_write == true && entry.capabilities?.can_create_file == true)
        else { throw KDriveRESTFailure.accessDenied }
        return .init(createdBy: owner, createdAt: created)
    }

    func makePaneMove(_ intent: KDriveRESTRenameIntent, from source: KDriveRESTPage, to target: KDriveRESTPage) throws -> URLRequest {
        try intent.validate()
        guard permitsFileMoves, source.connectionID == connectionID, target.canReceiveFileMove(from: source), intent.belongs(to: source),
              intent.storedTrail == source.trail.map(KDriveRESTTextFolder.init),
              let move = intent.move, move.destination == target.trail.map(KDriveRESTTextFolder.init),
              let targetID = move.destination.last?.id else { throw KDriveRESTFailure.changed }
        var request = try makeRequest(itemPath(intent.fileID) + "/move/\(targetID)", accept: "application/json")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(MoveBody())
        return request
    }

    func observePaneMove(_ intent: KDriveRESTRenameIntent, account: KDriveRESTAccount, receiving target: KDriveRESTClient) async throws
        -> (state: KDriveRESTRenameState, occupied: Bool) {
        guard let move = intent.move, intent.account == KDriveRESTTextRules.accountBinding(account),
              let original = intent.trail.last, let destination = move.trail.last else { throw KDriveRESTFailure.changed }
        try await verifyTextRoute(account: account, trail: intent.trail)
        try await target.verifyTextRoute(account: account, trail: move.trail)
        let before = try await children(in: original.id)
        let after = try await target.children(in: destination.id)
        guard !before.has_more, !after.has_more else { return (.different, false) }
        let occupied = after.data.contains { Self.renameName($0.name, matches: intent.newName) }
        let parent: Int64
        let reader: KDriveRESTClient
        let state: KDriveRESTRenameState
        let row: Entry
        if let selected = Self.uniqueRenameName(intent.oldName, kind: .file, in: before.data), selected.id == intent.fileID,
           !after.data.contains(where: { $0.id == intent.fileID }) {
            parent = original.id; reader = self; state = .originalFolder; row = selected
        } else if let selected = Self.uniqueRenameName(intent.newName, kind: .file, in: after.data), selected.id == intent.fileID,
                  !before.data.contains(where: { $0.id == intent.fileID || Self.renameName($0.name, matches: intent.oldName) }) {
            parent = destination.id; reader = target; state = .destinationFolder; row = selected
        } else { return (.different, occupied) }
        guard let revision = intent.revision, row.revised_at == revision.revisedAt, row.size == revision.byteCount,
              let file = try await reader.namespaceFileHead(id: intent.fileID, name: Data(intent.oldName.utf8), parent: parent),
              file.creation == move.file, file.content == revision,
              try await paneMoveFolder(original, owner: account.userID) == move.sourceParent,
              try await target.paneMoveFolder(destination, owner: account.userID) == move.destinationParent
        else { return (.different, occupied) }
        try await verify(intent.trail)
        try await target.verify(move.trail)
        return (state, occupied)
    }

    func checkRenameSource(_ item: KDriveRESTItem, to name: String?, in page: KDriveRESTPage) async throws -> RenameHead? {
        let kind: Entry.Kind = item.isFolder ? .dir : .file
        let (head, siblings, empty) = try await renameObservation(id: item.id, kind: kind, in: page, checkingEmptiness: item.isFolder)
        guard let row = Self.uniqueRenameName(item.name, kind: kind, in: siblings), row.id == item.id else {
            throw KDriveRESTRenameFailure.changed
        }
        if kind == .file {
            guard let revisedAt = item.contentRevisedAt, let size = item.byteCount, row.size == size, row.revised_at == revisedAt
            else { throw KDriveRESTRenameFailure.changed }
        }
        if let name, siblings.contains(where: { Self.renameName($0.name, matches: name) }) { return nil }
        guard let head, head.mayRename else {
            throw item.isFolder ? KDriveRESTRenameFailure.folderUnavailable : .unavailable
        }
        guard head.nameBytes == Data(item.name.utf8) else { throw KDriveRESTRenameFailure.changed }
        switch head.witness {
        case .file(let revision):
            guard revision.byteCount == item.byteCount, revision.revisedAt == item.contentRevisedAt
            else { throw KDriveRESTRenameFailure.changed }
        case .emptyFolder:
            guard empty else { throw KDriveRESTRenameFailure.folderNotEmpty }
        }
        return head
    }

    func observeRename(_ intent: KDriveRESTRenameIntent, in page: KDriveRESTPage, checkingEmptiness: Bool = false) async throws
        -> (state: KDriveRESTRenameState, nameOccupied: Bool, empty: Bool) {
        guard intent.belongs(to: page), intent.storedTrail == page.trail.map(KDriveRESTTextFolder.init) else {
            throw KDriveRESTRenameFailure.changed
        }
        let kind: Entry.Kind = intent.isFolder ? .dir : .file
        let (head, siblings, empty) = try await renameObservation(id: intent.fileID, kind: kind, in: page,
            checkingEmptiness: checkingEmptiness)
        let occupied = siblings.contains { Self.renameName($0.name, matches: intent.newName) }
        let previous = Self.uniqueRenameName(intent.oldName, kind: kind, in: siblings)
        let requested = Self.uniqueRenameName(intent.newName, kind: kind, in: siblings)
        let row: Entry
        let name: String
        let state: KDriveRESTRenameState
        if let previous, previous.id == intent.fileID {
            row = previous
            name = intent.oldName
            state = .originalName
        } else if !siblings.contains(where: { Self.renameName($0.name, matches: intent.oldName) }),
                  let requested, requested.id == intent.fileID {
            row = requested
            name = intent.newName
            state = .requestedName
        } else { return (.different, occupied, false) }
        guard let head, head.nameBytes == Data(name.utf8), head.witness == intent.witness else {
            return (.different, occupied, false)
        }
        if let revision = intent.revision, row.size != revision.byteCount || row.revised_at != revision.revisedAt {
            return (.different, occupied, false)
        }
        return (state, occupied, empty)
    }

    private static func renameName(_ first: String, matches second: String) -> Bool {
        KDriveRESTFileCopyIntent.comparisonName(first) == KDriveRESTFileCopyIntent.comparisonName(second)
    }

    private static func uniqueRenameName(_ name: String, kind: Entry.Kind, in siblings: [Entry]) -> Entry? {
        let hits = siblings.filter { renameName($0.name, matches: name) }
        guard hits.count == 1, let row = hits.first, row.name.utf8.elementsEqual(name.utf8), row.type == kind,
              row.visibility == "is_in_private_space", row.isAvailable else { return nil }
        return row
    }

    private func renameObservation(id: Int64, kind: Entry.Kind, in page: KDriveRESTPage, checkingEmptiness: Bool)
        async throws -> (RenameHead?, [Entry], empty: Bool) {
        guard page.connectionID == connectionID, page.canOfferFileDownload, let folder = page.trail.last else {
            throw KDriveRESTRenameFailure.changed
        }
        if kind == .dir, !KDriveRESTRenameIntent.acceptsEmptyFolderParent(page.trail) {
            throw KDriveRESTRenameFailure.folderUnavailable
        }
        try await verifyTextRoute(account: page.account, trail: page.trail)
        let head = try await renameHead(id: id, parent: folder.id, kind: kind)
        let listing = try await children(in: folder.id)
        guard !listing.has_more else { throw KDriveRESTRenameFailure.changed }
        var empty = kind == .file
        if kind == .dir, let head {
            guard case .emptyFolder(let stamp) = head.witness, stamp.createdBy == page.account.userID else {
                throw KDriveRESTRenameFailure.folderUnavailable
            }
            if checkingEmptiness {
                let childListing = try await children(in: id)
                guard !childListing.has_more || !childListing.data.isEmpty else {
                    throw KDriveRESTRenameFailure.folderUnavailable
                }
                empty = childListing.data.isEmpty
            }
            guard try await renameHead(id: id, parent: folder.id, kind: kind) == head else {
                throw KDriveRESTRenameFailure.changed
            }
        }
        try await verify(page.trail)
        return (head, listing.data, empty)
    }

    private func renameHead(id: Int64, parent: Int64, kind: Entry.Kind) async throws -> RenameHead? {
        let response: Reply<RenameEntry> = try await get(itemPath(id),
            query: [.init(name: "with", value: "capabilities,etag,lock,hash")], limit: 64 << 10)
        let observed = response.data.item
        let name = Data(observed.entry.name.utf8)
        guard response.result == "success", observed.matches(id: id, parent: parent, name: name, driveID: driveID, kind: kind),
              observed.entry.capabilities?.can_read == true else { return nil }
        let witness: KDriveRESTRenameWitness
        switch kind {
        case .file:
            guard let size = observed.entry.size, let time = observed.entry.revised_at, let hash = response.data.hash,
                  let etag = observed.etag, KDriveRESTTextRules.validator(etag) else { return nil }
            let revision = KDriveRESTRenameRevision(byteCount: size, revisedAt: time, hash: hash)
            guard revision.isValid else { return nil }
            witness = .file(revision)
        case .dir:
            guard let createdAt = observed.entry.created_at, let createdBy = observed.entry.created_by else { return nil }
            if let etag = observed.etag {
                guard (1...255).contains(etag.utf8.count),
                      !etag.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            }
            let stamp = KDriveRESTRenameFolderStamp(createdBy: createdBy, createdAt: createdAt)
            guard stamp.isValid else { return nil }
            witness = .emptyFolder(stamp)
        }
        return .init(nameBytes: name, witness: witness, etag: observed.etag,
                     mayRename: observed.entry.capabilities?.can_rename == true)
    }

    func makeRename(_ intent: KDriveRESTRenameIntent, in page: KDriveRESTPage) throws -> URLRequest {
        try intent.validate()
        guard intent.move == nil, intent.isFolder ? page.canOfferEmptyFolderRename : page.canOfferFileRename,
              page.connectionID == connectionID, intent.belongs(to: page),
              intent.storedTrail == page.trail.map(KDriveRESTTextFolder.init) else { throw KDriveRESTRenameFailure.changed }
        var request = try makeRequest("/2/drive/\(driveID)/files/\(intent.fileID)/rename", accept: "application/json")
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(RenameBody(name: intent.newName))
        return request
    }

    func submitNamespaceMutation(_ request: URLRequest) async throws -> RenameSubmission {
        let reply = try await perform(request, reading: [200, 409], limit: 16 << 10)
        if reply.status == 200,
           let accepted = try? JSONDecoder().decode(Reply<RenameAcknowledgement>.self, from: reply.body),
           accepted.result == "success", accepted.data.isValid { return .accepted }
        if reply.status == 409, let refusal = try? JSONDecoder().decode(UploadError.self, from: reply.body),
           refusal.result == "error", refusal.error.code == "conflict_error" { return .conflict }
        return .unconfirmed
    }
}
