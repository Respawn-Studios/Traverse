import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public struct DropboxFileLock: Sendable, CustomReflectable {
    public let heldByYou: Bool?
    public let holder: String?
    public let createdAt: Date?
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct DropboxFileSharingStatus: Sendable, Equatable {
    public enum SharedFolder: Sendable, Equatable { case shared, readOnly }
    public let sharedFolder: SharedFolder?
    public let hasDirectMembers: Bool?
}

@_spi(ApplicationOwnership)
public enum DropboxChecksumComparison: Sendable, Equatable {
    case matches, differentSize, differentChecksum

    static let maximumBytes = 16 << 20

    static func localWork<Value: Sendable>(_ read: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await ResidentChecksumRead.run(changed: DropboxFailure.localChecksumChanged,
            unavailable: .localChecksumUnavailable, read)
    }
}

@_spi(ApplicationOwnership)
public struct DropboxItem: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let name: String
    public let folder: DropboxFolderLocation?
    public let byteCount: Int64?
    public let modifiedAt: Date?
    public let containingPath: String?
    public var fileLock: DropboxFileLock? { entry.fileLock }
    public var sharedFolder: DropboxFileSharingStatus.SharedFolder? { entry.sharedFolder }
    let entry: DropboxEntry
    private let connectionID: UUID?
    public var isFolder: Bool { entry.isFolder }
    public var canDownload: Bool { containingPath == nil && entry.canReadFile(upTo: DropboxSession.maximumDownloadBytes) }
    public var requiresDownloadStaging: Bool {
        containingPath == nil && entry.canReadFile(upTo: DropboxSession.stagedDownloadSizes.upperBound)
            && byteCount.map { DropboxSession.stagedDownloadSizes.contains(Int($0)) } == true
    }
    public var canReadText: Bool { containingPath == nil && entry.canReadFile(upTo: DropboxSession.maximumTextBytes) }
    public var canReadDraftText: Bool { containingPath == nil && entry.canReadFile(upTo: DropboxSession.maximumDraftTextBytes) }
    public var canPreviewImage: Bool { canDownload && CloudRasterSnapshot.supports(name, byteCount: byteCount) }
    public var canBrowseVersions: Bool { containingPath == nil && entry.canReadFile(upTo: .max) }
    public var canRename: Bool { containingPath == nil && (entry.hasWritableFileShape || entry.hasWritableFolderShape) }
    public var canDuplicate: Bool { containingPath == nil && entry.canDuplicateData }
    public var canCopyToOneDrive: Bool {
        containingPath == nil && entry.canReadFile(upTo: OneDriveUploadSelection.maximumBytes) && (byteCount ?? 0) > 0
    }
    public var canCopyToNextcloud: Bool {
        containingPath == nil && !entry.hasSharingOrLock
            && entry.canReadFile(upTo: NextcloudUploadSource.maximumBytes) && (byteCount ?? 0) > 0
    }
    public func matchesOriginalForComparison(_ original: Self) -> Bool {
        connectionID != nil && connectionID == original.connectionID && entry.id == original.entry.id
            && name.utf8.elementsEqual(original.name.utf8) && canReadDraftText && original.canReadDraftText
    }
    public func matchesRenamedItem(from original: Self) -> Bool {
        guard connectionID != nil, connectionID == original.connectionID, entry.id == original.entry.id,
              isFolder == original.isFolder, canRename, original.canRename,
              entry.parent.utf8.elementsEqual(original.entry.parent.utf8) else { return false }
        return isFolder || entry.byteCount == original.entry.byteCount && entry.contentHash == original.entry.contentHash
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    init(_ metadata: DropboxEntry, beneath parent: DropboxFolderLocation) {
        id = UUID()
        name = metadata.name
        byteCount = metadata.byteCount
        modifiedAt = metadata.modifiedAt
        entry = metadata
        connectionID = parent.connectionID
        containingPath = nil
        folder = metadata.isFolder
            ? .init(connectionID: parent.connectionID, segments: parent.segments + [metadata.segment]) : nil
    }

    init(searchMatch metadata: DropboxEntry, access: DropboxAccess) {
        id = UUID()
        name = metadata.name
        byteCount = metadata.byteCount
        modifiedAt = metadata.modifiedAt
        entry = metadata
        connectionID = nil
        folder = nil
        containingPath = metadata.parent.isEmpty ? (access == .personalDropbox ? "Dropbox" : "App Folder") : metadata.parent
    }
}

/// One exact, displayed Dropbox revision and its receiving-provider admission.
@_spi(ApplicationOwnership)
public struct DropboxCopySource: Sendable, CustomReflectable {
    fileprivate let session: DropboxSession
    fileprivate let page: DropboxPage
    fileprivate let item: DropboxItem
    let byteCount: Int
    let requiresUnshared: Bool

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    func read() async throws -> Data { try await session.readCopySource(self) }
    func revalidate() async throws { try await session.revalidateCopySource(self) }
}

@_spi(ApplicationOwnership)
public struct DropboxReconnectIdentity: Equatable, Sendable, CustomReflectable {
    let account: Data
    public let access: DropboxAccess
    init(account: Data, access: DropboxAccess = .appFolder) {
        self.account = account
        self.access = access
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct DropboxPage: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let path: [DropboxFolderLocation]
    public let items: [DropboxItem]
    public let isIncomplete: Bool
    public let reconnectIdentity: DropboxReconnectIdentity
    public let accountDisplayName: String?
    public fileprivate(set) var connectionNickname: String? = nil
    public fileprivate(set) var savedShortcut: DropboxSavedConnection.SavedShortcut? = nil
    let allowsNewItems: Bool
    fileprivate var allowsPersonalFolderCreation = false
    fileprivate var personalFileAccess: DropboxPersonalFileAccess = .disabled
    fileprivate var allowsPersonalTextUpdates = false
    fileprivate var personalTextParent: DropboxPublicationFolder? = nil
    let nestedUploadFolder: DropboxPublicationFolder?
    var textUpdateParent: DropboxPublicationFolder? { allowsPersonalTextUpdates ? personalTextParent : nestedUploadFolder }
    public var folder: DropboxFolderLocation { path[path.count - 1] }
    public var canOpenCurrentFolderInNewTab: Bool { folder.nameSearch == nil }
    public var canCreateItems: Bool { allowsNewItems && folder.isRoot && !isIncomplete }
    public var canCreateFolders: Bool { canCreateItems || allowsPersonalFolderCreation && folder.isRoot && !isIncomplete }
    public var canCreateFiles: Bool { canCreateItems || allowsNewItems && !isIncomplete && nestedUploadFolder != nil }
    public var allowsGoogleDriveFileCopy: Bool { canCreateFiles || canAddPersonalFiles }
    public var canSaveOriginalText: Bool {
        canCreateFiles || allowsPersonalTextUpdates && !isIncomplete && folder.nameSearch == nil
            && (folder.isRoot || personalTextParent != nil)
    }
    public var canAddPersonalFiles: Bool {
        !isIncomplete && folder.nameSearch == nil && personalFileAccess.allowsNewFiles(inRoot: folder.isRoot)
            && (folder.isRoot || nestedUploadFolder != nil)
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    static func nameSearchResult(path: [DropboxFolderLocation], items: [DropboxItem], isIncomplete: Bool,
        reconnectIdentity: DropboxReconnectIdentity, accountDisplayName: String?) -> Self {
        .init(id: UUID(), path: path, items: items, isIncomplete: isIncomplete, reconnectIdentity: reconnectIdentity,
            accountDisplayName: accountDisplayName, allowsNewItems: false, nestedUploadFolder: nil)
    }

    public func canDownloadFolder(_ item: DropboxItem) -> Bool { folderDownloadSource(item) != nil }

    public func canCompareChecksum(_ item: DropboxItem) -> Bool {
        folder.nameSearch == nil && items.contains { $0.id == item.id && !$0.isFolder
            && $0.entry.canReadFile(upTo: DropboxChecksumComparison.maximumBytes) }
    }

    public func canDuplicateFolder(_ item: DropboxItem) -> Bool { canCreateItems && canDownloadFolder(item) }

    public func canRestoreEarlierTextVersion(_ item: DropboxItem) -> Bool {
        canCreateFiles && folder.nameSearch == nil && items.contains {
            $0.id == item.id && $0.canReadText && DropboxFileVersion($0.entry, in: nestedUploadFolder) != nil
        }
    }

    public func canRestoreEarlierVersion(_ item: DropboxItem) -> Bool {
        guard canSaveOriginalText, folder.nameSearch == nil else { return false }
        let limit = reconnectIdentity.access == .personalDropbox ? DropboxSession.maximumTextBytes : DropboxSession.maximumVersionRestoreBytes
        return items.contains {
            $0.id == item.id && $0.entry.canReadFile(upTo: limit)
                && DropboxFileVersion($0.entry, in: textUpdateParent) != nil
        }
    }

    public func canRestoreEarlierVersion(_ version: DropboxPriorVersion) -> Bool {
        reconnectIdentity.access == .personalDropbox ? version.canReadText : version.canRestore
    }

    public func canOpenFolderInNewTab(_ item: DropboxItem) -> Bool { folderTabSource(item) != nil }

    public func canUploadIntoFolder(_ item: DropboxItem) -> Bool { folderUploadTarget(item) != nil }

    fileprivate func folderUploadTarget(_ item: DropboxItem) -> DropboxFolderLocation? {
        guard canCreateFiles || canAddPersonalFiles && personalFileAccess == .personalFolders,
              !isIncomplete, let row = items.first(where: { $0.id == item.id }),
              DropboxPublicationFolder(row.entry) != nil else { return nil }
        return folderTabSource(row)
    }

    public func canMoveFile(_ item: DropboxItem, to target: Self) -> Bool {
        permitsMove(to: target)
            && items.contains { $0.id == item.id && DropboxFileVersion($0.entry, in: nestedUploadFolder) != nil }
    }

    public func canMoveEmptyFolder(_ item: DropboxItem, to target: Self) -> Bool {
        guard permitsMove(to: target), let folder = folderMoveSource(item) else { return false }
        return target.nestedUploadFolder?.belongs(in: folder) != true
    }

    fileprivate func folderMoveSource(_ item: DropboxItem) -> DropboxPublicationFolder? {
        guard let row = items.first(where: { $0.id == item.id }), folderTabSource(row) != nil
        else { return nil }
        return DropboxPublicationFolder(row.entry)
    }

    private func permitsMove(to target: Self) -> Bool {
        canCreateFiles && target.canCreateFiles && folder.nameSearch == nil && target.folder.nameSearch == nil
            && reconnectIdentity == target.reconnectIdentity && folder.connectionID != target.folder.connectionID
            && nestedUploadFolder?.id != target.nestedUploadFolder?.id
            && !DropboxPublicationIntent.matchesName(nestedUploadFolder?.wirePath ?? "", target.nestedUploadFolder?.wirePath ?? "")
    }

    fileprivate func newTabFolder(for item: DropboxItem?) -> DropboxFolderLocation? {
        if let item { return folderTabSource(item) }
        return canOpenCurrentFolderInNewTab ? folder : nil
    }

    fileprivate func folderTabSource(_ item: DropboxItem) -> DropboxFolderLocation? {
        guard folder.nameSearch == nil, let child = items.first(where: { $0.id == item.id })?.folder,
              child.connectionID == folder.connectionID, child.segments.count == folder.segments.count + 1,
              child.segments.dropLast().elementsEqual(folder.segments) else { return nil }
        return child
    }

    func folderDownloadSource(_ item: DropboxItem) -> DropboxFolderLocation? {
        guard folder.nameSearch == nil, !isIncomplete,
              let row = items.first(where: { $0.id == item.id }), !row.entry.hasSharingOrLock,
              let child = row.folder, child.connectionID == folder.connectionID,
              child.segments.count == folder.segments.count + 1,
              child.segments.dropLast().elementsEqual(folder.segments),
              DownloadTreeManifest.localName(Data(row.name.utf8)) != nil else { return nil }
        return child
    }
}

@_spi(ApplicationOwnership)
public struct DropboxFolderTab: Sendable, CustomReflectable {
    public let session: DropboxSession
    public let page: DropboxPage
    fileprivate let origin: UUID
    fileprivate let selection: UUID?
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public func matches(_ item: DropboxItem?, from displayed: DropboxPage) -> Bool {
        guard origin == displayed.id, selection == item?.id, let folder = displayed.newTabFolder(for: item) else { return false }
        return page.reconnectIdentity == displayed.reconnectIdentity && page.folder.connectionID != folder.connectionID
            && page.folder.segments == folder.segments && page.folder.nameSearch == nil
            && page.allowsNewItems == displayed.allowsNewItems
            && page.allowsPersonalFolderCreation == displayed.allowsPersonalFolderCreation
            && page.personalFileAccess == displayed.personalFileAccess
            && page.allowsPersonalTextUpdates == displayed.allowsPersonalTextUpdates
    }
}

@_spi(ApplicationOwnership)
public enum DropboxStorageStatus: Equatable, Sendable {
    case personal(used: UInt64, allocated: UInt64)
    case team(used: UInt64, allocated: UInt64)
}

@_spi(ApplicationOwnership)
public actor DropboxSession {
    public static let maximumDownloadBytes = CloudDownloadProducer.maximumBufferedBytes
    static let stagedDownloadSizes = (maximumDownloadBytes + 1)...(64 << 20)
    public static let maximumTextBytes = 64 << 10
    public static let maximumDraftTextBytes = 256 << 10
    public static let maximumVersionRestoreBytes = 4 << 20

    public static func acceptsNewName(_ name: String, kind _: DropboxNewItemKind) -> Bool {
        DropboxPublicationIntent.validName(name)
    }

    public static func acceptsRename(_ name: String, from previousName: String) -> Bool {
        DropboxPublicationIntent.validName(name) && !DropboxPublicationIntent.matchesName(name, previousName)
    }
    private struct Connection: Sendable {
        let root: DropboxFolderLocation
        let client: DropboxClient
        let savedGrant: DropboxSavedGrant?
    }

    private let http: DropboxHTTP
    private var slot = ProviderSessionSlot()
    private var connection: Connection?
    private var page: DropboxPage?
    private var tokenCoordinator: CloudOAuthTokenCoordinator?
    private var automaticRefreshEnabled = true

    public func setAutomaticRefreshEnabled(_ enabled: Bool) {
        automaticRefreshEnabled = enabled
    }

    public init() { http = .native() }
    init(http: DropboxHTTP) { self.http = http }
    private init(http: DropboxHTTP, client: DropboxClient, page: DropboxPage) {
        self.http = http
        let root = DropboxFolderLocation(connectionID: page.folder.connectionID, segments: [])
        connection = Connection(root: root, client: client, savedGrant: nil)
        self.page = page
    }

    #if DEBUG
    @_spi(Qualification)
    public init(generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data, String?)) {
        http = .init { request, limit in
            let (status, bytes, metadata) = try await generatedRequest(request, limit)
            return .init(status: status, body: bytes, fileMetadata: metadata)
        }
    }
    #endif

    public func connect(_ consent: DropboxConsent, callback: URL, matching expected: DropboxReconnectIdentity? = nil,
                        nickname: String? = nil) async throws -> DropboxPage {
        guard expected.map({ $0.access == consent.access }) != false else { throw DropboxFailure.reconnectAccountChanged }
        let request = try consent.tokenRequest(for: callback)
        let name = ConnectionNickname.normalized(nickname)
        return try await connect { [http] root in
            let (client, authorized) = try await DropboxClient.authorize(request, consent: consent, http: http)
            guard expected.map({ $0.account == client.account }) != false else { throw DropboxFailure.reconnectAccountChanged }
            var page = try await client.list(root)
            var grant = authorized
            grant?.nickname = name
            page.connectionNickname = name
            return (client, page, grant, grant)
        }
    }

    public func connectSaved(from vault: DropboxSavedConnection, matching expected: DropboxReconnectIdentity? = nil,
                             shortcut: DropboxSavedConnection.SavedShortcut? = nil, nickname: String? = nil) async throws -> DropboxPage {
        let name = ConnectionNickname.normalized(nickname)
        return try await connect { [http] root in
            let saved = try await vault.load(matching: shortcut)
            guard expected.map({ $0.account == saved.grant.account && $0.access == saved.grant.access }) != false
            else { throw DropboxFailure.reconnectAccountChanged }
            let client = try await DropboxClient.reconnect(saved.grant, http: http)
            var page = try await client.list(root)
            page.connectionNickname = name ?? saved.grant.nickname
            if let nickname = page.connectionNickname,
               nickname != saved.grant.nickname || (shortcut != nil && nickname != shortcut?.nickname) {
                page.savedShortcut = try await vault.updateNickname(saved, to: nickname)
            } else {
                try await vault.requireCurrent(saved)
                page.savedShortcut = saved.shortcut
            }
            return (client, page, nil, saved.grant)
        }
    }

    @discardableResult public func rememberSignIn(in vault: DropboxSavedConnection, addingConnection: Bool = false) async throws -> DropboxSavedConnection.SavedShortcut {
        guard let grant = connection?.savedGrant else { throw DropboxFailure.savedConnectionUnavailable }
        return try await run { try await vault.remember(grant, addingConnection: addingConnection) }
    }

    private func connect(opening session: @escaping @Sendable (DropboxFolderLocation) async throws
        -> (DropboxClient, DropboxPage, DropboxSavedGrant?, DropboxSavedGrant?))
        async throws -> DropboxPage {
        guard connection == nil else { throw DropboxFailure.changed }
        let root = DropboxFolderLocation(connectionID: UUID(), segments: [])
        let (connected, first, refreshGrant) = try await run {
            let (client, page, unsavedGrant, refreshGrant) = try await session(root)
            return (Connection(root: root, client: client, savedGrant: unsavedGrant), page, refreshGrant)
        }
        connection = connected
        if let refreshGrant {
            tokenCoordinator = makeTokenCoordinator(client: connected.client, grant: refreshGrant)
        }
        page = first
        return first
    }

    public func list(_ folder: DropboxFolderLocation) async throws -> DropboxPage {
        try await ensureFreshConnection()
        guard let connection, connection.root.connectionID == folder.connectionID else { throw DropboxFailure.changed }
        let result = try await run {
            if let query = folder.nameSearch {
                let parent = DropboxFolderLocation(connectionID: folder.connectionID, segments: folder.segments)
                return try await connection.client.findNames(query, in: parent)
            }
            return try await connection.client.list(folder)
        }
        page = result
        return result
    }

    private func makeTokenCoordinator(client: DropboxClient, grant: DropboxSavedGrant) -> CloudOAuthTokenCoordinator {
        let http = self.http
        return CloudOAuthTokenCoordinator(
            initial: client.oauthAccessToken(refreshToken: grant.refreshToken),
            expiredError: DropboxFailure.disconnected,
            refresh: { _ in
                try await DropboxClient.refreshAccessToken(grant, http: http)
            }
        )
    }

    func ensureFreshConnection(forcingRefresh: Bool = false) async throws {
        guard automaticRefreshEnabled, let coordinator = tokenCoordinator, let active = connection else { return }
        let expectedGeneration = slot.generation
        let fresh = try await coordinator.validToken(forcingRefresh: forcingRefresh)
        guard slot.generation == expectedGeneration, let current = connection,
              current.root.connectionID == active.root.connectionID else { return }
        let updatedClient = current.client.updatingToken(fresh.accessToken, expires: fresh.expiresAt)
        connection = Connection(root: current.root, client: updatedClient, savedGrant: current.savedGrant)
    }

    public func openFolder(_ item: DropboxItem, from expected: DropboxPage) async throws -> DropboxPage {
        guard let page, page.id == expected.id, let folder = page.items.first(where: { $0.id == item.id })?.folder else {
            throw DropboxFailure.changed
        }
        return try await list(folder)
    }

    public func openFolderInNewTab(_ item: DropboxItem?, in expected: DropboxPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> DropboxFolderTab {
        let (client, displayed) = try checkedPage(expected)
        guard let folder = displayed.newTabFolder(for: item) else { throw DropboxFailure.changed }
        let next = DropboxFolderLocation(connectionID: UUID(), segments: folder.segments)
        let opened = try await run {
            guard await current() else { throw DropboxFailure.changed }
            let contents = try await client.list(next)
            guard await current() else { throw DropboxFailure.changed }
            return contents
        }
        _ = try checkedPage(expected)
        let fork = DropboxSession(http: http, client: client, page: opened)
        return .init(session: fork, page: opened, origin: displayed.id, selection: item?.id)
    }

    public static func acceptsNameSearch(_ text: String) -> Bool { DropboxClient.nameQuery(text) != nil }

    public func findNames(_ text: String, in expected: DropboxPage) async throws -> DropboxPage {
        let (client, displayed) = try checkedPage(expected)
        guard displayed.folder.nameSearch == nil, let query = DropboxClient.nameQuery(text) else { throw DropboxFailure.changed }
        let result = try await run { try await client.findNames(query, in: displayed.folder) }
        _ = try checkedPage(expected)
        page = result
        return result
    }

    public func openContainingFolder(_ item: DropboxItem, in expected: DropboxPage,
                                     confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> (page: DropboxPage, selectedID: UUID) {
        let (client, displayed) = try checkedPage(expected)
        guard displayed.folder.nameSearch != nil, let original = displayed.path.dropLast().last,
              let match = displayed.items.first(where: { $0.id == item.id && $0.containingPath != nil }) else {
            throw DropboxFailure.changed
        }
        let result = try await run { try await client.openContainingFolder(for: match.entry, beneath: original) }
        guard await current() else { throw DropboxFailure.changed }
        _ = try checkedPage(expected)
        page = result.page
        return result
    }

    public func checkAccountStorage(in expected: DropboxPage) async throws -> DropboxStorageStatus {
        guard let connection, connection.root.connectionID == expected.folder.connectionID,
              page?.id == expected.id else { throw DropboxFailure.changed }
        let result = try await run { try await connection.client.checkAccountStorage() }
        guard page?.id == expected.id else { throw DropboxFailure.changed }
        return result
    }

    public func readText(_ item: DropboxItem, in expected: DropboxPage) async throws -> TextDocumentValue {
        try await readText(item, in: expected, upTo: Self.maximumTextBytes)
    }

    public func readPreviewBytes(_ item: DropboxItem, in expected: DropboxPage) async throws -> Data {
        let (connection, row) = try checkedFile(item, in: expected)
        guard item.canDownload else { throw DropboxFailure.unsupportedFile }
        return try await run {
            try await connection.client.read(row, in: expected.folder, upTo: CloudDownloadProducer.maximumBufferedBytes)
        }
    }

    public func readTextForDraftComparison(_ item: DropboxItem, in expected: DropboxPage) async throws -> TextDocumentValue {
        try await readText(item, in: expected, upTo: Self.maximumDraftTextBytes)
    }

    private func readText(_ item: DropboxItem, in expected: DropboxPage, upTo limit: Int) async throws -> TextDocumentValue {
        let (connection, row) = try checkedFile(item, in: expected)
        let bytes = try await run { try await connection.client.read(row, in: expected.folder, upTo: limit) }
        _ = try checkedFile(item, in: expected)
        do { return try TextDocumentValue.original(bytes) }
        catch { throw DropboxFailure.unsupportedText }
    }

    public func validateTextSelection(_ item: DropboxItem, in expected: DropboxPage) async throws {
        let (connection, file) = try checkedFile(item, in: expected)
        guard file.canReadFile(upTo: Self.maximumTextBytes) else { throw DropboxFailure.unsupportedFile }
        try await run { try await connection.client.recheckFile(file, in: expected.folder) }
        _ = try checkedFile(item, in: expected)
    }

    public func readImage(_ item: DropboxItem, in expected: DropboxPage) async throws -> CloudRasterSnapshot {
        let (connection, row) = try checkedFile(item, in: expected)
        guard item.canPreviewImage else { throw ArchiveImagePreviewFailure.invalidImage }
        let snapshot = try await run {
            let bytes = try await connection.client.read(row, in: expected.folder, upTo: CloudRasterSnapshot.maximumBytes)
            return try await CloudRasterSnapshot.decode(bytes, named: item.name)
        }
        _ = try checkedFile(item, in: expected)
        return snapshot
    }

    public func versionHistory(for item: DropboxItem, in expected: DropboxPage) async throws -> DropboxRevisionHistory {
        let (connection, file) = try checkedFile(item, in: expected)
        let result = try await run {
            try await connection.client.priorVersions(of: file, in: expected.folder)
        }
        _ = try checkedFile(item, in: expected)
        return .init(item: item, pageID: expected.id, versions: result.versions, isIncomplete: result.isIncomplete)
    }

    public func checkFileSharing(_ item: DropboxItem, in expected: DropboxPage) async throws -> DropboxFileSharingStatus {
        let (connection, file) = try checkedFile(item, in: expected)
        guard file.canReadFile(upTo: .max) else { throw DropboxFailure.unsupportedFile }
        let report = try await run {
            let client = connection.client
            try await client.validate(expected.folder)
            guard let checked = try await client.observed(file.id, checkingExplicitMembers: true),
                  file.matchesFileVersion(checked) else { throw DropboxFailure.changed }
            try await client.validate(expected.folder)
            return DropboxFileSharingStatus(sharedFolder: checked.sharedFolder, hasDirectMembers: checked.hasExplicitSharedMembers)
        }
        _ = try checkedFile(item, in: expected)
        return report
    }

    public func deletedEntries(in expected: DropboxPage) async throws -> DropboxDeletedEntries {
        let (client, displayed) = try checkedDeletedEntriesPage(expected)
        let result = try await run { try await client.deletedEntries(in: displayed.folder, pageID: displayed.id) }
        _ = try checkedDeletedEntriesPage(expected)
        return result
    }

    public func inspectDeletedEntry(_ id: UUID, from report: DropboxDeletedEntries, in expected: DropboxPage)
        async throws -> DropboxDeletedVersion {
        let (client, displayed) = try checkedDeletedEntriesPage(expected)
        guard report.pageID == displayed.id, let item = report.items.first(where: { $0.id == id }) else { throw DropboxFailure.changed }
        let result = try await run { try await client.inspectDeletedFile(item, in: displayed.folder, pageID: displayed.id) }
        _ = try checkedDeletedEntriesPage(expected)
        return result
    }

    public func prepareDeletedVersionDownload(_ version: DropboxDeletedVersion, in expected: DropboxPage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        let (client, displayed) = try checkedDeletedEntriesPage(expected)
        guard version.pageID == displayed.id else { throw DropboxFailure.changed }
        return try await prepareCheckedDownload(to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            observing: nil, confirming: current, checkingPage: { _ = try checkedDeletedEntriesPage(expected) }) {
                try await client.requireSameDeletion(version, in: displayed.folder, confirming: current)
                let data = try await client.readVersionBytes(version.revision, upTo: Self.maximumDownloadBytes)
                try await client.requireSameDeletion(version, in: displayed.folder, confirming: current)
                return .init(body: data, access: access)
            }
    }

    public func compareChecksum(_ item: DropboxItem, in expected: DropboxPage, to localURL: URL,
                                excluding cloudRoots: [URL], retaining access: any Sendable) async throws -> DropboxChecksumComparison {
        let (connection, file) = try checkedFile(item, in: expected)
        let (_, displayed) = try checkedPage(expected)
        guard displayed.canCompareChecksum(item), let size = file.byteCount, let hash = file.contentHash else {
            throw DropboxFailure.unsupportedFile
        }
        let comparison: DropboxChecksumComparison = try await run {
            defer { withExtendedLifetime(access) {} }
            let check: @Sendable () throws -> Void = { try Task.checkCancellation() }
            let local = try await DropboxChecksumComparison.localWork {
                try ResidentLocalFileSource.observe(localURL, maximumBytes: DropboxChecksumComparison.maximumBytes,
                    excluding: cloudRoots, check: check)
            }
            try await connection.client.recheckFile(file, in: displayed.folder)
            let result: DropboxChecksumComparison = try await DropboxChecksumComparison.localWork {
                try local.withRegularFile(requiresUnquarantinedSource: false, check: check) { fd in
                    guard local.byteCount == size else { return .differentSize }
                    let bytes = try boundedRegularFileBytes(fd, maximumBytes: local.byteCount, checkCancellation: check)
                    return try DropboxContentHash.compute(bytes) == hash ? .matches : .differentChecksum
                }
            }
            try await connection.client.recheckFile(file, in: displayed.folder)
            try await DropboxChecksumComparison.localWork {
                try local.withRegularFile(requiresUnquarantinedSource: false, check: check) { _ in }
            }
            return result
        }
        _ = try checkedFile(item, in: expected)
        return comparison
    }

    public func readTextVersion(_ id: UUID, from history: DropboxRevisionHistory, in expected: DropboxPage)
        async throws -> TextDocumentValue {
        try await readVersions(id, from: history, in: expected, includingCurrent: false).saved
    }

    public func compareTextVersion(_ id: UUID, from history: DropboxRevisionHistory, in expected: DropboxPage)
        async throws -> TextComparisonDocuments {
        let pair = try await readVersions(id, from: history, in: expected, includingCurrent: true)
        guard let current = pair.current else { throw DropboxFailure.unsupportedText }
        return .init(left: pair.saved, right: current)
    }

    public func restoreEarlierTextVersion(_ id: UUID, from versions: DropboxRevisionHistory, in expected: DropboxPage,
        history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> DropboxTextUpdateOutcome {
        let (connection, file) = try checkedFile(versions.item, in: expected)
        let (_, displayed) = try checkedPage(expected)
        guard displayed.canRestoreEarlierTextVersion(versions.item), connection.client.allowsNewItems,
              let original = DropboxFileVersion(file, in: displayed.nestedUploadFolder)
        else { throw DropboxFailure.newItemsUnavailable }
        let origin = DropboxTextEditOrigin(folder: displayed.folder, account: connection.client.account, original: original)
        guard await current() else { throw DropboxFailure.changed }
        let pair = try await readVersions(id, from: versions, in: displayed, includingCurrent: true)
        guard await current() else { throw DropboxFailure.changed }
        // WriteMode.update is conditional on this exact file ID and revision.
        // Restoring through a name-based request would have a different conflict contract.
        return try await saveTextChanges(pair.saved, to: origin, in: displayed, history: history, confirming: current)
    }

    public func restoreEarlierVersion(_ id: UUID, from versions: DropboxRevisionHistory, in expected: DropboxPage,
        history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> DropboxVersionRestoreOutcome {
        let (connection, file) = try checkedFile(versions.item, in: expected)
        let (_, displayed) = try checkedPage(expected)
        let client = connection.client
        guard displayed.canRestoreEarlierVersion(versions.item), client.allowsTextUpdates,
              let original = DropboxFileVersion(file, in: displayed.textUpdateParent) else {
            throw DropboxFailure.newItemsUnavailable
        }
        guard versions.pageID == displayed.id,
              let selected = versions.versions.first(where: { $0.id == id && displayed.canRestoreEarlierVersion($0) }),
              let revision = selected.entry.revision, revision != original.revision, await current()
        else { throw DropboxFailure.changed }
        let folder = displayed.folder
        let bytes: Data
        if client.access == .personalDropbox {
            let pair = try await readVersions(id, from: versions, in: displayed, includingCurrent: true)
            guard pair.saved.format.encoding == .utf8, pair.current?.format.encoding == .utf8 else {
                throw DropboxFailure.unsupportedText
            }
            bytes = pair.saved.encoded
        } else {
            bytes = try await run {
                try await client.recheckPriorVersion(selected, of: file, in: folder)
                guard await current() else { throw DropboxFailure.changed }
                let data = try await client.readVersionBytes(selected.entry, upTo: Self.maximumVersionRestoreBytes)
                try await client.recheckPriorVersion(selected, of: file, in: folder)
                return data
            }
        }
        _ = try checkedFile(versions.item, in: expected)
        guard await current() else { throw DropboxFailure.changed }
        let origin = DropboxTextEditOrigin(folder: folder, account: client.account, original: original)
        let outcome = try await updateContents(bytes, to: origin, in: displayed, history: history,
            earlierRevision: revision, confirming: current, recheckingEarlier: {
                try await client.recheckPriorVersion(selected, of: file, in: folder)
            })
        switch outcome {
        case .unchanged: return .unchanged
        case .saved(_, let retained): return .restored(localRecordRetained: retained)
        case .conflict: return .conflict
        case .needsReview: return .needsReview
        case .stoppedWithLocalRecord: return .stoppedWithLocalRecord
        }
    }

    public func prepareVersionDownload(_ id: UUID, from history: DropboxRevisionHistory, in expected: DropboxPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard history.pageID == expected.id, let version = history.versions.first(where: { $0.id == id && $0.canDownload })
        else { throw DropboxFailure.changed }
        return try await prepareSelectedDownload(history.item, earlier: version, in: expected, to: destination,
            using: operations, chosenCloudRoots: chosenCloudRoots, retaining: access, observing: nil,
            stagingIn: stateDirectory, receivedBytes: receivedBytes, confirming: current)
    }

    private struct ReadVersions: Sendable {
        let saved: TextDocumentValue
        let current: TextDocumentValue?
    }

    private func readVersions(_ id: UUID, from history: DropboxRevisionHistory, in expected: DropboxPage,
                              includingCurrent: Bool) async throws -> ReadVersions {
        let (connection, file) = try checkedFile(history.item, in: expected)
        guard history.pageID == expected.id, let version = history.versions.first(where: { $0.id == id }),
              version.canReadText, !includingCurrent || file.canReadFile(upTo: Self.maximumTextBytes)
        else { throw DropboxFailure.changed }
        let result = try await run { [client = connection.client] in
            try await client.recheckPriorVersion(version, of: file, in: expected.folder)
            let saved = try await client.readVersionBytes(version.entry, upTo: Self.maximumTextBytes)
            let current = if includingCurrent { try await client.read(file, in: expected.folder, upTo: Self.maximumTextBytes) }
                else { nil as Data? }
            try await client.recheckPriorVersion(version, of: file, in: expected.folder)
            do {
                return try ReadVersions(saved: TextDocumentValue.original(saved), current: current.map(TextDocumentValue.original))
            } catch { throw DropboxFailure.unsupportedText }
        }
        _ = try checkedFile(history.item, in: expected)
        return result
    }

    public func readTextForLocalDraft(_ item: DropboxItem, in expected: DropboxPage) async throws -> DropboxTextDraftSnapshot {
        let (connection, row) = try checkedFile(item, in: expected)
        let target = expected.textUpdateParent
        let ancestry = connection.client.access == .personalDropbox ? DropboxPersonalTextAncestry(expected.folder) : nil
        let possibleOriginal = expected.canSaveOriginalText && connection.client.allowsTextUpdates ? DropboxFileVersion(row, in: target) : nil
        let result: DropboxTextDraftSnapshot = try await run {
            let contents = try await connection.client.read(row, in: expected.folder, upTo: Self.maximumDraftTextBytes)
            let value: TextDocumentValue
            do { value = try TextDocumentValue.original(contents) }
            catch { throw DropboxFailure.unsupportedText }
            var origin: DropboxTextEditOrigin?
            if let original = possibleOriginal {
                do {
                    try await connection.client.checkTextUpdateRevision(original, parent: target, in: expected.folder, ancestry: ancestry)
                    origin = .init(folder: expected.folder, account: connection.client.account, original: original)
                } catch is CancellationError { throw CancellationError() }
                catch { origin = nil }
            }
            return .init(contents: value, origin: origin)
        }
        _ = try checkedFile(item, in: expected)
        return result
    }

    public func oneDriveCopySource(_ item: DropboxItem, in expected: DropboxPage) throws -> DropboxCopySource {
        let (_, file) = try checkedFile(item, in: expected)
        guard item.canCopyToOneDrive, let size = file.byteCount else { throw DropboxFailure.unsupportedFile }
        return .init(session: self, page: expected, item: item, byteCount: Int(size), requiresUnshared: false)
    }

    public func nextcloudCopySource(_ item: DropboxItem, in expected: DropboxPage) throws -> DropboxCopySource {
        let (_, file) = try checkedFile(item, in: expected)
        guard item.canCopyToNextcloud, let size = file.byteCount else { throw DropboxFailure.unsupportedFile }
        return .init(session: self, page: expected, item: item, byteCount: Int(size), requiresUnshared: true)
    }

    fileprivate func readCopySource(_ copy: DropboxCopySource) async throws -> Data {
        let (connection, file) = try checkedFile(copy.item, in: copy.page)
        let body = try await run {
            try await connection.client.read(file, in: copy.page.folder, upTo: copy.byteCount,
                requiringUnshared: copy.requiresUnshared)
        }
        _ = try checkedFile(copy.item, in: copy.page)
        return body
    }

    fileprivate func revalidateCopySource(_ copy: DropboxCopySource) async throws {
        let (connection, file) = try checkedFile(copy.item, in: copy.page)
        try await run { try await connection.client.recheckFile(file, in: copy.page.folder, requiringUnshared: copy.requiresUnshared) }
        _ = try checkedFile(copy.item, in: copy.page)
    }

    public func saveTextChanges(_ contents: TextDocumentValue, to origin: DropboxTextEditOrigin, in expected: DropboxPage,
                                history: DropboxPublicationHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> DropboxTextUpdateOutcome {
        guard contents.format.encoding == .utf8 else { throw DropboxFailure.unsupportedText }
        return try await updateContents(contents.encoded, to: origin, in: expected, history: history, confirming: current)
    }

    private func updateContents(_ bytes: Data, to origin: DropboxTextEditOrigin, in expected: DropboxPage,
        history: DropboxPublicationHistory, earlierRevision: String? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        recheckingEarlier: @escaping @Sendable () async throws -> Void = {}) async throws -> DropboxTextUpdateOutcome {
        let (client, displayed) = try checkedPage(expected)
        guard displayed.canSaveOriginalText, client.allowsTextUpdates, origin.folder == displayed.folder, origin.account == client.account
        else { throw DropboxFailure.changed }
        let personalVersionRestore = earlierRevision != nil && client.access == .personalDropbox
        let ancestry = client.access == .personalDropbox ? DropboxPersonalTextAncestry(origin.folder) : nil
        let target = ancestry == nil ? displayed.textUpdateParent : DropboxPublicationFolder(origin.folder)
        guard target == displayed.textUpdateParent else { throw DropboxFailure.changed }
        let limit = DropboxContentUpdate.maximumBytes(restoring: earlierRevision != nil, personalRestore: personalVersionRestore)
        guard bytes.count <= limit else {
            throw earlierRevision == nil ? DropboxFailure.draftTooLarge : DropboxFailure.responseLimit
        }
        let update = try DropboxContentUpdate(original: origin.original, byteCount: Int64(bytes.count),
            digest: DropboxContentHash.compute(bytes), earlierRevision: earlierRevision, personalAncestry: ancestry,
            personalVersionRestore: personalVersionRestore ? true : nil)
        return try await run(deliveringSettlement: true) {
            func checkSelectedRevision() async throws {
                try await client.checkTextUpdateRevision(update.original, parent: target, in: origin.folder, ancestry: ancestry)
            }
            try await checkSelectedRevision()
            if update.digest == update.original.digest, update.byteCount == update.original.byteCount {
                guard await current() else { throw DropboxFailure.changed }
                return .unchanged
            }
            let intent = DropboxPublicationIntent(account: client.account, update: update, in: target)
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                if personalVersionRestore { try await recheckingEarlier() }
                try await checkSelectedRevision()
                if earlierRevision != nil, !personalVersionRestore { try await recheckingEarlier() }
                try await history.revalidate(receipt)
                guard await current() else { throw DropboxFailure.changed }
                try Task.checkCancellation()
                submitted = true
                switch try await client.submitUpdate(intent, contents: bytes) {
                case .conflict:
                    return await Self.retirePublication(receipt, in: history) ? .conflict : .stoppedWithLocalRecord
                case .accepted(let accepted):
                    guard let published = try await client.updateReadback(intent, matching: accepted),
                          try await client.read(published, in: displayed.folder, upTo: limit) == bytes,
                          let live = try await client.updateReadback(intent, matching: published), let version = DropboxFileVersion(live, in: target)
                    else { return .needsReview }
                    try Task.checkCancellation()
                    let retained = await !Self.retirePublication(receipt, in: history)
                    let next = DropboxTextEditOrigin(folder: origin.folder, account: origin.account, original: version)
                    return .saved(next, localRecordRetained: retained)
                }
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func prepareDownload(_ item: DropboxItem, in expected: DropboxPage, to destination: URL,
                                using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                retaining access: any Sendable, observing directorySelection: FileOperationSelection? = nil,
                                stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        try await prepareSelectedDownload(item, earlier: nil, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, retaining: access, observing: directorySelection,
            stagingIn: stateDirectory, receivedBytes: receivedBytes, confirming: current)
    }

    private func prepareSelectedDownload(_ item: DropboxItem, earlier: DropboxPriorVersion?, in expected: DropboxPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection?, stagingIn stateDirectory: URL?,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (connection, row) = try checkedFile(item, in: expected)
        let client = connection.client
        let selected = earlier?.entry ?? row
        guard selected.canReadFile(upTo: Self.stagedDownloadSizes.upperBound), let byteCount = selected.byteCount
        else { throw DropboxFailure.unsupportedFile }
        let staged = Self.stagedDownloadSizes.contains(Int(byteCount))
        guard !staged || stateDirectory != nil else { throw DropboxFailure.downloadStagingUnavailable }
        @Sendable func validateSource() async throws {
            if let earlier { try await client.recheckPriorVersion(earlier, of: row, in: expected.folder) }
            else { try await client.recheckFile(row, in: expected.folder) }
        }
        return try await prepareCheckedDownload(to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            observing: directorySelection, confirming: current, checkingPage: { _ = try checkedFile(item, in: expected) }) {
            try await validateSource()
            guard await current() else { throw FileOperationFailure.sourceChanged }
            if staged, let stateDirectory {
                let spool = try await ProviderTransferSpool.openDropboxDownload(in: stateDirectory, expectedBytes: Int(byteCount))
                do {
                    try await client.receiveVersion(selected, into: spool, confirming: current, progress: receivedBytes)
                    try await validateSource()
                    return .init(staged: try await spool.seal(expectedSHA256: nil), access: access)
                } catch {
                    await spool.closeAndDrain()
                    throw error
                }
            }
            let body = try await client.readVersionBytes(selected, upTo: Self.maximumDownloadBytes)
            try await validateSource()
            return .init(body: body, access: access)
        }
    }

    private func prepareCheckedDownload(to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
        observing directorySelection: FileOperationSelection?, confirming current: @escaping @MainActor @Sendable () -> Bool,
        checkingPage: () throws -> Void, loading read: @escaping @Sendable () async throws -> CloudDownloadProducer) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let name = destination.lastPathComponent
        let parent = destination.deletingLastPathComponent()
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: directorySelection)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            return (target, try await read())
        }
        let plan: ReceivedFilePlan
        do {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            try checkingPage()
            plan = try await operations.prepareLocalDownload(directory, name: name) { check in
                try check()
                return producer
            }
        } catch {
            await producer.closeAndDrain()
            throw error
        }
        do {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            try checkingPage()
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    public func inspectFolderDownload(_ item: DropboxItem, in expected: DropboxPage) async throws -> DropboxFolderDownload {
        let (client, displayed) = try checkedPage(expected)
        guard let source = displayed.folderDownloadSource(item) else { throw DropboxFailure.folderDownloadUnavailable }
        let snapshot = try await run { try await client.captureFolderDownload(source) }
        _ = try checkedPage(expected)
        return .init(pageID: displayed.id, itemID: item.id, snapshot: snapshot)
    }

    public func prepareFolderDuplicate(_ item: DropboxItem, in expected: DropboxPage) async throws -> DropboxFolderDuplicate {
        let (client, displayed) = try checkedRoot(expected)
        guard displayed.canDuplicateFolder(item), let folder = displayed.folderDownloadSource(item) else {
            throw DropboxFailure.folderPaneCopyUnavailable
        }
        let snapshot = try await run { try await client.captureFolderDownload(folder, flat: true) }
        _ = try checkedRoot(expected)
        let files = snapshot.files.compactMap { file -> CloudUploadGroup.File<DropboxFolderDownloadSnapshot.File>? in
            guard let size = file.entry.byteCount, let bytes = Int(exactly: size) else { return nil }
            return .init(name: file.entry.name, bytes: bytes, source: file)
        }
        guard files.count == snapshot.files.count,
              CloudUploadGroup.valid(files, minimum: 0, acceptsName: { Self.acceptsNewName($0, kind: .uploadedFile) },
                matches: DropboxPublicationIntent.matchesName) else { throw DropboxFailure.folderPaneCopyUnavailable }
        return .init(pageID: displayed.id, itemID: item.id, snapshot: snapshot, files: files)
    }

    public func nextcloudFolderCopySource(_ item: DropboxItem, in expected: DropboxPage, to destination: WebDAVFolderPage)
        async throws -> NextcloudIncomingFolderCopy {
        let (client, displayed) = try checkedPage(expected)
        guard let folder = displayed.folderDownloadSource(item), destination.canCreateFolder, destination.canCreateFileCopy
        else { throw DropboxFailure.folderPaneCopyUnavailable }
        let snapshot = try await run { try await client.captureFolderDownload(folder, flat: true) }
        _ = try checkedPage(expected)
        let files = snapshot.files.enumerated().compactMap { index, file -> CloudUploadGroup.File<Int>? in
            guard let bytes = file.entry.byteCount else { return nil }
            return .init(name: file.entry.name, bytes: Int(bytes), source: index)
        }
        guard files.count == snapshot.files.count,
              CloudUploadGroup.valid(files, minimum: 0, acceptsName: WebDAVFolderIntent.validName, matches: WebDAVFolderIntent.matchesName)
        else { throw DropboxFailure.folderPaneCopyUnavailable }
        return .init(provider: .dropbox, destinationPage: destination.id, files: files, recheck: { [self] member, deadline, current in
            try await checkedNextcloudFolderSource(snapshot, item: item, in: displayed, member: member, before: deadline, confirming: current)
        }, name: folder.name)
    }

    private func checkedNextcloudFolderSource(_ original: DropboxFolderDownloadSnapshot, item: DropboxItem, in expected: DropboxPage,
        member: Int?, before deadline: ContinuousClock.Instant, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> Data? {
        let (client, displayed) = try checkedPage(expected)
        guard let folder = displayed.folderDownloadSource(item), folder == original.folders.first,
              member.map({ original.files.indices.contains($0) }) != false else { throw DropboxFailure.changed }
        let data: Data? = try await run {
            try await client.recheckFlatFolder(original, before: deadline, confirming: current)
            guard let member else { return nil }
            let file = original.files[member]
            let bytes = try await client.read(file.entry, in: file.parent, upTo: CloudUploadGroupReport.maximumFileBytes, requiringUnshared: true)
            guard await current(), ContinuousClock.now < deadline else { throw DropboxFailure.changed }
            return bytes
        }
        _ = try checkedPage(expected)
        return data
    }

    public func prepareFolderDownload(_ download: DropboxFolderDownload, in expected: DropboxPage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedDirectoryPlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (client, displayed) = try checkedPage(expected)
        guard download.pageID == displayed.id, let item = displayed.items.first(where: { $0.id == download.itemID }),
              let source = displayed.folderDownloadSource(item), source == download.snapshot.folders.first
        else { throw DropboxFailure.changed }
        let name = destination.lastPathComponent
        let (target, producer): (LocalFilePublicationDirectory, CloudFolderDownloadProducer) = try await run {
            let directory = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalFolderDownload(directory, name: name,
                longestPathBytes: download.snapshot.manifest.longestPathBytes, observing: directorySelection)
            let deadline = ContinuousClock.now + .seconds(60)
            func checkInventory() async throws {
                guard await current() else { throw FileOperationFailure.sourceChanged }
                let observed = try await client.captureFolderDownload(source, deadline: deadline)
                guard download.snapshot.matches(observed) else { throw DropboxFailure.changed }
            }
            try await checkInventory()
            var contents: [CloudDownloadProducer] = []
            for (index, file) in download.snapshot.files.enumerated() {
                guard await current() else { throw FileOperationFailure.sourceChanged }
                guard ContinuousClock.now < deadline else { throw DropboxFailure.unavailable }
                let body = try await client.read(file.entry, in: file.parent, upTo: Self.maximumDownloadBytes,
                    requiringUnshared: true)
                contents.append(.init(body: body, access: access))
                await progress?(index + 1)
            }
            try await checkInventory()
            return (directory, .init(manifest: download.snapshot.manifest, contents: contents, access: access))
        }
        guard await current() else { throw FileOperationFailure.sourceChanged }
        _ = try checkedPage(expected)
        let plan = try await operations.prepareLocalFolderDownload(target, name: name) { check in
            try check()
            return producer
        }
        do {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            _ = try checkedPage(expected)
            return plan
        } catch {
            await operations.discardUnusedReceivedDirectory(plan)
            throw error
        }
    }

    public func createNewItem(_ kind: DropboxNewItemKind, named name: String, in expected: DropboxPage,
                              history: DropboxPublicationHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> DropboxPublicationOutcome {
        guard kind != .uploadedFile else { throw DropboxFailure.localUploadUnavailable }
        return try await publish(kind, name: name, source: nil, in: expected, history: history,
            deliveringSettlement: expected.reconnectIdentity.access == .personalDropbox, confirming: current)
    }

    public func uploadNewFile(_ selection: DropboxUploadSelection, named name: String, excluding cloudRoots: [URL],
                              in expected: DropboxPage, history: DropboxPublicationHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool = { true },
                              reporting progress: (@MainActor @Sendable (DropboxStagedUploadProgress) -> Void)? = nil)
        async throws -> DropboxPublicationOutcome {
        try await publish(.uploadedFile, name: name, source: .local(selection, excluding: cloudRoots),
            in: expected, history: history, deliveringSettlement: expected.reconnectIdentity.access == .personalDropbox
                || DropboxUploadSelection.stagedSizes.contains(selection.byteCount),
            confirming: current, reporting: progress)
    }

    public func uploadNewFile(_ selection: DropboxUploadSelection, named name: String, into item: DropboxItem,
                              in expected: DropboxPage, excluding cloudRoots: [URL], history: DropboxPublicationHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> DropboxPublicationOutcome {
        let (client, displayed) = try checkedPage(expected)
        guard let folder = displayed.folderUploadTarget(item), let destination = DropboxPublicationFolder(folder)
        else { throw DropboxFailure.newItemsUnavailable }
        guard selection.byteCount <= DropboxUploadSelection.maximumBytes else { throw DropboxFailure.responseLimit }
        guard Self.acceptsNewName(name, kind: .uploadedFile) else { throw FileOperationFailure.invalidRequest }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw DropboxFailure.changed }
            let target = try await client.list(folder)
            guard target.reconnectIdentity == displayed.reconnectIdentity,
                  target.nestedUploadFolder == destination,
                  target.canCreateFiles || target.canAddPersonalFiles else { throw DropboxFailure.changed }
            guard !target.items.contains(where: { DropboxPublicationIntent.matchesName($0.name, name) })
            else { throw DropboxFailure.nameInUse }
            return try await Self.publishChecked(.uploadedFile, name: name, source: .local(selection, excluding: cloudRoots),
                in: target, client: client, history: history, confirming: current).outcome
        }
    }

    public func copyFromOneDrive(_ source: OneDriveDropboxSource, named name: String, in expected: DropboxPage,
                                history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> DropboxPublicationOutcome {
        try await publish(.uploadedFile, name: name, source: .oneDrive(source),
            in: expected, history: history, confirming: current)
    }

    public func copyFromGoogleDrive(_ source: GoogleDriveDropboxFileCopy, named name: String, in expected: DropboxPage,
        history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> DropboxPublicationOutcome {
        guard expected.allowsGoogleDriveFileCopy, source.destinationPage == expected.id,
              source.workspaceFormat?.matchesFilename(name) != false else { throw DropboxFailure.changed }
        return try await publish(.uploadedFile, name: name, source: .googleDrive(source), in: expected, history: history,
            deliveringSettlement: true, confirming: current)
    }

    public func copyFromNextcloud(_ source: WebDAVCopySource, named name: String, in expected: DropboxPage,
                                  history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> DropboxPublicationOutcome {
        guard source.provider == .nextcloud, (0...DropboxUploadSelection.maximumBytes).contains(source.byteCount)
        else { throw DropboxFailure.unsupportedFile }
        return try await publish(.uploadedFile, name: name, source: .nextcloud(source), in: expected,
            history: history, deliveringSettlement: true, confirming: current)
    }

    public func duplicateFile(_ item: DropboxItem, named name: String, in expected: DropboxPage,
                              history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> DropboxPublicationOutcome {
        let (_, file) = try checkedFile(item, in: expected)
        guard file.canDuplicateData else { throw DropboxFailure.unsupportedFile }
        return try await publish(.uploadedFile, name: name, source: .sameFolder(file), in: expected,
            history: history, deliveringSettlement: true, confirming: current)
    }

    public func copyEarlierVersion(_ id: UUID, from versions: DropboxRevisionHistory, named name: String, in expected: DropboxPage,
        history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> DropboxPublicationOutcome {
        let (_, file) = try checkedFile(versions.item, in: expected)
        guard versions.pageID == expected.id,
              let version = versions.versions.first(where: { $0.id == id && $0.canCopyToNewFile }) else {
            throw DropboxFailure.changed
        }
        return try await publish(.uploadedFile, name: name, source: .earlierVersion(version, current: file), in: expected,
            history: history, deliveringSettlement: true, confirming: current)
    }

    public func copyDeletedVersion(_ version: DropboxDeletedVersion, named name: String, in expected: DropboxPage,
        history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> DropboxPublicationOutcome {
        let (_, displayed) = try checkedDeletedEntriesPage(expected)
        guard version.pageID == displayed.id else { throw DropboxFailure.changed }
        guard version.canCopyToNewFile else { throw DropboxFailure.unsupportedFile }
        guard Self.acceptsRename(name, from: version.name) else { throw FileOperationFailure.invalidRequest }
        return try await publish(.uploadedFile, name: name, source: .deletedVersion(version), in: displayed,
            history: history, deliveringSettlement: true, confirming: current)
    }

    public func uploadNewFiles(_ sources: [DropboxUploadSelection], excluding cloudRoots: [URL], in expected: DropboxPage,
                               history: DropboxPublicationHistory,
                               confirming current: @escaping @MainActor @Sendable () -> Bool,
                               reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> CloudUploadGroupReport {
        let (client, displayed) = try checkedPage(expected)
        guard client.allowsNewItems, displayed.canCreateFiles else { throw DropboxFailure.newItemsUnavailable }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        guard CloudUploadGroup.valid(files, acceptsName: { Self.acceptsNewName($0, kind: .uploadedFile) },
                                     matches: DropboxPublicationIntent.matchesName) else { throw DropboxFailure.invalidUploadGroup }
        let target = displayed.nestedUploadFolder
        return try await run(deliveringSettlement: true) {
            try await client.checkUploadFolder(target, in: displayed.folder)
            return await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw DropboxFailure.changed }
                guard !displayed.items.contains(where: { DropboxPublicationIntent.matchesName($0.name, file.name) }),
                      try await client.observed((target?.id ?? "") + "/" + file.name) == nil else { throw DropboxFailure.nameInUse }
                try await file.source.validate(excluding: cloudRoots)
            }, reporting: progress, writing: { file in
                let outcome = try await Self.publishChecked(.uploadedFile, name: file.name, source: .local(file.source, excluding: cloudRoots),
                    in: displayed, client: client, history: history, confirming: current).outcome
                return try Self.groupOutcome(outcome)
            }, message: { ($0 as? DropboxFailure ?? .unavailable).userMessage })
        }
    }

    public func uploadLocalFolder(_ source: DropboxUploadFolder, named name: String, excluding roots: [URL],
        in expected: DropboxPage, history: DropboxPublicationHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> DropboxFolderUploadReport {
        let (client, displayed) = try checkedFolderUpload(named: name, in: expected)
        let files = source.files.map {
            CloudUploadGroup.File(name: $0.name, bytes: $0.bytes, source: UploadSource.folderMember(source, $0.source, excluding: roots))
        }
        return try await run(deliveringSettlement: true) {
            try await Self.publishFolder(files, named: name, in: displayed, client: client, history: history,
                confirming: current, reporting: progress, revalidatingSource: { try await source.validate(excluding: roots) })
        }
    }

    public func copyFolderFromNextcloud(_ source: NextcloudFolderCopySource, named name: String, in expected: DropboxPage,
        history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> DropboxFolderUploadReport {
        let (client, displayed) = try checkedFolderUpload(named: name, in: expected)
        guard source.destinationPage == displayed.id, source.maximumSubfolderDepth == 0 else { throw DropboxFailure.changed }
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let files = source.files.enumerated().map { index, file in
                CloudUploadGroup.File(name: file.name, bytes: file.bytes,
                    source: UploadSource.nextcloudFolderMember(source, index, deadline))
            }
            return try await Self.publishFolder(files, named: name, in: displayed, client: client, history: history,
                confirming: current, reporting: progress, revalidatingSource: {
                    try await source.validate(before: deadline, confirming: current)
                })
        }
    }

    public func duplicateFolder(_ source: DropboxFolderDuplicate, named name: String, in expected: DropboxPage,
        history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> DropboxFolderUploadReport {
        let (client, displayed) = try checkedFolderUpload(named: name, in: expected)
        guard source.pageID == displayed.id, let folder = source.snapshot.folders.first,
              let item = displayed.items.first(where: { $0.id == source.itemID }),
              displayed.folderDownloadSource(item) == folder else { throw DropboxFailure.changed }
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let files = source.files.map {
                CloudUploadGroup.File(name: $0.name, bytes: $0.bytes,
                    source: UploadSource.dropboxFolderMember(source.snapshot, $0.source, deadline))
            }
            return try await Self.publishFolder(files, named: name, in: displayed, client: client, history: history,
                confirming: current, reporting: progress, revalidatingSource: {
                    try await client.recheckFlatFolder(source.snapshot, before: deadline, confirming: current)
                })
        }
    }

    private func checkedFolderUpload(named name: String, in expected: DropboxPage) throws -> (DropboxClient, DropboxPage) {
        let (client, displayed) = try checkedRoot(expected)
        guard displayed.canCreateItems, client.allowsNewItems else { throw DropboxFailure.newItemsUnavailable }
        guard Self.acceptsNewName(name, kind: .folder) else { throw FileOperationFailure.invalidRequest }
        guard !displayed.items.contains(where: { DropboxPublicationIntent.matchesName($0.name, name) })
        else { throw DropboxFailure.nameInUse }
        return (client, displayed)
    }

    private static func publishFolder(_ files: [CloudUploadGroup.File<UploadSource>], named name: String,
        in displayed: DropboxPage, client: DropboxClient, history: DropboxPublicationHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @MainActor @Sendable (Int, Int) -> Void,
        revalidatingSource: @escaping @Sendable () async throws -> Void) async throws -> DropboxFolderUploadReport {
        let creation = try await publishChecked(.folder, name: name, source: nil, in: displayed,
            client: client, history: history, confirming: current, revalidatingSource: revalidatingSource)
        guard creation.outcome == .created, let created = creation.entry else {
            return .init(folder: creation.outcome, files: nil)
        }
        guard let first = files.first else { return .init(folder: .created, files: .init(verified: 0, total: 0, stop: nil)) }

        let report: CloudUploadGroupReport
        do {
            guard await current() else { throw CancellationError() }
            let location = DropboxFolderLocation(connectionID: displayed.folder.connectionID, segments: [created.segment])
            let child = try await client.list(location)
            guard child.canCreateFiles, child.items.isEmpty, let target = child.nestedUploadFolder, target.matches(created)
            else { throw DropboxFailure.changed }
            report = await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw CancellationError() }
                try await client.checkUploadFolder(target, in: location)
                guard try await client.observed(target.id + "/" + file.name) == nil else { throw DropboxFailure.nameInUse }
            }, reporting: progress, writing: { file in
                let outcome = try await publishChecked(.uploadedFile, name: file.name, source: file.source, in: child,
                    client: client, history: history, confirming: current).outcome
                return try groupOutcome(outcome)
            }, message: folderUploadFailureMessage)
        } catch {
            let stop: CloudUploadGroupReport.Stop = if Task.isCancelled || error is CancellationError { .cancelled }
                else { .refused(name: first.name, reason: folderUploadFailureMessage(error)) }
            report = .init(verified: 0, total: files.count, stop: stop)
        }
        return .init(folder: .created, files: report)
    }

    private static func folderUploadFailureMessage(_ error: any Error) -> String {
        if let issue = error as? WebDAVFailure { return issue.userMessage }
        return (error as? DropboxFailure ?? .unavailable).userMessage
    }

    private static func groupOutcome(_ outcome: DropboxPublicationOutcome) throws -> CloudUploadGroup.Outcome {
        switch outcome {
        case .created: return .verified
        case .createdWithLocalRecord: return .verifiedWithRecord
        case .nameInUse: throw DropboxFailure.nameInUse
        case .needsReview: return .unconfirmed
        case .refusedWithLocalRecord: return .stoppedWithRecord
        }
    }

    private enum UploadSource: Sendable {
        case local(DropboxUploadSelection, excluding: [URL])
        case folderMember(DropboxUploadFolder, ResidentLocalFileSource, excluding: [URL])
        case oneDrive(OneDriveDropboxSource)
        case googleDrive(GoogleDriveDropboxFileCopy)
        case nextcloud(WebDAVCopySource)
        case nextcloudFolderMember(NextcloudFolderCopySource, Int, ContinuousClock.Instant)
        case dropboxFolderMember(DropboxFolderDownloadSnapshot, DropboxFolderDownloadSnapshot.File, ContinuousClock.Instant)
        case sameFolder(DropboxEntry)
        case earlierVersion(DropboxPriorVersion, current: DropboxEntry)
        case deletedVersion(DropboxDeletedVersion)

        func read(using client: DropboxClient, in folder: DropboxFolderLocation,
                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
            switch self {
            case .local(let selection, let roots):
                let bytes = try await selection.read(excluding: roots)
                guard bytes.count == selection.byteCount else { throw DropboxFailure.localUploadChanged }
                return bytes
            case .folderMember(let folder, let file, let roots):
                let bytes = try await folder.read(file, excluding: roots)
                guard bytes.count == file.byteCount else { throw DropboxFailure.localUploadChanged }
                return bytes
            case .oneDrive(let source): return try await source.read()
            case .googleDrive(let source):
                guard let bytes = try await source.check(true, current) else { throw GoogleDriveFailure.changed }
                return bytes
            case .nextcloud(let source):
                let bytes = try await source.read()
                guard bytes.count == source.byteCount else { throw WebDAVFailure.changed }
                return bytes
            case .nextcloudFolderMember(let source, let index, let deadline):
                return try await source.readFile(at: index, before: deadline, confirming: current)
            case .dropboxFolderMember(let source, let file, let deadline):
                try await client.recheckFlatFolder(source, before: deadline, confirming: current)
                let bytes = try await client.read(file.entry, in: file.parent, upTo: CloudUploadGroupReport.maximumFileBytes,
                    requiringUnshared: true)
                guard await current(), ContinuousClock.now < deadline else { throw DropboxFailure.changed }
                return bytes
            case .sameFolder(let source):
                return try await client.read(source, in: folder, upTo: DropboxUploadSelection.maximumBytes, requiringUnshared: true)
            case .earlierVersion(let version, _):
                try await revalidate(using: client, in: folder, confirming: current)
                return try await client.readVersionBytes(version.entry, upTo: DropboxUploadSelection.maximumBytes)
            case .deletedVersion(let version):
                try await client.requireSameDeletion(version, in: folder, confirming: current)
                let bytes = try await client.readVersionBytes(version.revision, upTo: DropboxUploadSelection.maximumBytes)
                try await client.requireSameDeletion(version, in: folder, confirming: current)
                return bytes
            }
        }

        func revalidate(using client: DropboxClient, in folder: DropboxFolderLocation,
                        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
            switch self {
            case .local(let selection, let roots): try await selection.validate(excluding: roots)
            case .folderMember(let folder, _, let roots): try await folder.validate(excluding: roots)
            case .oneDrive(let source): try await source.revalidate()
            case .googleDrive(let source): _ = try await source.check(false, current)
            case .nextcloud(let source): try await source.revalidate()
            case .nextcloudFolderMember(let source, _, let deadline): try await source.validate(before: deadline, confirming: current)
            case .dropboxFolderMember(let source, _, let deadline):
                try await client.recheckFlatFolder(source, before: deadline, confirming: current)
            case .sameFolder(let source): try await client.recheckFile(source, in: folder, requiringUnshared: true)
            case .earlierVersion(let version, let current):
                try await client.recheckPriorVersion(version, of: current, in: folder)
                try await client.recheckFile(current, in: folder, requiringUnshared: true)
            case .deletedVersion(let version):
                try await client.requireSameDeletion(version, in: folder, confirming: current)
            }
        }

        var currentCopySource: DropboxEntry? {
            switch self {
            case .sameFolder(let source), .earlierVersion(_, let source): source
            default: nil
            }
        }

        var needsNamedReadback: Bool {
            switch self {
            case .googleDrive, .nextcloud, .nextcloudFolderMember, .deletedVersion: true
            default: false
            }
        }

        var removedOriginalID: String? {
            if case .deletedVersion(let version) = self { return version.revision.id }
            return nil
        }
    }

    private func publish(_ kind: DropboxNewItemKind, name: String, source: UploadSource?,
                         in expected: DropboxPage, history: DropboxPublicationHistory,
                         deliveringSettlement: Bool = false,
                         confirming current: @escaping @MainActor @Sendable () -> Bool, reporting progress: DropboxUploadProgressHandler? = nil)
        async throws -> DropboxPublicationOutcome {
        let (client, displayed) = try checkedPage(expected)
        let personalFile: Bool
        switch (kind, source) {
        case (.textFile, nil), (.uploadedFile, .googleDrive?), (.uploadedFile, .oneDrive?), (.uploadedFile, .nextcloud?):
            personalFile = displayed.canAddPersonalFiles
        case (.uploadedFile, .local(let selection, _)?) where displayed.canAddPersonalFiles:
            guard selection.byteCount <= DropboxUploadSelection.maximumBytes else { throw DropboxFailure.responseLimit }
            personalFile = true
        default:
            personalFile = false
        }
        guard kind == .folder ? client.allowsFolderCreation && displayed.canCreateFolders
            : personalFile || client.allowsNewItems && displayed.canCreateFiles
        else { throw DropboxFailure.newItemsUnavailable }
        guard Self.acceptsNewName(name, kind: kind) else { throw FileOperationFailure.invalidRequest }
        guard !displayed.items.contains(where: { DropboxPublicationIntent.matchesName($0.name, name) }) else {
            throw DropboxFailure.nameInUse
        }
        return try await run(deliveringSettlement: deliveringSettlement) {
            try await Self.publishChecked(kind, name: name, source: source, in: displayed, client: client,
                history: history, confirming: current, reporting: progress).outcome
        }
    }

    private struct Publication: Sendable {
        let outcome: DropboxPublicationOutcome
        let entry: DropboxEntry?

        init(_ outcome: DropboxPublicationOutcome, entry: DropboxEntry? = nil) {
            self.outcome = outcome
            self.entry = entry
        }
    }

    private static func publishChecked(_ kind: DropboxNewItemKind, name: String, source: UploadSource?,
                                       in displayed: DropboxPage, client: DropboxClient, history: DropboxPublicationHistory,
                                       confirming current: @escaping @MainActor @Sendable () -> Bool,
                                       reporting progress: DropboxUploadProgressHandler? = nil,
                                       revalidatingSource: (@Sendable () async throws -> Void)? = nil) async throws -> Publication {
        let target = displayed.nestedUploadFolder
        if source != nil {
            try await client.checkUploadFolder(target, in: displayed.folder)
            guard try await client.observed((target?.id ?? "") + "/" + name) == nil
            else { throw DropboxFailure.nameInUse }
            guard await current() else { throw DropboxFailure.changed }
        }
        let staged: DropboxStagedUpload? = if case .local(let selection, let roots)? = source,
            DropboxUploadSelection.stagedSizes.contains(selection.byteCount) {
            try await history.stage(selection, excluding: roots)
        } else { nil }
        defer { staged?.body.closeOnWorker() }
        let bytes: Data? = if staged == nil, let source {
            try await source.read(using: client, in: displayed.folder, confirming: current)
        } else { nil }
        let intent = DropboxPublicationIntent(account: client.account, kind: kind, name: name,
            uploadedByteCount: staged?.body.length ?? bytes?.count, uploadedHash: try staged?.hash ?? bytes.map(DropboxContentHash.compute),
            folder: target, excludedOriginalID: source?.removedOriginalID)
        let receipt = try await history.add(intent)
        var submitted = false
        do {
            guard try await client.observed(intent.destination) == nil else { throw DropboxFailure.nameInUse }
            try await source?.revalidate(using: client, in: displayed.folder, confirming: current)
            try await client.checkUploadFolder(target, in: displayed.folder)
            try await revalidatingSource?()
            let upload = try staged.map { try client.prepareUpload(intent, staged: $0, progress: progress) }
            try await history.revalidate(receipt)
            guard await current() else { throw DropboxFailure.changed }
            try Task.checkCancellation()
            submitted = true
            let result: DropboxClient.PublicationReply
            if let upload { result = try await client.submit(upload) }
            else { result = try await client.submit(intent, bytes: bytes) }
            switch result {
            case .occupied:
                try await client.checkUploadFolder(target, in: displayed.folder)
                guard try await client.observed(intent.destination) != nil else { return .init(.needsReview) }
                return .init(await Self.retirePublication(receipt, in: history) ? .nameInUse : .refusedWithLocalRecord)
            case .accepted(let created):
                guard let observed = try await client.observed(created.id), intent.matchesPublishedShape(observed),
                      observed.id == created.id,
                      created.isFolder || created.matchesFileVersion(observed) else { return .init(.needsReview) }
                let original = source?.currentCopySource
                if created.isFolder, revalidatingSource != nil || client.allowsPersonalFolderCreation {
                    guard let named = try await client.observed(intent.destination), named.id == observed.id,
                          intent.matchesPublishedShape(named) else { return .init(.needsReview) }
                    if client.allowsPersonalFolderCreation {
                        guard !observed.hasSharingOrLock, !named.hasSharingOrLock else { return .init(.needsReview) }
                        try Task.checkCancellation()
                    }
                }
                if !created.isFolder, client.access == .personalDropbox {
                    await progress?(.verifying(total: bytes?.count ?? 0))
                    guard let verified = try await client.verifyPersonalNewFile(observed, intent: intent, in: displayed.folder),
                          verified == (bytes ?? Data()) else { return .init(.needsReview) }
                } else if target != nil || original != nil || source?.needsNamedReadback == true || staged != nil {
                    guard let named = try await client.observed(intent.destination), named.matchesFileVersion(observed)
                    else { return .init(.needsReview) }
                    try await client.checkUploadFolder(target, in: displayed.folder)
                }
                if let original {
                    guard created.id != original.id else { return .init(.needsReview) }
                    try await client.recheckFile(original, in: displayed.folder, requiringUnshared: true)
                }
                return .init(await Self.retirePublication(receipt, in: history) ? .created : .createdWithLocalRecord, entry: observed)
            }
        } catch {
            if submitted { return .init(.needsReview) }
            guard await Self.retirePublication(receipt, in: history) else { return .init(.refusedWithLocalRecord) }
            throw error
        }
    }

    public func renameFile(_ item: DropboxItem, named name: String, in expected: DropboxPage,
                           history: DropboxPublicationHistory,
                           confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> DropboxPublicationOutcome {
        try await rename(item, named: name, in: expected, kind: .file, history: history, confirming: current)
    }

    public func renameEmptyFolder(_ item: DropboxItem, named name: String, in expected: DropboxPage,
                                  history: DropboxPublicationHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> DropboxPublicationOutcome {
        try await rename(item, named: name, in: expected, kind: .emptyFolder, history: history, confirming: current)
    }

    public func renameFolder(_ item: DropboxItem, named name: String, in expected: DropboxPage,
                             history: DropboxPublicationHistory,
                             confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> DropboxPublicationOutcome {
        try await rename(item, named: name, in: expected, kind: .folder, history: history, confirming: current)
    }

    private enum RenameKind { case file, emptyFolder, folder }

    private func rename(_ item: DropboxItem, named name: String, in expected: DropboxPage, kind: RenameKind,
                        history: DropboxPublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> DropboxPublicationOutcome {
        let (client, displayed) = try checkedPage(expected)
        guard displayed.canCreateFiles || displayed.canAddPersonalFiles,
              client.allowsNewItems || client.personalFileAccess.allowsNewFiles else { throw DropboxFailure.newItemsUnavailable }
        guard displayed.folder.nameSearch == nil, let row = displayed.items.first(where: { $0.id == item.id }),
              row.isFolder == (kind != .file) else { throw DropboxFailure.changed }
        let parent = displayed.nestedUploadFolder
        let rename: DropboxRenameSource
        if row.isFolder {
            guard displayed.folderTabSource(row) != nil, let folder = DropboxPublicationFolder(row.entry) else {
                throw DropboxFailure.renameUnavailable
            }
            rename = .folder(folder, requiresEmpty: kind == .emptyFolder)
        } else {
            guard let file = DropboxFileVersion(row.entry, in: parent) else { throw DropboxFailure.renameUnavailable }
            rename = .file(file)
        }
        guard rename.isValid(in: parent), rename.id != parent?.id else { throw DropboxFailure.renameUnavailable }
        guard DropboxPublicationIntent.validName(name) else { throw FileOperationFailure.invalidRequest }
        guard Self.acceptsRename(name, from: rename.name) else { throw DropboxFailure.caseOnlyRename }
        guard !displayed.items.contains(where: { DropboxPublicationIntent.matchesName($0.name, name) }) else {
            throw DropboxFailure.nameInUse
        }
        let intent = DropboxPublicationIntent(account: client.account, name: name, rename: rename, in: parent)
        return try await run(deliveringSettlement: true) {
            try await Self.relocate(intent, source: rename, client: client, history: history, confirming: current,
                checkingSource: {
                    try await client.checkUploadFolder(parent, in: displayed.folder)
                    try await client.checkRenameSource(rename, in: parent)
                    try await client.checkUploadFolder(parent, in: displayed.folder)
                }, checkingParents: { try await client.checkUploadFolder(parent, in: displayed.folder) })
        }
    }

    public func moveFile(_ item: DropboxItem, in expected: DropboxPage, to target: DropboxPage, using receiver: DropboxSession,
                         history: DropboxPublicationHistory,
                         confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> DropboxPublicationOutcome {
        let (client, displayed) = try checkedPage(expected)
        guard displayed.canMoveFile(item, to: target), let row = displayed.items.first(where: { $0.id == item.id }),
              let file = DropboxFileVersion(row.entry, in: displayed.nestedUploadFolder) else {
            throw DropboxFailure.changed
        }
        return try await move(.file(file), client: client, from: displayed, to: target,
            using: receiver, history: history, confirming: current)
    }

    public func moveEmptyFolder(_ item: DropboxItem, in expected: DropboxPage, to target: DropboxPage, using receiver: DropboxSession,
                                history: DropboxPublicationHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> DropboxPublicationOutcome {
        let (client, displayed) = try checkedPage(expected)
        guard displayed.canMoveEmptyFolder(item, to: target), let folder = displayed.folderMoveSource(item) else {
            throw DropboxFailure.changed
        }
        return try await move(.folder(folder, requiresEmpty: true), client: client, from: displayed, to: target,
            using: receiver, history: history, confirming: current)
    }

    private func move(_ source: DropboxRenameSource, client: DropboxClient, from displayed: DropboxPage,
                      to target: DropboxPage, using receiver: DropboxSession, history: DropboxPublicationHistory,
                      confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> DropboxPublicationOutcome {
        let parent = displayed.nestedUploadFolder
        guard client.allowsNewItems, receiver !== self, source.isValid(in: parent) else { throw DropboxFailure.changed }
        guard !target.items.contains(where: { DropboxPublicationIntent.matchesName($0.name, source.name) }) else {
            throw DropboxFailure.nameInUse
        }
        let destination = target.nestedUploadFolder
        let intent = DropboxPublicationIntent(account: client.account, moving: source, from: parent, to: destination)
        let checkParents: @Sendable () async throws -> Void = {
            try await client.checkUploadFolder(parent, in: displayed.folder)
            try await client.checkUploadFolder(destination, in: target.folder)
            try await receiver.requireMoveDestination(target, account: client.account)
        }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw DropboxFailure.changed }
            return try await Self.relocate(intent, source: source, client: client, history: history, confirming: current,
                checkingSource: {
                    try await checkParents()
                    try await client.checkRenameSource(source, in: parent)
                    try await checkParents()
                }, checkingParents: checkParents)
        }
    }

    private func requireMoveDestination(_ expected: DropboxPage, account: Data) throws {
        let (client, current) = try checkedPage(expected)
        guard client.account == account, client.allowsNewItems, current.canCreateFiles else { throw DropboxFailure.changed }
    }

    private static func relocate(_ intent: DropboxPublicationIntent, source: DropboxRenameSource, client: DropboxClient,
        history: DropboxPublicationHistory, confirming current: @MainActor @Sendable () -> Bool,
        checkingSource: @Sendable () async throws -> Void, checkingParents: @Sendable () async throws -> Void)
        async throws -> DropboxPublicationOutcome {
        try await checkingSource()
        guard await current() else { throw DropboxFailure.changed }
        let receipt = try await history.add(intent)
        var submitted = false
        do {
            guard try await client.observed(intent.destination) == nil else { throw DropboxFailure.nameInUse }
            try await checkingSource()
            try await history.revalidate(receipt)
            guard await current() else { throw DropboxFailure.changed }
            try Task.checkCancellation()
            submitted = true
            switch try await client.submitRelocation(intent, source: source) {
            case .occupied:
                guard let other = try await client.observed(intent.destination), other.id != source.id else { return .needsReview }
                try await checkingSource()
                try Task.checkCancellation()
                return await Self.retirePublication(receipt, in: history) ? .nameInUse : .refusedWithLocalRecord
            case .accepted(let accepted):
                let success = intent.kind == .move ? source.movedState : source.renamedState
                guard try await client.relocationState(intent, source: source, matching: accepted) == success else { return .needsReview }
                try await checkingParents()
                try Task.checkCancellation()
                return await Self.retirePublication(receipt, in: history) ? .created : .createdWithLocalRecord
            }
        } catch {
            if submitted { return .needsReview }
            guard await Self.retirePublication(receipt, in: history) else { return .refusedWithLocalRecord }
            throw error
        }
    }

    public func moveFileToDeletedFiles(_ item: DropboxItem, in expected: DropboxPage, history: DropboxPublicationHistory,
                                       confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> CloudFileTrashOutcome {
        let (client, displayed) = try checkedPage(expected)
        guard displayed.canCreateFiles || displayed.canAddPersonalFiles,
              client.allowsNewItems || client.personalFileAccess.allowsNewFiles else { throw DropboxFailure.trashUnavailable }
        let (_, row) = try checkedFile(item, in: displayed)
        guard let source = DropboxFileVersion(row, in: displayed.nestedUploadFolder) else { throw DropboxFailure.trashUnavailable }
        let intent = DropboxPublicationIntent(account: client.account, trash: source, folder: displayed.nestedUploadFolder)
        return try await run(deliveringSettlement: true) {
            try await client.checkWritableFile(source, in: displayed.nestedUploadFolder)
            guard await current() else { throw DropboxFailure.changed }
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await client.checkWritableFile(source, in: displayed.nestedUploadFolder)
                try await history.revalidate(receipt)
                guard await current() else { throw DropboxFailure.changed }
                try Task.checkCancellation()
                submitted = true
                guard try await client.submitTrash(intent, source: source) else {
                    return await Self.retirePublication(receipt, in: history) ? .changed : .stoppedWithLocalRecord
                }
                guard try await client.trashState(source, in: intent.folder) == .trashSourceAbsent else { return .needsReview }
                return .moved(localRecordRetained: await !Self.retirePublication(receipt, in: history))
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func pendingPublications(in expected: DropboxPage, history: DropboxPublicationHistory)
        async throws -> [DropboxPublicationReview] {
        let (client, _) = try checkedPage(expected)
        let result = try await history.pending(account: client.account)
        let (current, _) = try checkedPage(expected)
        guard current.account == client.account else { throw DropboxFailure.changed }
        return result
    }

    public func checkPublication(_ review: DropboxPublicationReview, in expected: DropboxPage,
                                 history: DropboxPublicationHistory, checkingEarlierRevisions: Bool = false) async throws -> DropboxPublicationState {
        let (client, displayed) = try checkedPage(expected)
        guard client.account == review.intent.account else { throw DropboxFailure.changed }
        let state: DropboxPublicationState = try await run {
            let receipt = try await history.reserve(review)
            defer { withExtendedLifetime(receipt) {} }
            if let source = review.intent.relocationSource { return try await client.relocationState(review.intent, source: source) }
            if review.intent.update != nil {
                return try await client.checkUpdate(review.intent, checkingEarlierRevisions: checkingEarlierRevisions)
            }
            if let trash = review.intent.trash { return try await client.trashState(trash, in: review.intent.folder) }
            if client.access == .personalDropbox, review.intent.kind != .folder {
                guard let folder = displayed.path.first(where: { DropboxPublicationFolder($0) == review.intent.folder }) else {
                    return .folderUnconfirmed
                }
                try await client.checkUploadFolder(review.intent.folder, in: folder)
                guard let item = try await client.observed(review.intent.destination) else {
                    try await client.checkUploadFolder(review.intent.folder, in: folder)
                    return .nameVacant
                }
                return try await client.verifyPersonalNewFile(item, intent: review.intent, in: folder) == nil
                    ? .differentItemVisible : .requestedShapeVisible
            }
            if let folder = review.intent.folder {
                guard let current = try await client.observed(folder.id), folder.matches(current) else { return .folderUnconfirmed }
                let result = try await client.observed(review.intent.destination)
                guard let after = try await client.observed(folder.id), folder.matches(after) else { return .folderUnconfirmed }
                guard let result else { return .nameVacant }
                return review.intent.matchesPublishedShape(result) ? .requestedShapeVisible : .differentItemVisible
            }
            guard let item = try await client.observed(review.intent.destination) else { return .nameVacant }
            return review.intent.matchesPublishedShape(item) ? .requestedShapeVisible : .differentItemVisible
        }
        _ = try checkedPage(expected)
        return state
    }

    public func clearPublication(_ review: DropboxPublicationReview, in expected: DropboxPage,
                                 history: DropboxPublicationHistory) async throws {
        let (client, _) = try checkedPage(expected)
        guard client.account == review.intent.account else { throw DropboxFailure.changed }
        try await run {
            let receipt = try await history.reserve(review)
            try await history.retire(receipt)
        }
    }

    private func checkedRoot(_ expected: DropboxPage) throws -> (DropboxClient, DropboxPage) {
        let value = try checkedPage(expected)
        guard value.1.folder.isRoot else { throw DropboxFailure.changed }
        return value
    }

    private func checkedPage(_ expected: DropboxPage) throws -> (DropboxClient, DropboxPage) {
        try Task.checkCancellation()
        guard let connection, connection.root.connectionID == expected.folder.connectionID,
              let page, page.id == expected.id else { throw DropboxFailure.changed }
        return (connection.client, page)
    }

    private func checkedDeletedEntriesPage(_ expected: DropboxPage) throws -> (DropboxClient, DropboxPage) {
        let checked = try checkedPage(expected)
        guard checked.1.folder.nameSearch == nil else { throw DropboxFailure.changed }
        return checked
    }

    private static func retirePublication(_ receipt: DropboxPublicationHistory.Reservation,
                                          in history: DropboxPublicationHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(receipt); return true }
            catch { return false }
        }.value
    }

    private func checkedFile(_ item: DropboxItem, in expected: DropboxPage) throws -> (Connection, DropboxEntry) {
        try Task.checkCancellation()
        guard let connection, connection.root.connectionID == expected.folder.connectionID,
              let page, page.id == expected.id, page.folder.nameSearch == nil,
              let row = page.items.first(where: { $0.id == item.id }), !row.isFolder else {
            throw DropboxFailure.changed
        }
        return (connection, row.entry)
    }

    public func disconnect() async {
        let stopping = slot.invalidate()
        let coordinator = tokenCoordinator
        tokenCoordinator = nil
        connection = nil
        page = nil
        await coordinator?.cancel()
        await stopping?.drain()
        slot.finishDrain(stopping)
    }

    private func run<Value: Sendable>(deliveringSettlement: Bool = false,
        discarding dispose: @Sendable (Value) async -> Void = { _ in },
        _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let lease = try slot.start(busyError: DropboxFailure.busy, work)
        defer { slot.finish(id: lease.id) }
        let result = try await ProviderSessionSlot.awaitTask(lease.task, deliveringSettlement: deliveringSettlement)
        do {
            guard slot.generation == lease.expectedGeneration else { throw DropboxFailure.changed }
            return result
        } catch {
            await dispose(result)
            throw error
        }
    }
}

struct DropboxClient: Sendable {
    private static let pageLimit = 200
    private static let maximumPages = 6
    static let maximumDepth = 12
    private let http: DropboxHTTP
    private let token: String
    private let expires: ContinuousClock.Instant
    let account: Data
    let accountDisplayName: String?
    let allowsNewItems: Bool
    let allowsPersonalFolderCreation: Bool
    let personalFileAccess: DropboxPersonalFileAccess
    let allowsPersonalTextUpdates: Bool
    var allowsFolderCreation: Bool { allowsNewItems || allowsPersonalFolderCreation }
    var allowsTextUpdates: Bool { allowsNewItems || allowsPersonalTextUpdates }
    private let rootNamespace: String?
    var access: DropboxAccess { rootNamespace == nil ? .appFolder : .personalDropbox }
    var reconnectIdentity: DropboxReconnectIdentity { .init(account: account, access: access) }

    private struct TokenReply: Decodable {
        let access_token: String
        let token_type: String
        let scope: String?
        let expires_in: Int
        let account_id: String?
        let refresh_token: String?
        let team_id: String?
        let id_token: String?
    }

    private struct CurrentAccount: Decodable {
        struct TaggedValue: Decodable {
            enum CodingKeys: String, CodingKey { case tag = ".tag" }
            let tag: String
        }
        struct RootInfo: Decodable {
            enum CodingKeys: String, CodingKey { case tag = ".tag", root_namespace_id, home_namespace_id }
            let tag: String
            let root_namespace_id: String
            let home_namespace_id: String
        }
        struct Team: Decodable { let id: String }
        struct Name: Decodable {
            private enum CodingKeys: String, CodingKey { case display_name }
            let displayName: String?

            init(from decoder: any Decoder) {
                let fields = try? decoder.container(keyedBy: CodingKeys.self)
                displayName = try? fields?.decode(String.self, forKey: .display_name)
            }
        }
        let account_id: String
        let disabled: Bool
        let name: Name?
        let root_info: RootInfo?
        let account_type: TaggedValue?
        let team: Team?
        let team_member_id: String?
        let is_paired: Bool?

        var personalNamespace: String? {
            guard team == nil, team_member_id == nil, is_paired != nil, let type = account_type?.tag, ["basic", "pro"].contains(type),
                  let root = root_info, root.tag == "user", root.root_namespace_id == root.home_namespace_id,
                  (1...32).contains(root.root_namespace_id.utf8.count),
                  root.root_namespace_id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return root.root_namespace_id
        }
    }

    private struct SpaceReply: Decodable {
        struct Allocation: Decodable {
            enum CodingKeys: String, CodingKey { case tag = ".tag", allocated, used }
            let tag: String
            let allocated: UInt64
            let used: UInt64?
        }
        let used: UInt64
        let allocation: Allocation
    }

    private struct ListArgument: Encodable {
        let path: String
        let limit: Int
        let recursive = false
        var include_deleted = false
        let include_mounted_folders: Bool
        let include_has_explicit_shared_members: Bool?
        let include_non_downloadable_files: Bool?
    }

    private struct ListReply: Decodable {
        let entries: [DropboxEntry.Wire]
        let cursor: String
        let has_more: Bool
    }

    static func authorize(_ request: URLRequest, consent: DropboxConsent, http: DropboxHTTP)
        async throws -> (Self, DropboxSavedGrant?) {
        let token = try await exchange(request, scopes: consent.requestedScopes, http: http)
        if consent.remembersSignIn {
            guard token.refresh_token.map(DropboxSavedGrant.validRefreshToken) == true else { throw DropboxFailure.incompleteGrant }
        } else {
            guard token.refresh_token == nil else { throw DropboxFailure.incompleteGrant }
        }
        let client = try await bindAccount(token, appKey: consent.appKey, allowingNewItems: consent.allowsNewItems,
            allowingPersonalFolderCreation: consent.allowsPersonalFolderCreation,
            personalFileAccess: consent.personalFileAccess, allowingPersonalTextUpdates: consent.allowsPersonalTextUpdates,
            access: consent.access, http: http)
        let saved = token.refresh_token.map { DropboxSavedGrant(appKey: consent.appKey, account: client.account,
            refreshToken: $0, allowsNewItems: consent.allowsNewItems, access: consent.access,
            allowsPersonalFolderCreation: consent.allowsPersonalFolderCreation,
            personalFileAccess: consent.personalFileAccess) }
        return (client, saved)
    }

    static func reconnect(_ saved: DropboxSavedGrant, http: DropboxHTTP) async throws -> Self {
        let token = try await exchange(saved.refreshRequest(), scopes: saved.requestedScopes, http: http)
        guard token.refresh_token == nil else { throw DropboxFailure.incompleteGrant }
        let client = try await bindAccount(token, appKey: saved.appKey, allowingNewItems: saved.allowsNewItems,
            allowingPersonalFolderCreation: saved.allowsPersonalFolderCreation,
            personalFileAccess: saved.personalFileAccess, access: saved.access, http: http)
        guard client.account == saved.account else { throw DropboxFailure.savedAccountChanged }
        return client
    }

    func oauthAccessToken(refreshToken: String?) -> CloudOAuthAccessToken {
        CloudOAuthAccessToken(accessToken: token, expiresAt: expires, refreshToken: refreshToken)
    }

    func updatingToken(_ accessToken: String, expires: ContinuousClock.Instant) -> Self {
        .init(http: http, token: accessToken, expires: expires, account: account, accountDisplayName: accountDisplayName,
              allowsNewItems: allowsNewItems, allowsPersonalFolderCreation: allowsPersonalFolderCreation,
              personalFileAccess: personalFileAccess, allowsPersonalTextUpdates: allowsPersonalTextUpdates,
              rootNamespace: rootNamespace)
    }

    static func refreshAccessToken(_ saved: DropboxSavedGrant, http: DropboxHTTP) async throws -> CloudOAuthAccessToken {
        let token = try await exchange(saved.refreshRequest(), scopes: saved.requestedScopes, http: http)
        guard token.refresh_token == nil else { throw DropboxFailure.incompleteGrant }
        return CloudOAuthAccessToken(
            accessToken: token.access_token,
            expiresAt: ContinuousClock.now + .seconds(token.expires_in),
            refreshToken: saved.refreshToken
        )
    }

    private static func exchange(_ request: URLRequest, scopes expected: [String], http: DropboxHTTP) async throws -> TokenReply {
        try Task.checkCancellation()
        let limit = 32 << 10
        let reply = try await http.send(request, limit)
        guard reply.status == 200 else {
            throw reply.status == 400 || reply.status == 401 ? DropboxFailure.incompleteGrant : DropboxFailure.apiStatus(reply.status)
        }
        guard reply.body.count <= limit, let grant = try? JSONDecoder().decode(TokenReply.self, from: reply.body),
              grant.token_type.lowercased() == "bearer", grant.team_id == nil, grant.id_token == nil,
              (1...86_400).contains(grant.expires_in),
              (1...4_096).contains(grant.access_token.utf8.count),
              grant.access_token.utf8.allSatisfy({ NativeOAuthPKCE.isUnreserved($0) || [43, 47, 61].contains($0) }) else {
            throw DropboxFailure.incompleteGrant
        }
        let scopes = grant.scope?.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let scopes, scopes.count == expected.count, Set(scopes) == Set(expected) else {
            throw DropboxFailure.incompleteGrant
        }
        return grant
    }

    private static func bindAccount(_ grant: TokenReply, appKey: String, allowingNewItems: Bool,
                                    allowingPersonalFolderCreation: Bool, personalFileAccess: DropboxPersonalFileAccess,
                                    allowingPersonalTextUpdates: Bool = false, access: DropboxAccess, http: DropboxHTTP) async throws -> Self {
        guard access == .appFolder ? !allowingPersonalFolderCreation && !personalFileAccess.allowsNewFiles && !allowingPersonalTextUpdates
                : !allowingNewItems else {
            throw DropboxFailure.incompleteGrant
        }
        let expires = ContinuousClock.now + .seconds(grant.expires_in)
        let client = Self(http: http, token: grant.access_token, expires: expires,
            account: Data(), accountDisplayName: nil, allowsNewItems: false, allowsPersonalFolderCreation: false,
            personalFileAccess: .disabled, allowsPersonalTextUpdates: false, rootNamespace: nil)
        let account: CurrentAccount = try await client.decode(.account, body: Data("null".utf8), maximum: 128 << 10)
        guard !account.disabled, DropboxEntry.validIdentifier(account.account_id, prefix: "dbid:"),
              grant.account_id.map({ $0 == account.account_id }) ?? true else { throw DropboxFailure.incompleteGrant }
        let fields: [String]
        let namespace: String?
        if access == .personalDropbox {
            guard let root = account.personalNamespace else { throw DropboxFailure.personalAccessUnavailable }
            namespace = root
            fields = ["Traverse Dropbox personal account v1", appKey, account.account_id, root]
        } else {
            namespace = nil
            fields = ["Traverse Dropbox account v1", appKey, account.account_id]
        }
        let accountBytes = Data(fields.joined(separator: "\0").utf8)
        return .init(http: http, token: grant.access_token, expires: expires,
            account: Data(SHA256.hash(data: accountBytes)), accountDisplayName: ConnectionNickname.normalized(account.name?.displayName),
            allowsNewItems: allowingNewItems,
            allowsPersonalFolderCreation: allowingPersonalFolderCreation, personalFileAccess: personalFileAccess,
            allowsPersonalTextUpdates: allowingPersonalTextUpdates, rootNamespace: namespace)
    }

    func list(_ folder: DropboxFolderLocation, forFolderDownload: Bool = false) async throws -> DropboxPage {
        guard folder.segments.count <= Self.maximumDepth else { throw DropboxFailure.responseLimit }
        let beganInUnsharedFolder = try await validate(folder)
        guard !forFolderDownload || beganInUnsharedFolder else { throw DropboxFailure.folderDownloadUnavailable }
        let opened = folder.segments.last?.fileID ?? ""
        let limit = forFolderDownload ? CloudFolderDownloadProducer.maximumFiles + CloudFolderDownloadProducer.maximumFolders + 1 : Self.pageLimit
        let arg = ListArgument(path: opened, limit: limit, include_mounted_folders: forFolderDownload,
            include_has_explicit_shared_members: forFolderDownload ? true : nil,
            include_non_downloadable_files: forFolderDownload ? true : nil)
        var response: ListReply = try await decode(.list, body: JSONEncoder().encode(arg), maximum: 2 << 20)
        var items: [DropboxItem] = []
        var incomplete = false
        var knownIDs: Set<String> = [], knownPaths: Set<String> = [], cursors: Set<String> = []
        let parent = folder.segments.last?.wirePath ?? ""
        let pageLimit = forFolderDownload ? 2 : Self.maximumPages
        for number in 1...pageLimit {
            try Task.checkCancellation()
            guard response.entries.count <= limit else { throw DropboxFailure.responseLimit }
            for entry in response.entries {
                guard let checked = DropboxEntry(entry), checked.parent.utf8.elementsEqual(parent.utf8) else {
                    incomplete = true
                    continue
                }
                guard knownIDs.insert(checked.id).inserted, knownPaths.insert(checked.wirePath).inserted else {
                    throw DropboxFailure.unexpectedReply
                }
                items.append(.init(checked, beneath: folder))
            }
            if !response.has_more { break }
            if forFolderDownload && items.count >= limit {
                incomplete = true
                break
            }
            guard (1...4_096).contains(response.cursor.utf8.count),
                  response.cursor.utf8.allSatisfy({ (33...126).contains($0) }),
                  cursors.insert(response.cursor).inserted else { throw DropboxFailure.unexpectedReply }
            if number == pageLimit {
                incomplete = true
                break
            }
            response = try await decode(.continueList, body: JSONEncoder().encode(["cursor": response.cursor]), maximum: 2 << 20)
        }
        let remainsUnshared = try await validate(folder)
        guard !forFolderDownload || remainsUnshared else { throw DropboxFailure.folderDownloadUnavailable }
        let path = (0...folder.segments.count).map {
            DropboxFolderLocation(connectionID: folder.connectionID, segments: Array(folder.segments.prefix($0)))
        }
        let allowsFolderFiles = allowsNewItems || personalFileAccess == .personalFolders
        let unshared = beganInUnsharedFolder && remainsUnshared ? DropboxPublicationFolder(folder) : nil
        let textParent = if allowsPersonalTextUpdates, let unshared,
                            unshared.isDirectChildOfRoot || DropboxPersonalTextAncestry(folder) != nil {
            unshared
        } else { nil as DropboxPublicationFolder? }
        return .init(id: UUID(), path: path, items: items, isIncomplete: incomplete, reconnectIdentity: reconnectIdentity,
            accountDisplayName: accountDisplayName, allowsNewItems: allowsNewItems, allowsPersonalFolderCreation: allowsPersonalFolderCreation,
            personalFileAccess: personalFileAccess, allowsPersonalTextUpdates: allowsPersonalTextUpdates, personalTextParent: textParent,
            nestedUploadFolder: allowsFolderFiles ? unshared : nil)
    }

    func deletedEntries(in folder: DropboxFolderLocation, pageID: UUID) async throws -> DropboxDeletedEntries {
        guard folder.segments.count <= Self.maximumDepth, try await validate(folder) else { throw DropboxFailure.accessDenied }
        let parent = folder.segments.last?.wirePath ?? ""
        let argument = ListArgument(path: folder.segments.last?.fileID ?? "", limit: Self.pageLimit,
            include_deleted: true, include_mounted_folders: false, include_has_explicit_shared_members: nil, include_non_downloadable_files: true)
        var response: ListReply = try await decode(.list, body: JSONEncoder().encode(argument), maximum: 2 << 20)
        var deleted: [Data: DropboxDeletedEntries.Item] = [:]
        var knownPaths = Set<Data>(), cursors = Set<String>()
        var incomplete = false
        for number in 1...4 {
            try Task.checkCancellation()
            guard response.entries.count <= Self.pageLimit else { throw DropboxFailure.responseLimit }
            for wire in response.entries {
                let removed = DropboxDeletedEntries.Item(wire, parent: parent)
                let live = DropboxEntry(wire)
                let path: String
                if let removed { path = removed.path }
                else if let live, live.parent.utf8.elementsEqual(parent.utf8) { path = live.wirePath }
                else { incomplete = true; continue }
                let key = Data(path.utf8)
                if !knownPaths.insert(key).inserted {
                    deleted.removeValue(forKey: key)
                    incomplete = true
                } else if let removed { deleted[key] = removed }
            }
            if !response.has_more { break }
            guard (1...4_096).contains(response.cursor.utf8.count), response.cursor.utf8.allSatisfy({ (33...126).contains($0) }),
                  cursors.insert(response.cursor).inserted else { throw DropboxFailure.unexpectedReply }
            if number == 4 { incomplete = true; break }
            response = try await decode(.continueList, body: JSONEncoder().encode(["cursor": response.cursor]), maximum: 2 << 20)
        }
        guard try await validate(folder) else { throw DropboxFailure.changed }
        return .init(items: deleted.values.sorted { $0.path.utf8.lexicographicallyPrecedes($1.path.utf8) }, isIncomplete: incomplete, pageID: pageID)
    }

    @discardableResult func validate(_ folder: DropboxFolderLocation) async throws -> Bool {
        var isUnshared = true
        for segment in folder.segments {
            let body = try JSONEncoder().encode(["path": segment.fileID])
            let observed: DropboxEntry.Wire = try await decode(.metadata, body: body, maximum: 256 << 10)
            guard let entry = DropboxEntry(observed), entry.isFolder,
                  entry.id == segment.fileID, entry.name.utf8.elementsEqual(segment.displayName.utf8),
                  entry.wirePath.utf8.elementsEqual(segment.wirePath.utf8) else { throw DropboxFailure.changed }
            isUnshared = isUnshared && !entry.hasSharingOrLock
        }
        return isUnshared
    }

    func observesEmptyFolder(_ folderID: String) async throws -> Bool {
        guard DropboxEntry.validIdentifier(folderID, prefix: "id:") else { throw DropboxFailure.changed }
        let argument = ListArgument(path: folderID, limit: 1, include_mounted_folders: true,
            include_has_explicit_shared_members: nil, include_non_downloadable_files: true)
        let result: ListReply = try await decode(.list, body: JSONEncoder().encode(argument), maximum: 64 << 10)
        return result.entries.isEmpty && !result.has_more
    }

    func checkUploadFolder(_ target: DropboxPublicationFolder?, in folder: DropboxFolderLocation) async throws {
        if target == nil {
            guard folder.isRoot else { throw DropboxFailure.changed }
            return
        }
        guard DropboxPublicationFolder(folder) == target, try await validate(folder) else { throw DropboxFailure.changed }
    }

    func checkAccountStorage() async throws -> DropboxStorageStatus {
        let report: SpaceReply = try await decode(.spaceUsage, body: nil, maximum: 16 << 10)
        switch report.allocation.tag {
        case "individual": return .personal(used: report.used, allocated: report.allocation.allocated)
        case "team":
            guard let teamUsage = report.allocation.used else { throw DropboxFailure.unexpectedReply }
            return .team(used: teamUsage, allocated: report.allocation.allocated)
        default: throw DropboxFailure.unexpectedReply
        }
    }

    func read(_ selected: DropboxEntry, in folder: DropboxFolderLocation, upTo limit: Int, requiringUnshared: Bool = false) async throws -> Data {
        guard selected.canReadFile(upTo: limit) else { throw DropboxFailure.unsupportedFile }
        try await recheckFile(selected, in: folder, requiringUnshared: requiringUnshared)
        let bytes = try await readVersionBytes(selected, upTo: limit)
        try await recheckFile(selected, in: folder, requiringUnshared: requiringUnshared)
        return bytes
    }

    /// This receives a checked revision. Callers must still validate its
    /// live listing and selected file or folder before and after the read.
    func readVersionBytes(_ selected: DropboxEntry, upTo limit: Int) async throws -> Data {
        guard selected.canReadFile(upTo: limit), let revision = selected.revision,
              let byteCount = selected.byteCount, let digest = selected.contentHash else { throw DropboxFailure.unsupportedFile }
        let response = try await http.send(downloadRequest(revision: revision), Int(byteCount))
        try checkDownloadReply(response, matching: selected, bytes: byteCount)
        guard response.body.count == byteCount, try DropboxContentHash.compute(response.body) == digest else { throw DropboxFailure.changed }
        try Task.checkCancellation()
        return response.body
    }

    /// Streaming equivalent of `readVersionBytes`. The caller verifies the
    /// current listing or revision catalog around the receive.
    func receiveVersion(_ selected: DropboxEntry, into spool: ProviderTransferSpool,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?) async throws {
        guard selected.canReadFile(upTo: DropboxSession.stagedDownloadSizes.upperBound), let revision = selected.revision,
              let byteCount = selected.byteCount, DropboxSession.stagedDownloadSizes.contains(Int(byteCount)),
              let expectedHash = selected.contentHash else { throw DropboxFailure.unsupportedFile }
        guard await current() else { throw DropboxFailure.changed }
        let length = Int(byteCount)
        let hash = DropboxContentHash.Stream()
        try await http.receive(downloadRequest(revision: revision), length, { response in
            try checkDownloadReply(response, matching: selected, bytes: byteCount)
        }, { chunk, offset in
            try await spool.append(chunk, offset: offset)
            try await hash.update(chunk)
            let received = offset + chunk.count
            if received == length || received >> 20 != offset >> 20 {
                guard await current() else { throw DropboxFailure.changed }
                await progress?(received, length)
            }
        })
        guard await current(), await hash.value() == expectedHash else { throw DropboxFailure.changed }
    }

    private func downloadRequest(revision: String) throws -> URLRequest {
        try Task.checkCancellation()
        guard ContinuousClock.now < expires else { throw DropboxFailure.disconnected }
        var request = URLRequest(url: DropboxEndpoint.download.url)
        request.httpMethod = "POST"
        setAuthorization(for: &request, endpoint: .download)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let argument = try JSONEncoder().encode(["path": "rev:" + revision])
        request.setValue(String(decoding: argument, as: UTF8.self), forHTTPHeaderField: "Dropbox-API-Arg")
        return request
    }

    private func checkDownloadReply(_ response: DropboxHTTP.Reply, matching selected: DropboxEntry, bytes: Int64) throws {
        if rootNamespace != nil && response.status == 422 { throw DropboxFailure.personalAccessUnavailable }
        guard response.status == 200 else { throw DropboxFailure.apiStatus(response.status) }
        guard response.contentRange == nil, response.contentLength.map({ Int64($0) == bytes }) != false,
              response.encoding.map({ $0.lowercased() == "identity" }) != false,
              let returned = response.fileMetadata, returned.utf8.count <= 32 << 10,
              let metadata = try? JSONDecoder().decode(DropboxEntry.Wire.self, from: Data(returned.utf8)),
              let exact = DropboxEntry(metadata, expecting: .file), selected.matchesFileVersion(exact) else { throw DropboxFailure.changed }
    }

    func recheckFile(_ selected: DropboxEntry, in folder: DropboxFolderLocation, requiringUnshared: Bool = false) async throws {
        let folderIsUnshared = try await validate(folder)
        let current: DropboxEntry? = if requiringUnshared { try await observed(selected.id, checkingExplicitMembers: true) }
            else { try await currentFile(selected.id) }
        guard let current, selected.matchesFileVersion(current),
              !requiringUnshared || folderIsUnshared && current.hasExplicitSharedMembers == false && !current.hasSharingOrLock
        else { throw DropboxFailure.changed }
    }

    private func currentFile(_ id: String) async throws -> DropboxEntry {
        let row: DropboxEntry.Wire = try await decode(.metadata, body: JSONEncoder().encode(["path": id]), maximum: 256 << 10)
        guard let file = DropboxEntry(row), !file.isFolder else { throw DropboxFailure.changed }
        return file
    }

    func decode<Value: Decodable>(_ endpoint: DropboxEndpoint, body: Data?, maximum: Int) async throws -> Value {
        let reply = try await self.request(endpoint, body: body, maximum: maximum)
        guard reply.status == 200 else { throw DropboxFailure.apiStatus(reply.status) }
        guard let decoded = try? JSONDecoder().decode(Value.self, from: reply.body) else { throw DropboxFailure.unexpectedReply }
        return decoded
    }

    func request(_ endpoint: DropboxEndpoint, body: Data?, maximum: Int,
                 argument: String? = nil, personalPublication: DropboxPublicationIntent? = nil) async throws -> DropboxHTTP.Reply {
        var request = try authorizedRequest(endpoint, argument: argument, sendingBody: body != nil,
            personalPublication: personalPublication)
        request.httpBody = body
        let reply = try await http.send(request, maximum)
        if rootNamespace != nil && endpoint.usesPathRoot && reply.status == 422 { throw DropboxFailure.personalAccessUnavailable }
        guard reply.body.count <= maximum else { throw DropboxFailure.responseLimit }
        try Task.checkCancellation()
        return reply
    }

    func authorizedRequest(_ endpoint: DropboxEndpoint, argument: String?, sendingBody: Bool,
                           personalPublication: DropboxPublicationIntent? = nil) throws -> URLRequest {
        try Task.checkCancellation()
        guard ContinuousClock.now < expires else { throw DropboxFailure.disconnected }
        if endpoint == .newFolder {
            guard allowsFolderCreation, account.count == 32 else { throw DropboxFailure.newItemsUnavailable }
        } else if endpoint == .upload || endpoint == .rename || endpoint == .trash {
            let personalUpload = endpoint == .upload && personalPublication.map {
                allowsPersonalFilePublication($0) || allowsPersonalTextUpdate($0)
            } == true
            let personalRenameOrTrash = (endpoint == .rename || endpoint == .trash) && personalFileAccess.allowsNewFiles
            guard allowsNewItems || personalUpload || personalRenameOrTrash, account.count == 32 else { throw DropboxFailure.newItemsUnavailable }
        }
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        if sendingBody {
            request.setValue(argument == nil ? "application/json" : "application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        if let argument { request.setValue(argument, forHTTPHeaderField: "Dropbox-API-Arg") }
        setAuthorization(for: &request, endpoint: endpoint)
        return request
    }

    func deliverStagedUpload(_ request: URLRequest, input: ProviderStagedUploadInput, maximum: Int) async throws -> DropboxHTTP.Reply {
        try Task.checkCancellation()
        guard ContinuousClock.now < expires else { throw DropboxFailure.disconnected }
        guard allowsNewItems, rootNamespace == nil, request.url == DropboxEndpoint.upload.url,
              request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token else { throw DropboxFailure.newItemsUnavailable }
        let reply = try await http.upload(request, input, maximum)
        guard reply.body.count <= maximum else { throw DropboxFailure.responseLimit }
        try Task.checkCancellation()
        return reply
    }

    private func setAuthorization(for request: inout URLRequest, endpoint: DropboxEndpoint) {
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        if let rootNamespace, endpoint.usesPathRoot {
            request.setValue(#"{".tag":"root","root":"\#(rootNamespace)"}"#, forHTTPHeaderField: "Dropbox-API-Path-Root")
        }
    }
}

struct DropboxEntry: Sendable {
    enum Kind: String, Sendable { case file, folder }
    struct Wire: Decodable {
        struct Present: Decodable {}
        struct Sharing: Decodable {
            private enum Key: String, CodingKey { case parent_shared_folder_id, read_only }
            let parentID: String?
            let readOnly: Bool?

            init(from decoder: any Decoder) {
                let values = try? decoder.container(keyedBy: Key.self)
                parentID = try? values?.decode(String.self, forKey: .parent_shared_folder_id)
                readOnly = try? values?.decode(Bool.self, forKey: .read_only)
            }
        }
        struct FileLock: Decodable {
            enum Key: String, CodingKey { case is_lockholder, lockholder_name, created }
            let details: DropboxFileLock?

            init(from decoder: any Decoder) {
                guard let container = try? decoder.container(keyedBy: Key.self) else { details = nil; return }
                let holder = (try? container.decode(String.self, forKey: .lockholder_name)).flatMap { value -> String? in
                    guard (1...256).contains(value.utf8.count), !value.trimmingCharacters(in: .whitespaces).isEmpty,
                          value.unicodeScalars.allSatisfy({
                              switch $0.properties.generalCategory {
                              case .control, .format, .lineSeparator, .paragraphSeparator: false
                              default: true
                              }
                          }) else { return nil }
                    return value
                }
                let created = (try? container.decode(String.self, forKey: .created)).flatMap { value -> Date? in
                    guard (20...32).contains(value.utf8.count), value.hasSuffix("Z") else { return nil }
                    return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
                        ?? (try? Date.ISO8601FormatStyle().parse(value))
                }
                details = .init(heldByYou: try? container.decode(Bool.self, forKey: .is_lockholder), holder: holder, createdAt: created)
            }
        }
        enum CodingKeys: String, CodingKey {
            case tag = ".tag"
            case name, id, path_lower, size, server_modified
            case rev, content_hash, is_downloadable, symlink_info, sharing_info, shared_folder_id, parent_shared_folder_id, file_lock_info, has_explicit_shared_members
        }
        let tag: String?
        let name: String?
        let id: String?
        let path_lower: String?
        let size: Int64?
        let server_modified: String?
        let rev: String?
        let content_hash: String?
        let is_downloadable: Bool?
        let symlink_info: Present?
        let sharing_info: Sharing?
        let shared_folder_id: String?
        let parent_shared_folder_id: String?
        let file_lock_info: FileLock?
        let has_explicit_shared_members: Bool?
    }

    let name: String
    let id: String
    let wirePath: String
    let parent: String
    let isFolder: Bool
    let byteCount: Int64?
    let modifiedAt: Date?
    let revision: String?
    let contentHash: String?
    let isDownloadable: Bool
    let hasSharingOrLock: Bool
    let hasExplicitSharedMembers: Bool?
    let fileLock: DropboxFileLock?
    let sharedFolder: DropboxFileSharingStatus.SharedFolder?
    var segment: DropboxFolderLocation.Segment { .init(id: id, name: name, path: wirePath) }

    init?(_ wire: Wire, expecting kind: Kind? = nil) {
        let tag = wire.tag == nil ? kind : wire.tag.flatMap(Kind.init(rawValue:))
        guard let tag, kind == nil || kind == tag, let name = wire.name, Self.validName(name),
              tag != .folder || wire.symlink_info == nil,
              let id = wire.id, Self.validIdentifier(id, prefix: "id:"),
              let path = wire.path_lower, path.hasPrefix("/"), path.utf8.count <= 4_096 else { return nil }
        let parts = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard (1...16).contains(parts.count), parts.allSatisfy({ Self.validName(String($0)) }),
              wire.size.map({ $0 >= 0 }) ?? true else { return nil }
        self.name = name
        self.id = id
        wirePath = path
        parent = parts.count > 1 ? "/" + parts.dropLast().joined(separator: "/") : ""
        isFolder = tag == .folder
        byteCount = isFolder ? nil : wire.size
        let style = Date.ISO8601FormatStyle()
        modifiedAt = wire.server_modified.flatMap { try? style.parse($0) }
        revision = wire.rev.flatMap { Self.validRevision($0) ? $0 : nil }
        contentHash = wire.content_hash.flatMap { Self.validDigest($0) ? $0 : nil }
        // FileMetadata defines is_downloadable as true when omitted.
        isDownloadable = !isFolder && wire.is_downloadable != false && wire.symlink_info == nil
        hasSharingOrLock = wire.sharing_info != nil || wire.shared_folder_id != nil || wire.parent_shared_folder_id != nil
            || wire.file_lock_info != nil || wire.has_explicit_shared_members == true
        hasExplicitSharedMembers = wire.has_explicit_shared_members
        fileLock = isFolder ? nil : wire.file_lock_info?.details
        if !isFolder, let sharing = wire.sharing_info, let parent = sharing.parentID,
           (1...128).contains(parent.utf8.count), parent.utf8.allSatisfy({
               (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 58, 95].contains($0)
           }) {
            sharedFolder = sharing.readOnly == true ? .readOnly : .shared
        } else { sharedFolder = nil }
    }

    var hasWritableFileShape: Bool {
        isDownloadable && !hasSharingOrLock && byteCount != nil
            && revision != nil && contentHash != nil && DropboxPublicationIntent.validName(name)
            && DropboxPublicationIntent.matchesName(wirePath, parent + "/" + name)
    }

    func isWritableFile(in folder: DropboxPublicationFolder?) -> Bool {
        parent.utf8.elementsEqual((folder?.wirePath ?? "").utf8) && hasWritableFileShape
    }

    var hasWritableFolderShape: Bool {
        isFolder && !hasSharingOrLock && revision == nil && contentHash == nil && DropboxPublicationIntent.validName(name)
            && DropboxPublicationIntent.matchesName(wirePath, parent + "/" + name)
    }

    var canDuplicateData: Bool {
        !hasSharingOrLock && canReadFile(upTo: DropboxUploadSelection.maximumBytes) && (byteCount ?? 0) > 0
    }

    func canReadFile(upTo limit: Int) -> Bool {
        isDownloadable && byteCount.map { (0...Int64(limit)).contains($0) } == true && revision != nil && contentHash != nil
    }

    func matchesFileVersion(_ other: Self) -> Bool {
        isDownloadable && other.isDownloadable && id == other.id
            && wirePath.utf8.elementsEqual(other.wirePath.utf8) && name.utf8.elementsEqual(other.name.utf8)
            && revision != nil && revision == other.revision && contentHash != nil && contentHash == other.contentHash
            && byteCount != nil && byteCount == other.byteCount
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (97...102).contains(byte)
    }

    static func validRevision(_ value: String) -> Bool {
        (9...128).contains(value.utf8.count) && value.utf8.allSatisfy(isHex)
    }

    static func validDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy(isHex)
    }

    static func validIdentifier(_ id: String, prefix: String) -> Bool {
        id.hasPrefix(prefix) && id.utf8.count > prefix.utf8.count && id.utf8.count <= 256 &&
            id.dropFirst(prefix.count).utf8.allSatisfy(NativeOAuthPKCE.isUnreserved)
    }

    private static func validName(_ value: String) -> Bool {
        (1...1_024).contains(value.utf8.count) && value != "." && value != ".." && !value.contains("/") && !value.contains("\\")
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}

enum DropboxContentHash {
    static func compute(_ body: Data) throws -> String {
        var hash = Blocks()
        try hash.update(body)
        return hash.value()
    }

    static func compute(_ body: ProviderStagedTransferBody, check: () throws -> Void) throws -> String {
        var hash = Blocks()
        try body.readChunks(check: check) { bytes, _ in try hash.update(bytes) }
        return hash.value()
    }

    actor Stream {
        private var hash = Blocks()
        func update(_ bytes: Data) throws { try hash.update(bytes) }
        func value() -> String { hash.value() }
    }

    private struct Blocks {
        private static let blockBytes = 4 << 20
        private var overall = SHA256()
        private var block = SHA256()
        private var partial = 0

        mutating func update(_ body: Data) throws {
            var offset = body.startIndex
            while offset < body.endIndex {
                try Task.checkCancellation()
                let count = min(Self.blockBytes - partial, body.endIndex - offset)
                block.update(data: body[offset..<(offset + count)])
                partial += count
                offset += count
                if partial == Self.blockBytes {
                    overall.update(data: Data(block.finalize()))
                    block = SHA256()
                    partial = 0
                }
            }
        }

        func value() -> String {
            var result = overall
            if partial > 0 { result.update(data: Data(block.finalize())) }
            return result.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }
}
