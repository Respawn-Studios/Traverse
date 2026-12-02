import CryptoKit
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
import Foundation

/// Checked read sources accepted by OneDrive's new-file publication path.
@_spi(ApplicationOwnership)
public enum OneDriveConnectedCopy: Sendable {
    case dropbox(DropboxCopySource)
    case webDAV(WebDAVCopySource)
    case oneDrive(OneDrivePaneCopySource)
    case googleDrive(GoogleDriveOneDriveFileCopy)

    public var providerName: String {
        switch self {
        case .dropbox: "Dropbox"
        case .webDAV(let source): source.providerName
        case .oneDrive: "OneDrive"
        case .googleDrive: "Google Drive"
        }
    }

    fileprivate func read(confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        switch self {
        case .dropbox(let source):
            let bytes = try await source.read()
            guard bytes.count == source.byteCount else { throw DropboxFailure.changed }
            return bytes
        case .webDAV(let source):
            let bytes = try await source.read()
            guard bytes.count == source.byteCount else { throw WebDAVFailure.changed }
            return bytes
        case .oneDrive(let source):
            return try await source.session.readCopySource(source.item, in: source.page,
                maximum: OneDriveUploadSelection.maximumBytes, requiringUnshared: true)
        case .googleDrive(let source):
            guard let body = try await source.check(true, current) else { throw GoogleDriveFailure.changed }
            return body
        }
    }

    fileprivate func revalidate(confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        switch self {
        case .dropbox(let source): try await source.revalidate()
        case .webDAV(let source): try await source.revalidate()
        case .oneDrive(let source):
            try await source.session.revalidateCopySource(source.item, in: source.page, requiringUnshared: true)
        case .googleDrive(let source): _ = try await source.check(false, current)
        }
    }
}

@_spi(ApplicationOwnership)
public enum OneDriveSpecialFolder: String, CaseIterable, Sendable {
    case documents, photos, cameraRoll = "cameraroll", music

    public var title: String {
        switch self {
        case .documents: "Documents"
        case .photos: "Photos"
        case .cameraRoll: "Camera Roll"
        case .music: "Music"
        }
    }
}

@_spi(ApplicationOwnership)
public struct OneDriveItem: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let name: String
    public let isFolder: Bool
    public let byteCount: Int64?
    public let modifiedAt: Date?
    public let containingPath: String?
    public var reportedChildCount: Int? { isFolder && !entry.isPending ? entry.childCount : nil }
    let folder: OneDriveFolderLocation?
    fileprivate let searchParent: OneDriveFolderLocation?
    private let connectionID: UUID
    fileprivate let entry: OneDriveGraph.Item
    public var canDownload: Bool { searchParent == nil && entry.witness != nil }
    public var requiresDownloadStaging: Bool { searchParent == nil && entry.stagedWitness != nil }
    public var canReadText: Bool { searchParent == nil && entry.witness.map { $0.length <= OneDriveSession.maximumTextBytes } == true }
    public var canRestoreEarlierVersion: Bool {
        canRename && entry.witness.map { (1...OneDriveSession.maximumVersionRestoreBytes).contains($0.length) } == true
    }
    public var canPreviewImage: Bool {
        canDownload && CloudRasterSnapshot.supports(name, byteCount: byteCount) || previewsProviderThumbnail
    }
    public var previewsProviderThumbnail: Bool {
        requiresDownloadStaging && !entry.isPending && ArchiveImagePreview.supportsFilename(name)
    }
    public var canRename: Bool { searchParent == nil && entry.canRename }
    public var canDuplicate: Bool { searchParent == nil && entry.canDuplicateData }
    public var canCopyWithinOneDrive: Bool {
        searchParent == nil && (entry.canDuplicateData || entry.stagedCopyLength != nil)
    }
    public var canCopyToDropbox: Bool {
        searchParent == nil && entry.witness.map { $0.length <= DropboxUploadSelection.maximumBytes } == true
    }
    public var canCopyToNextcloud: Bool {
        canDuplicate && entry.witness.map { $0.length <= NextcloudUploadSource.maximumBytes } == true
    }
    public func matchesOriginalForComparison(_ original: Self) -> Bool {
        connectionID == original.connectionID && entry.id == original.entry.id
            && name.utf8.elementsEqual(original.name.utf8) && canReadText && original.canReadText
    }
    public func matchesRenamedItem(from original: OneDriveItem) -> Bool {
        guard connectionID == original.connectionID, canRename, original.canRename,
              let previous = original.entry.renameRevision else { return false }
        return entry.matchesRenamedRevision(previous)
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    fileprivate init(_ item: OneDriveGraph.Item, in location: OneDriveFolderLocation, isSearchResult: Bool = false) {
        id = UUID()
        name = item.name
        isFolder = item.isFolder
        byteCount = item.isFolder ? nil : item.size
        modifiedAt = item.modifiedAt
        entry = item
        connectionID = location.connectionID
        searchParent = isSearchResult ? location : nil
        containingPath = isSearchResult ? (["OneDrive"] + location.segments.map(\.name)).joined(separator: " › ") : nil
        folder = item.isFolder && !isSearchResult ? .init(connectionID: location.connectionID,
            segments: location.segments + [.init(id: item.id, name: item.name)]) : nil
    }
}

@_spi(ApplicationOwnership)
public struct OneDrivePage: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let path: [OneDriveFolderLocation]
    public let items: [OneDriveItem]
    public let isIncomplete: Bool
    public let canCreateFolder: Bool
    public let reconnectIdentity: OneDriveReconnectIdentity
    public fileprivate(set) var accountDisplayName: String? = nil
    public fileprivate(set) var connectionNickname: String? = nil
    public fileprivate(set) var storageAtSignIn: OneDriveStorageStatus? = nil
    public var folder: OneDriveFolderLocation { path[path.count - 1] }
    public var canOpenCurrentFolderInNewTab: Bool { folder.nameSearch == nil }
    public var canUploadFolder: Bool {
        canCreateFolder && !isIncomplete && OneDrivePublicationIntent.supportsFolderUpload(folder)
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public func canReceiveFileCopy(from source: Self) -> Bool {
        canCreateFolder && !isIncomplete && !source.isIncomplete
            && folder.nameSearch == nil && source.folder.nameSearch == nil
            && reconnectIdentity == source.reconnectIdentity && folder.connectionID != source.folder.connectionID
            && folder.segments.last?.id != source.folder.segments.last?.id
    }

    public func canReceiveFileMove(_ item: OneDriveItem, from source: Self) -> Bool {
        canReceiveFileCopy(from: source) && source.canCreateFolder
            && OneDrivePublicationIntent.supportsMove(from: source.folder, to: folder)
            && source.items.contains { $0.id == item.id && !$0.isFolder && $0.canRename }
    }

    public func canReceiveFolderMove(_ item: OneDriveItem, from source: Self) -> Bool {
        guard canReceiveFileCopy(from: source), source.canCreateFolder,
              OneDrivePublicationIntent.supportsMove(from: source.folder, to: folder),
              let row = source.items.first(where: { $0.id == item.id }), row.entry.isEmptyMoveFolder,
              let child = source.folderTabSource(row)?.segments.last else { return false }
        return !folder.segments.contains { $0.id == child.id }
    }

    public func canDownloadFolder(_ item: OneDriveItem) -> Bool { folderDownloadSource(item) != nil }

    public func canDuplicateFolder(_ item: OneDriveItem) -> Bool { canUploadFolder && canDownloadFolder(item) }

    public func canCheckSharing(_ item: OneDriveItem) -> Bool { metadataSelection(item) != nil }
    public func canOpenInBrowser(_ item: OneDriveItem) -> Bool { metadataSelection(item) != nil }
    public func canCheckMediaDetails(_ item: OneDriveItem) -> Bool { metadataSelection(item)?.mediaKind != nil }
    public func canCompareChecksum(_ item: OneDriveItem) -> Bool { metadataSelection(item)?.witness != nil }

    fileprivate func metadataSelection(_ item: OneDriveItem) -> OneDriveGraph.Item? {
        guard folder.nameSearch == nil, let displayed = items.first(where: { $0.id == item.id }),
              displayed.entry.metadataTag != nil, !displayed.entry.isPending else { return nil }
        return displayed.entry
    }

    public func canReceiveFolderCopy(_ item: OneDriveItem, from source: Self) -> Bool {
        guard canUploadFolder, canReceiveFileCopy(from: source),
              let selectedFolderID = source.folderDownloadSource(item)?.location.segments.last?.id else { return false }
        return !folder.segments.contains { $0.id == selectedFolderID }
    }

    public func canOpenFolderInNewTab(_ item: OneDriveItem) -> Bool { folderTabSource(item) != nil }

    public func canUploadIntoFolder(_ item: OneDriveItem) -> Bool { childUploadFolder(item) != nil }

    fileprivate func childUploadFolder(_ item: OneDriveItem) -> (location: OneDriveFolderLocation, revision: OneDriveFolderRevision)? {
        guard canCreateFolder, !isIncomplete, let child = folderTabSource(item),
              OneDrivePublicationIntent.supports(child), let row = items.first(where: { $0.id == item.id }),
              !row.entry.isSharedOrPending, let revision = row.entry.folderRevision else { return nil }
        return (child, revision)
    }

    fileprivate func newTabFolder(for item: OneDriveItem?) -> OneDriveFolderLocation? {
        if let item { return folderTabSource(item) }
        return canOpenCurrentFolderInNewTab ? folder : nil
    }

    fileprivate func folderTabSource(_ item: OneDriveItem) -> OneDriveFolderLocation? {
        guard folder.nameSearch == nil, let child = items.first(where: { $0.id == item.id })?.folder,
              child.connectionID == folder.connectionID,
              child.segments.count == folder.segments.count + 1,
              child.segments.dropLast().elementsEqual(folder.segments) else { return nil }
        return child
    }

    fileprivate func folderDownloadSource(_ item: OneDriveItem) -> OneDriveFolderDownloadSnapshot.Folder? {
        guard folder.nameSearch == nil, !isIncomplete,
              let row = items.first(where: { $0.id == item.id }), !row.entry.isSharedOrPending,
              let child = row.folder, let revision = row.entry.folderRevision, child.connectionID == folder.connectionID,
              child.segments.count == folder.segments.count + 1,
              child.segments.dropLast().elementsEqual(folder.segments),
              DownloadTreeManifest.localName(Data(row.name.utf8)) != nil else { return nil }
        return .init(location: child, revision: revision)
    }
}

@_spi(ApplicationOwnership)
public struct OneDriveSharingSummary: Equatable, Sendable {
    public let count: Int
    public let canEdit: Int
    public let canRead: Int
    public let other: Int
    public let reportedInherited: Int
    public let reportedExpirations: Int
    public let firstReportedExpiration: Date?
    public let reportedPasswordProtection: Int
    public let hasMore: Bool
}

@_spi(ApplicationOwnership)
public struct OneDriveMediaDetails: Equatable, Sendable {
    public enum Kind: String, Sendable { case image, video, audio }
    public struct Dimensions: Equatable, Sendable {
        public let width: Int
        public let height: Int
    }
    public let kind: Kind
    public let dimensions: Dimensions?
    public let durationMilliseconds: Int?
    public let framesPerSecond: Double?
    public let captureDate: Date?
    public let artist: String?
    public let album: String?
}

@_spi(ApplicationOwnership)
public struct OneDriveFolderTab: Sendable, CustomReflectable {
    public let session: OneDriveSession
    public let page: OneDrivePage
    fileprivate let origin: UUID
    fileprivate let selection: UUID?
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public func matches(_ item: OneDriveItem?, from displayed: OneDrivePage) -> Bool {
        guard origin == displayed.id, selection == item?.id, let folder = displayed.newTabFolder(for: item) else { return false }
        return page.reconnectIdentity == displayed.reconnectIdentity && page.folder.connectionID != folder.connectionID
            && page.folder.segments == folder.segments && page.folder.nameSearch == nil
    }
}

@_spi(ApplicationOwnership)
public struct OneDriveFolderDownload: Sendable, CustomReflectable {
    fileprivate let pageID: UUID
    fileprivate let itemID: UUID
    fileprivate let snapshot: OneDriveFolderDownloadSnapshot

    public var name: String { snapshot.folders[0].location.name }
    public var fileCount: Int { snapshot.manifest.files }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// An unshared flat folder reviewed for an exact destination in the same drive.
@_spi(ApplicationOwnership)
public struct OneDriveFolderPaneCopy: Sendable, CustomReflectable {
    fileprivate enum Purpose: Sendable { case betweenPanes, duplicate }
    fileprivate let session: OneDriveSession
    fileprivate let page: OneDrivePage
    fileprivate let selected: OneDriveItem
    fileprivate let original: OneDriveFolderDownload
    fileprivate let files: [CloudUploadGroup.File<Int>]
    fileprivate let destinationPage: UUID
    fileprivate let purpose: Purpose

    public var name: String { original.name }
    public var fileNames: [String] { files.map(\.name) }
    public var byteCount: Int { Int(original.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    fileprivate func recheck(_ member: Int? = nil, before deadline: ContinuousClock.Instant,
                             confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        try await session.checkedPaneFolderSource(original, in: page, member: member, before: deadline, confirming: current)
    }
}

private struct OneDriveFolderRevision: Equatable, Sendable {
    let itemTag: String
    let contentTag: String

    init?(itemTag: String?, contentTag: String?) {
        guard let itemTag, let contentTag, OneDriveContentWitness.validTag(itemTag), OneDriveContentWitness.validTag(contentTag)
        else { return nil }
        self.itemTag = itemTag
        self.contentTag = contentTag
    }
}

private struct OneDriveFolderDownloadSnapshot: Sendable {
    struct Folder: Equatable, Sendable {
        let location: OneDriveFolderLocation
        let revision: OneDriveFolderRevision
    }

    struct File: Sendable {
        let entry: OneDriveGraph.Item
        let parent: Folder

        func matches(_ other: Self) -> Bool { parent == other.parent && entry.matchesVersion(other.entry) }
    }

    let manifest: DownloadTreeManifest
    let folders: [Folder]
    let files: [File]

    func matches(_ other: Self) -> Bool {
        manifest == other.manifest && folders == other.folders && files.count == other.files.count
            && zip(files, other.files).allSatisfy { $0.matches($1) }
    }
}

@_spi(ApplicationOwnership)
public struct OneDriveReconnectIdentity: Equatable, Sendable, CustomReflectable {
    fileprivate let account: Data
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

/// A file offered by a separate browser of the same Personal drive.
@_spi(ApplicationOwnership)
public struct OneDrivePaneCopySource: Sendable, CustomReflectable {
    fileprivate let session: OneDriveSession
    fileprivate let page: OneDrivePage
    fileprivate let item: OneDriveItem

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// One exact displayed file, read for a new Dropbox copy.
@_spi(ApplicationOwnership)
public struct OneDriveDropboxSource: Sendable, CustomReflectable {
    fileprivate let session: OneDriveSession
    fileprivate let page: OneDrivePage
    fileprivate let item: OneDriveItem

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    func read() async throws -> Data {
        try await session.readCopySource(item, in: page, maximum: DropboxUploadSelection.maximumBytes, requiringUnshared: false)
    }
    func revalidate() async throws { try await session.revalidateCopySource(item, in: page, requiringUnshared: false) }
}

/// One exact checked OneDrive file that can leave its unshared folder as data.
@_spi(ApplicationOwnership)
public struct OneDriveNextcloudSource: Sendable, CustomReflectable {
    fileprivate let session: OneDriveSession
    fileprivate let page: OneDrivePage
    fileprivate let item: OneDriveItem

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    func read() async throws -> Data {
        try await session.readCopySource(item, in: page, maximum: NextcloudUploadSource.maximumBytes, requiringUnshared: true)
    }
    func revalidate() async throws { try await session.revalidateCopySource(item, in: page, requiringUnshared: true) }
}

/// An exact OneDrive source reviewed for one writable My Drive page.
@_spi(ApplicationOwnership)
public struct OneDriveGoogleDriveCopy: Sendable, CustomReflectable {
    struct Subfolder: Sendable {
        let name: String
        let files: [CloudUploadGroup.File<Int>]
    }

    let destinationPage: UUID
    let destinationItem: String?
    public let name: String
    public let isFolder: Bool
    let files: [CloudUploadGroup.File<Int>]
    let subfolders: [Subfolder]
    let check: @Sendable (Int?, ContinuousClock.Instant, @escaping @MainActor @Sendable () -> Bool) async throws -> Data?

    public var containsSubfolders: Bool { !subfolders.isEmpty }
    var rootFiles: [CloudUploadGroup.File<Int>] {
        let nested = Set(subfolders.flatMap(\.files).map(\.source))
        return files.filter { !nested.contains($0.source) }
    }
    public var itemNames: [String] {
        rootFiles.map(\.name) + subfolders.flatMap { folder in
            [folder.name + "/"] + folder.files.map { folder.name + "/" + $0.name }
        }
    }
    public var byteCount: Int { files.reduce(0) { $0 + $1.bytes } }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct OneDriveStorageStatus: Sendable, Equatable {
    public enum State: String, Sendable { case normal, nearing, critical, exceeded }

    public let used: Int64?
    public let remaining: Int64?
    public let total: Int64?
    public let recycleBinBytes: Int64?
    public let state: State?
}

/// Session-bounded metadata browsing for a positively identified personal drive.
@_spi(ApplicationOwnership)
public actor OneDriveSession {
    public static let maximumTextBytes = 64 << 10
    public static let maximumVersionRestoreBytes = 4 << 20
    static let stagedDownloadSizes = (CloudDownloadProducer.maximumBufferedBytes + 1)...(256 << 20)
    public static func acceptsName(_ name: String) -> Bool { OneDrivePublicationIntent.validName(name) }
    public static func acceptsNameSearch(_ name: String) -> Bool { OneDriveGraph.filenameQuery(name) != nil }
    public static func acceptsRename(_ name: String, from original: String) -> Bool {
        acceptsName(name) && acceptsName(original) && !OneDrivePublicationIntent.matches(name, original)
    }

    private struct Request {
        let id: UUID
        let cancel: @Sendable () -> Void
        let drain: @Sendable () async -> Void
    }

    private let send: OneDriveGraph.Transport
    private let receive: OneDriveGraph.Stream
    private var pending: Request?
    private var generation = UUID()
    private var connection: (id: UUID, graph: OneDriveGraph)?
    private var page: OneDrivePage?
    private var unsavedSignIn: (clientID: String, grant: OneDriveSavedGrant)?

    private init(send: @escaping OneDriveGraph.Transport, receive: @escaping OneDriveGraph.Stream,
                 graph: OneDriveGraph, page: OneDrivePage) {
        self.send = send
        self.receive = receive
        connection = (page.folder.connectionID, graph)
        self.page = page
    }

    public init() {
        let transport = BoundedProviderHTTPS()
        receive = { request, length, verify, consume in
            guard let url = request.url, OneDriveGraph.isConsumerContentURL(url), request.httpMethod == "GET", request.httpBody == nil,
                  request.value(forHTTPHeaderField: "Authorization") == nil, request.value(forHTTPHeaderField: "Cookie") == nil,
                  request.value(forHTTPHeaderField: "Range") == nil else { throw OneDriveFailure.invalidConfiguration }
            do {
                let streaming = BoundedProviderHTTPS(resourceTimeout: length > 64 << 20 ? 300 : 120)
                try await streaming.receive(request, exactly: length, chunkBytes: ProviderTransferSpool.chunkBytes,
                    headers: ["Content-Encoding", "Content-Range", "Content-Length"], verify: verify, consume: consume)
            } catch let failure as BoundedProviderHTTPS.Failure { throw OneDriveGraph.transportFailure(failure) }
        }
        send = { request, limit in
            guard let url = request.url else { throw OneDriveFailure.invalidConfiguration }
            let statuses: Set<Int>
            let headers: [String]
            if url == OneDriveConsent.tokenEndpoint, request.httpMethod == "POST" {
                statuses = [200]
                headers = []
            } else if OneDriveGraph.isGraphURL(url), request.httpMethod == "GET", request.httpBody == nil {
                statuses = url.path.hasSuffix("/content") ? [] : [200]
                headers = ["Location"]
            } else if OneDriveGraph.isCreateFolderURL(url), request.httpMethod == "POST",
                      let body = request.httpBody, (1...4_096).contains(body.count) {
                statuses = [201, 409]
                headers = []
            } else if OneDriveGraph.isNewUploadSessionURL(url), request.httpMethod == "POST",
                      let body = request.httpBody, (1...4_096).contains(body.count) {
                statuses = [200, 409]
                headers = []
            } else if OneDriveGraph.isCreateEmptyTextRequest(request) {
                statuses = [201, 409]
                headers = []
            } else if OneDriveGraph.isRenameRequest(request) || OneDriveGraph.isMoveRequest(request) {
                statuses = [200, 409]
                headers = []
            } else if OneDriveGraph.isTrashRequest(request) || OneDriveGraph.isVersionRestoreRequest(request) {
                statuses = [204]
                headers = []
            } else if let uploadStatuses = OneDriveGraph.uploadStatuses(for: request) {
                statuses = uploadStatuses
                headers = []
            } else if OneDriveGraph.isConsumerContentURL(url), request.httpMethod == "GET", request.httpBody == nil,
                      request.value(forHTTPHeaderField: "Authorization") == nil, request.value(forHTTPHeaderField: "Cookie") == nil {
                statuses = [200]
                headers = ["Content-Encoding", "Content-Range"]
            } else { throw OneDriveFailure.invalidConfiguration }
            do {
                return try await transport.send(request, reading: statuses, limit: limit, headers: headers)
            } catch let failure as BoundedProviderHTTPS.Failure {
                throw OneDriveGraph.transportFailure(failure)
            }
        }
    }

    #if DEBUG
    @_spi(Qualification)
    public init(generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String])) {
        let generated: OneDriveGraph.Transport = { request, limit in
            let (status, body, headers) = try await generatedRequest(request, limit)
            return .init(status: status, headers: headers, body: body)
        }
        send = generated
        receive = { request, length, verify, consume in
            let reply = try await generated(request, length)
            try verify(reply)
            guard reply.body.count == length else { throw OneDriveFailure.unexpectedReply }
            for offset in stride(from: 0, to: length, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                let start = reply.body.startIndex + offset
                let end = min(start + ProviderTransferSpool.chunkBytes, reply.body.endIndex)
                try await consume(reply.body[start..<end], offset)
            }
        }
    }
    #endif

    public func connect(_ consent: OneDriveConsent, callback: URL, matching expected: OneDriveReconnectIdentity? = nil,
                        nickname: String? = nil) async throws -> OneDrivePage {
        guard connection == nil else { throw OneDriveFailure.changed }
        let tokenRequest = try consent.tokenRequest(for: callback)
        let root = OneDriveFolderLocation(connectionID: UUID(), segments: [])
        let (graph, listed, refresh) = try await run { [send] in
            let (graph, refresh) = try await OneDriveGraph.connect(tokenRequest: tokenRequest, allowsChanges: consent.allowsChanges,
                remembersSignIn: consent.remembersSignIn, send: send)
            guard expected.map({ $0.account == graph.account }) ?? true else { throw OneDriveFailure.reconnectAccountChanged }
            var listed = try await graph.list(root)
            listed.connectionNickname = ConnectionNickname.normalized(nickname)
            return (graph, listed, refresh)
        }
        try Task.checkCancellation()
        if let refresh {
            unsavedSignIn = (consent.clientID, .init(account: graph.account, refreshToken: refresh,
                allowsChanges: consent.allowsChanges, nickname: listed.connectionNickname))
        }
        connection = (root.connectionID, graph)
        page = listed
        return listed
    }

    @discardableResult public func rememberSignIn(in vault: OneDriveSavedSignIn, addingConnection: Bool = false)
        async throws -> OneDriveSavedSignIn.SavedShortcut {
        guard pending == nil, let signIn = unsavedSignIn, signIn.clientID == vault.clientID,
              connection?.graph.account == signIn.grant.account else { throw OneDriveFailure.savedSignInUnavailable }
        unsavedSignIn = nil
        return try await run { try await vault.remember(signIn.grant, addingConnection: addingConnection) }
    }

    public func connectSaved(from vault: OneDriveSavedSignIn, matching expected: OneDriveReconnectIdentity? = nil,
                             shortcut: OneDriveSavedSignIn.SavedShortcut? = nil, nickname: String? = nil) async throws -> OneDrivePage {
        guard connection == nil else { throw OneDriveFailure.changed }
        let root = OneDriveFolderLocation(connectionID: UUID(), segments: [])
        let (graph, listed) = try await run { [send] in
            let saved = try await vault.load(matching: shortcut)
            let grant = saved.grant
            guard expected.map({ $0.account == grant.account }) ?? true else { throw OneDriveFailure.reconnectAccountChanged }
            let request = grant.refreshRequest(clientID: vault.clientID)
            let (graph, refresh) = try await OneDriveGraph.connect(tokenRequest: request, allowsChanges: grant.allowsChanges,
                remembersSignIn: true, send: send)
            guard graph.account == grant.account, let refresh else { throw OneDriveFailure.savedAccountChanged }
            var listed = try await graph.list(root)
            listed.connectionNickname = ConnectionNickname.normalized(nickname) ?? grant.nickname
            try Task.checkCancellation()
            try await vault.rotate(saved, to: refresh, nickname: listed.connectionNickname)
            return (graph, listed)
        }
        try Task.checkCancellation()
        connection = (root.connectionID, graph)
        page = listed
        return listed
    }

    public func matchesSavedAccount(_ shortcut: OneDriveSavedSignIn.SavedShortcut, in vault: OneDriveSavedSignIn) async throws -> Bool {
        guard let connection else { return false }
        return try await run {
            let stored = try await vault.load(matching: shortcut)
            try Task.checkCancellation()
            return stored.grant.account == connection.graph.account && stored.grant.allowsChanges == connection.graph.allowsChanges
        }
    }

    public func list(_ folder: OneDriveFolderLocation) async throws -> OneDrivePage {
        guard let connection, connection.id == folder.connectionID else { throw OneDriveFailure.changed }
        let result = try await run {
            if let query = folder.nameSearch {
                let scope = OneDriveFolderLocation(connectionID: folder.connectionID, segments: folder.segments)
                return try await connection.graph.findNames(query, beneath: scope)
            }
            return try await connection.graph.list(folder)
        }
        page = result
        return result
    }

    public func openFolder(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDrivePage {
        guard let page, page.id == expected.id, let folder = page.items.first(where: { $0.id == item.id })?.folder else {
            throw OneDriveFailure.changed
        }
        return try await list(folder)
    }

    public func openFolderInNewTab(_ item: OneDriveItem?, in expected: OneDrivePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> OneDriveFolderTab {
        let (graph, displayed) = try checkedPage(expected)
        guard let folder = displayed.newTabFolder(for: item) else { throw OneDriveFailure.changed }
        let next = OneDriveFolderLocation(connectionID: UUID(), segments: folder.segments)
        let opened = try await run {
            guard await current() else { throw OneDriveFailure.changed }
            let contents = try await graph.list(next)
            guard await current() else { throw OneDriveFailure.changed }
            return contents
        }
        _ = try checkedPage(expected)
        let fork = OneDriveSession(send: send, receive: receive, graph: graph, page: opened)
        return .init(session: fork, page: opened, origin: displayed.id, selection: item?.id)
    }

    public func findNames(_ query: String, in expected: OneDrivePage) async throws -> OneDrivePage {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.folder.nameSearch == nil else { throw OneDriveFailure.changed }
        let results = try await run { try await graph.findNames(query, beneath: displayed.folder) }
        _ = try checkedPage(expected)
        page = results
        return results
    }

    public func openSpecialFolder(_ folder: OneDriveSpecialFolder, in expected: OneDrivePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> OneDrivePage {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.folder.nameSearch == nil else { throw OneDriveFailure.changed }
        let result = try await run {
            guard await current() else { throw OneDriveFailure.changed }
            let opened = try await graph.listSpecialFolder(folder, connectionID: displayed.folder.connectionID)
            guard await current() else { throw OneDriveFailure.changed }
            return opened
        }
        _ = try checkedPage(expected)
        page = result
        return result
    }

    public func openContainingFolder(_ result: OneDriveItem, in expected: OneDrivePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> (page: OneDrivePage, selectedID: UUID) {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.folder.nameSearch != nil, let selected = displayed.items.first(where: { $0.id == result.id }),
              let parent = selected.searchParent, parent.connectionID == displayed.folder.connectionID,
              parent.segments.starts(with: displayed.folder.segments) else { throw OneDriveFailure.changed }
        let opened = try await run {
            guard await current() else { throw OneDriveFailure.changed }
            let folder = try await graph.list(parent)
            guard let exact = folder.items.first(where: { $0.entry.id == selected.entry.id && $0.isFolder == selected.isFolder
                && $0.name.utf8.elementsEqual(selected.name.utf8) }), await current() else { throw OneDriveFailure.changed }
            return (page: folder, selectedID: exact.id)
        }
        _ = try checkedPage(expected)
        page = opened.page
        return opened
    }

    public func checkStorage(in expected: OneDrivePage) async throws -> OneDriveStorageStatus {
        guard let connection, connection.id == expected.folder.connectionID, page?.id == expected.id else {
            throw OneDriveFailure.changed
        }
        let report = try await run { try await connection.graph.checkStorage() }
        guard page?.id == expected.id else { throw OneDriveFailure.changed }
        return report
    }

    public func versionHistory(for item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDriveRevisionHistory {
        let (graph, file) = try checkedFile(item, in: expected, allowingStaging: true)
        let result = try await run { try await graph.priorVersions(of: file, in: expected.folder) }
        _ = try checkedFile(item, in: expected, allowingStaging: true)
        return .init(item: item, pageID: expected.id, currentVersion: result.current, versions: result.versions,
            isIncomplete: result.isIncomplete)
    }

    public func readTextVersion(_ id: UUID, from history: OneDriveRevisionHistory, in expected: OneDrivePage)
        async throws -> TextDocumentValue {
        try await readVersions(id, from: history, in: expected, includingCurrent: false).saved
    }

    public func compareTextVersion(_ id: UUID, from history: OneDriveRevisionHistory, in expected: OneDrivePage)
        async throws -> TextComparisonDocuments {
        let pair = try await readVersions(id, from: history, in: expected, includingCurrent: true)
        guard let current = pair.current else { throw OneDriveFailure.unsupportedText }
        return .init(left: pair.saved, right: current)
    }

    public func prepareVersionDownload(_ id: UUID, from history: OneDriveRevisionHistory, in expected: OneDrivePage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard history.pageID == expected.id, let version = history.versions.first(where: { $0.id == id && $0.canDownload })
        else { throw OneDriveFailure.changed }
        return try await prepareSelectedDownload(history.item, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, retaining: access, observing: nil,
            earlier: .init(version: version, current: history.currentVersion), stagingIn: stateDirectory,
            receivedBytes: receivedBytes, confirming: current)
    }

    private struct ReadVersions: Sendable {
        let saved: TextDocumentValue
        let current: TextDocumentValue?
    }

    private func readVersions(_ id: UUID, from history: OneDriveRevisionHistory, in expected: OneDrivePage,
                              includingCurrent: Bool) async throws -> ReadVersions {
        let (graph, file) = try checkedFile(history.item, in: expected, allowingStaging: true)
        guard history.pageID == expected.id, let version = history.versions.first(where: { $0.id == id }),
              version.canReadText, !includingCurrent || history.canCompare
        else { throw OneDriveFailure.changed }
        let result = try await run {
            try await graph.checkPriorVersion(version, current: history.currentVersion, of: file, in: expected.folder)
            let saved = try await graph.readPriorVersion(version, of: file)
            let current = if includingCurrent { try await graph.read(file, in: expected.folder, atMost: Self.maximumTextBytes) }
                else { nil as Data? }
            try await graph.checkPriorVersion(version, current: history.currentVersion, of: file, in: expected.folder)
            do {
                return try ReadVersions(saved: TextDocumentValue.original(saved), current: current.map(TextDocumentValue.original))
            } catch { throw OneDriveFailure.unsupportedText }
        }
        _ = try checkedFile(history.item, in: expected, allowingStaging: true)
        return result
    }

    public func createFolder(named name: String, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                             confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> OneDrivePublicationOutcome {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        return try await run {
            try await Self.createCheckedFolder(named: name, in: displayed.folder, graph: graph,
                history: history, confirming: current).outcome
        }
    }

    public func createEmptyTextFile(named name: String, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                                    confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> OneDrivePublicationOutcome {
        guard Self.acceptsName(name) else { throw FileOperationFailure.invalidRequest }
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        return try await run(deliveringSettlement: true) {
            let folder = displayed.folder
            let intent = OneDrivePublicationIntent(account: graph.account, newTextFile: name, in: folder)
            try await graph.validateNewItemSlot(name, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await graph.validateNewItemSlot(name, in: folder)
                guard await current() else { throw OneDriveFailure.changed }
                try Task.checkCancellation()
                submitted = true
                switch try await graph.submitEmptyText(intent, in: folder) {
                case .occupied:
                    guard try await graph.publicationState(intent, in: folder, compareBytes: false) != .nameVacant else {
                        return .needsReview
                    }
                    return await Self.retirePublication(receipt, in: history) ? .nameInUse : .stoppedWithLocalRecord
                case .accepted(let item):
                    guard try await graph.verifyNewFile(item, with: intent, bytes: Data(), in: folder) else { return .needsReview }
                    try Task.checkCancellation()
                    return await Self.retirePublication(receipt, in: history) ? .created : .createdWithLocalRecord
                }
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    private struct FolderPublication: Sendable {
        let outcome: OneDrivePublicationOutcome
        let item: OneDriveGraph.Item?

        init(_ outcome: OneDrivePublicationOutcome, item: OneDriveGraph.Item? = nil) {
            self.outcome = outcome
            self.item = item
        }
    }

    private static func createCheckedFolder(named name: String, in folder: OneDriveFolderLocation, graph: OneDriveGraph,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        revalidatingSource: (() async throws -> Void)? = nil) async throws -> FolderPublication {
        let intent = OneDrivePublicationIntent(account: graph.account, name: name, upload: nil, folder: folder)
        try await graph.validateNewItemSlot(intent.name, in: folder)
        let record = try await history.add(intent)
        var submitted = false
        do {
            try await revalidatingSource?()
            try await graph.validateNewItemSlot(intent.name, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            try Task.checkCancellation()
            submitted = true
            switch try await graph.submitFolder(intent, in: folder) {
            case .occupied:
                guard try await graph.publicationState(intent, in: folder) != .nameVacant else { return .init(.needsReview) }
                return .init(await Self.retirePublication(record, in: history) ? .nameInUse : .stoppedWithLocalRecord)
            case .accepted(let item):
                guard try await graph.verifyNewFolder(item, in: folder) else { return .init(.needsReview) }
                try Task.checkCancellation()
                return .init(await Self.retirePublication(record, in: history) ? .created : .createdWithLocalRecord, item: item)
            }
        } catch {
            if submitted { return .init(.needsReview) }
            guard await Self.retirePublication(record, in: history) else { return .init(.stoppedWithLocalRecord) }
            throw error
        }
    }

    public func uploadLocalFolder(_ source: OneDriveUploadFolder, named name: String, excluding roots: [URL], in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard displayed.canUploadFolder else { throw OneDriveFailure.changesUnavailable }
        return try await run(deliveringSettlement: true) {
            try await source.validate(excluding: roots)
            let created = try await Self.createCheckedFolder(named: name, in: displayed.folder, graph: graph, history: history, confirming: current)
            return await Self.uploadFolderContents(source.files, into: created, in: displayed.folder, graph: graph, history: history,
                confirming: current, reporting: progress) { .folderMember(source, $0, excluding: roots) }
        }
    }

    public func copyFolderFromNextcloud(_ source: NextcloudOneDriveFolderCopy, named name: String, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard displayed.canUploadFolder, source.folder.destinationPage == displayed.id else { throw OneDriveFailure.changed }
        let files = source.folder.files.enumerated().map { index, file in
            CloudUploadGroup.File(name: file.name, bytes: file.bytes, source: index)
        }
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let created = try await Self.createCheckedFolder(named: name, in: displayed.folder, graph: graph, history: history,
                confirming: current, revalidatingSource: { try await source.validate(before: deadline, confirming: current) })
            return await Self.uploadFolderContents(files, into: created, in: displayed.folder, graph: graph, history: history,
                confirming: current, reporting: progress) { .nextcloudFolderMember(source, $0, deadline) }
        }
    }

    public func copyFolderFromGoogleDrive(_ source: GoogleDriveOneDriveFolderCopy, named name: String, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard displayed.canUploadFolder, source.destinationPage == displayed.id,
              OneDrivePublicationIntent.supportsFolderUpload(displayed.folder, creatingLevels: source.containsSubfolders ? 2 : 1)
        else { throw OneDriveFailure.changed }
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let created = try await Self.createCheckedFolder(named: name, in: displayed.folder, graph: graph, history: history,
                confirming: current, revalidatingSource: { _ = try await source.check(nil, deadline, current) })
            return await Self.publishGoogleDriveContents(source, into: created, in: displayed.folder, graph: graph, history: history,
                before: deadline, confirming: current, reporting: progress)
        }
    }

    private static func publishGoogleDriveContents(_ source: GoogleDriveOneDriveFolderCopy, into created: FolderPublication,
        in destination: OneDriveFolderLocation, graph: OneDriveGraph, history: OneDrivePublicationHistory,
        before deadline: ContinuousClock.Instant, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async -> OneDriveFolderUploadReport {
        guard created.outcome == .created, let root = created.item else { return .init(folder: created.outcome, files: nil) }
        let rootLocation = OneDriveFolderLocation(connectionID: destination.connectionID,
            segments: destination.segments + [.init(id: root.id, name: root.name)])
        let total = source.itemCount
        var verified = 0
        func result(_ stop: CloudUploadGroupReport.Stop? = nil) -> OneDriveFolderUploadReport {
            .init(folder: .created, files: .init(verified: verified, total: total, stop: stop))
        }
        for directory in source.directories {
            let parent: OneDriveFolderLocation, folder: FolderPublication
            if let name = directory.name {
                let path = name + "/"
                do {
                    try Task.checkCancellation()
                    guard await current() else { throw CancellationError() }
                    await progress(verified, total)
                    parent = rootLocation
                    folder = try await createCheckedFolder(named: name, in: parent, graph: graph, history: history,
                        confirming: current, revalidatingSource: { _ = try await source.check(nil, deadline, current) })
                } catch {
                    if Task.isCancelled || error is CancellationError { return result(.cancelled) }
                    return result(.refused(name: path, reason: folderUploadFailureMessage(error)))
                }
                switch folder.outcome {
                case .created: verified += 1
                case .createdWithLocalRecord:
                    verified += 1
                    return result(.localRecord(name: path))
                case .needsReview: return result(.unconfirmed(name: path))
                case .stoppedWithLocalRecord: return result(.localRecord(name: path))
                case .nameInUse: return result(.refused(name: path, reason: OneDriveFailure.nameInUse.userMessage))
                }
            } else {
                parent = destination
                folder = created
            }
            let alreadyVerified = verified
            let uploaded = await uploadFolderContents(directory.files, into: folder, in: parent, graph: graph, history: history,
                confirming: current, reporting: { completed, _ in progress(alreadyVerified + completed, total) }) {
                    .googleDriveFolderMember(source, $0, deadline)
                }
            guard let files = uploaded.files else { return result(.unconfirmed(name: directory.name ?? root.name)) }
            verified += files.verified
            if let stop = files.stop {
                let prefix = directory.name.map { $0 + "/" } ?? ""
                switch stop {
                case .cancelled: return result(.cancelled)
                case .refused(let name, let reason): return result(.refused(name: prefix + name, reason: reason))
                case .unconfirmed(let name): return result(.unconfirmed(name: prefix + name))
                case .localRecord(let name): return result(.localRecord(name: prefix + name))
                }
            }
        }
        return result()
    }

    public func copyFolderBetweenOneDrivePanes(_ source: OneDriveFolderPaneCopy, named name: String, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard source.purpose == .betweenPanes, source.session !== self, source.destinationPage == displayed.id,
              displayed.canReceiveFolderCopy(source.selected, from: source.page) else { throw OneDriveFailure.changed }
        return try await publishFolderCopy(source, named: name, in: displayed.folder, graph: graph, history: history,
            confirming: current, reporting: progress)
    }

    public func duplicateFolder(_ source: OneDriveFolderPaneCopy, named name: String, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard source.purpose == .duplicate, source.destinationPage == displayed.id, source.page.id == displayed.id,
              source.page.reconnectIdentity == displayed.reconnectIdentity,
              displayed.canDuplicateFolder(source.selected) else { throw OneDriveFailure.changed }
        return try await publishFolderCopy(source, named: name, in: displayed.folder, graph: graph, history: history,
            confirming: current, reporting: progress)
    }

    private func publishFolderCopy(_ source: OneDriveFolderPaneCopy, named name: String, in target: OneDriveFolderLocation,
        graph: OneDriveGraph, history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> OneDriveFolderUploadReport {
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let created = try await Self.createCheckedFolder(named: name, in: target, graph: graph, history: history,
                confirming: current, revalidatingSource: { _ = try await source.recheck(before: deadline, confirming: current) })
            return await Self.uploadFolderContents(source.files, into: created, in: target, graph: graph, history: history,
                confirming: current, reporting: progress) { .oneDriveFolderMember(source, $0, deadline) }
        }
    }

    private static func uploadFolderContents<Source: Sendable>(_ files: [CloudUploadGroup.File<Source>], into created: FolderPublication,
        in parent: OneDriveFolderLocation, graph: OneDriveGraph, history: OneDrivePublicationHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @MainActor @Sendable (Int, Int) -> Void,
        using copySource: (Source) -> NewCopySource) async -> OneDriveFolderUploadReport {
        guard created.outcome == .created, let item = created.item else { return .init(folder: created.outcome, files: nil) }
        guard let first = files.first else { return .init(folder: .created, files: .init(verified: 0, total: 0, stop: nil)) }
        let report: CloudUploadGroupReport
        do {
            guard await current() else { throw CancellationError() }
            let child = OneDriveFolderLocation(connectionID: parent.connectionID, segments: parent.segments + [.init(id: item.id, name: item.name)])
            let checked = try await graph.list(child, maximumPages: 1)
            guard checked.canCreateFolder, !checked.isIncomplete, checked.items.isEmpty else { throw OneDriveFailure.changed }
            report = await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw CancellationError() }
                try await graph.validateNewItemSlot(file.name, in: child)
            }, reporting: progress, writing: { file in
                let outcome = try await Self.uploadCheckedCopy(copySource(file.source), named: file.name, in: child,
                    graph: graph, history: history, confirming: current)
                return try Self.groupOutcome(outcome)
            }, message: Self.folderUploadFailureMessage)
        } catch {
            let stop: CloudUploadGroupReport.Stop = if Task.isCancelled || error is CancellationError { .cancelled }
                else { .refused(name: first.name, reason: Self.folderUploadFailureMessage(error)) }
            report = .init(verified: 0, total: files.count, stop: stop)
        }
        return .init(folder: .created, files: report)
    }

    private static func folderUploadFailureMessage(_ error: Error) -> String {
        if let issue = error as? WebDAVFailure { return issue.userMessage }
        if let issue = error as? GoogleDriveFailure { return issue.userMessage }
        return (error as? OneDriveFailure ?? .unavailable).userMessage
    }

    public func uploadNewFile(_ source: OneDriveUploadSelection, named name: String, in expected: OneDrivePage,
                              excluding cloudRoots: [URL], history: OneDrivePublicationHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool = { true },
                              progress: (@MainActor @Sendable (OneDriveStagedUploadProgress) -> Void)? = nil)
        async throws -> OneDrivePublicationOutcome {
        guard source.byteCount > OneDriveUploadSelection.maximumBytes else {
            return try await uploadNewCopy(.local(source, excluding: cloudRoots), named: name, in: expected, history: history,
                confirming: current)
        }
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        let receive = self.receive
        return try await run(deliveringSettlement: true) {
            let folder = displayed.folder
            try await graph.validateNewItemSlot(name, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            let staged = try await history.stage(source, excluding: cloudRoots)
            return try await staged.publishing {
                try await Self.uploadStagedCopy($0, named: name, in: folder, graph: graph, history: history,
                    receiving: receive, validatingSource: { try await source.validate(excluding: cloudRoots) },
                    confirming: current, progress: progress)
            }
        }
    }

    public func uploadNewFile(_ source: OneDriveUploadSelection, named name: String, into child: OneDriveItem,
                              in expected: OneDrivePage, excluding cloudRoots: [URL], history: OneDrivePublicationHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDrivePublicationOutcome {
        let (graph, displayed) = try checkedPage(expected)
        guard Self.acceptsName(name), source.byteCount <= OneDriveUploadSelection.maximumBytes else {
            throw FileOperationFailure.invalidRequest
        }
        guard let target = displayed.childUploadFolder(child) else { throw OneDriveFailure.changed }
        return try await run(deliveringSettlement: true) {
            try await Self.uploadCheckedCopy(.local(source, excluding: cloudRoots), named: name, in: target.location,
                graph: graph, history: history, confirming: current, matchingFolderRevision: target.revision)
        }
    }

    public func duplicateFile(_ item: OneDriveItem, named name: String, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDrivePublicationOutcome {
        let (_, file) = try checkedFile(item, in: expected)
        guard file.canDuplicateData else { throw OneDriveFailure.unsupportedFile }
        return try await uploadNewCopy(.sameFolder(file), named: name, in: expected, history: history,
            deliveringSettlement: true, confirming: current)
    }

    public func copyEarlierVersion(_ id: UUID, from versions: OneDriveRevisionHistory, named name: String,
        in expected: OneDrivePage, history: OneDrivePublicationHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> OneDrivePublicationOutcome {
        let (_, file) = try checkedFile(versions.item, in: expected)
        guard versions.pageID == expected.id, let earlier = versions.versions.first(where: { $0.id == id }),
              earlier.canCopyToNewFile, file.canDuplicateData else { throw OneDriveFailure.changed }
        guard Self.acceptsRename(name, from: file.name) else { throw FileOperationFailure.invalidRequest }
        return try await uploadNewCopy(.earlierVersion(earlier, versions.currentVersion, file), named: name, in: expected,
            history: history, deliveringSettlement: true, confirming: current)
    }

    public func restoreEarlierVersion(_ id: UUID, from versions: OneDriveRevisionHistory, in expected: OneDrivePage,
        history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> OneDriveVersionRestoreOutcome {
        let (graph, file) = try checkedFile(versions.item, in: expected)
        let (_, displayed) = try checkedPage(expected)
        guard displayed.canCreateFolder, versions.canRestore else { throw OneDriveFailure.changesUnavailable }
        guard versions.pageID == displayed.id, let earlier = versions.versions.first(where: { $0.id == id && $0.canRestore })
        else { throw OneDriveFailure.changed }
        let folder = displayed.folder
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw OneDriveFailure.changed }
            let restore = try await graph.prepareVersionRestore(earlier, current: versions.currentVersion, of: file, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            let intent = OneDrivePublicationIntent(account: graph.account, restoring: restore, in: folder)
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await graph.checkPriorVersion(earlier, current: restore.current, of: file, in: folder, requiringUnshared: true)
                guard await current() else { throw OneDriveFailure.changed }
                try Task.checkCancellation()
                submitted = true
                try await graph.submitVersionRestore(intent, in: folder)
                guard try await graph.versionRestoreState(intent, in: folder) == .earlierVersionRestored else { return .needsReview }
                return await Self.retirePublication(receipt, in: history) ? .restored : .restoredWithLocalRecord
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func publishTextCopy(_ contents: TextDocumentValue, named name: String, in expected: OneDrivePage,
                                history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> OneDrivePublicationOutcome {
        guard (1...Self.maximumTextBytes).contains(contents.encoded.count) else { throw OneDriveFailure.invalidDraft }
        return try await uploadNewCopy(.draft(contents), named: name, in: expected, history: history,
            deliveringSettlement: true, confirming: current)
    }

    public func dropboxCopySource(_ item: OneDriveItem, in expected: OneDrivePage) throws -> OneDriveDropboxSource {
        let (_, selected) = try checkedFile(item, in: expected)
        guard let witness = selected.witness, witness.length <= DropboxUploadSelection.maximumBytes else {
            throw OneDriveFailure.unsupportedFile
        }
        return .init(session: self, page: expected, item: item)
    }

    public func nextcloudCopySource(_ item: OneDriveItem, in expected: OneDrivePage) throws -> OneDriveNextcloudSource {
        let (_, file) = try checkedFile(item, in: expected)
        guard file.canDuplicateData, file.witness.map({ $0.length <= NextcloudUploadSource.maximumBytes }) == true
        else { throw OneDriveFailure.unsupportedFile }
        return .init(session: self, page: expected, item: item)
    }

    public func oneDrivePaneCopySource(_ item: OneDriveItem, in expected: OneDrivePage) throws -> OneDrivePaneCopySource {
        let (_, file) = try checkedFile(item, in: expected, allowingStaging: true)
        guard !expected.isIncomplete, file.canDuplicateData || file.stagedCopyLength != nil else { throw OneDriveFailure.unsupportedFile }
        return .init(session: self, page: expected, item: item)
    }

    fileprivate func readCopySource(_ item: OneDriveItem, in page: OneDrivePage, maximum: Int, requiringUnshared: Bool) async throws -> Data {
        let (graph, file) = try checkedFile(item, in: page)
        let bytes = try await run {
            try await graph.read(file, in: page.folder, atMost: maximum, requiringUnshared: requiringUnshared)
        }
        _ = try checkedFile(item, in: page)
        return bytes
    }

    fileprivate func revalidateCopySource(_ item: OneDriveItem, in page: OneDrivePage, requiringUnshared: Bool, allowingStaging: Bool = false)
        async throws {
        let (graph, file) = try checkedFile(item, in: page, allowingStaging: allowingStaging)
        try await run {
            try await graph.checkSelectedItem(file, in: page.folder, requiringUnshared: requiringUnshared,
                stagedDownload: allowingStaging && file.stagedWitness != nil)
        }
        _ = try checkedFile(item, in: page, allowingStaging: allowingStaging)
    }

    private func receivePaneCopy(_ source: OneDrivePaneCopySource, into spool: ProviderTransferSpool,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        progress: (@MainActor @Sendable (OneDriveStagedUploadProgress) -> Void)?) async throws {
        let (graph, file) = try checkedFile(source.item, in: source.page, allowingStaging: true)
        guard file.stagedCopyLength != nil else { throw OneDriveFailure.unsupportedFile }
        try await run { [receive] in
            try await graph.receiveCheckedFile(file, in: source.page.folder, stagedDownload: file.stagedWitness != nil,
                requiringUnshared: true, receiving: receive, confirming: current, progress: { received, total in
                    await progress?(.receiving(received, total: total))
                }) { try await spool.append($0, offset: $1) }
        }
        _ = try checkedFile(source.item, in: source.page, allowingStaging: true)
    }

    public func copyFromConnectedFolder(_ source: OneDriveConnectedCopy, named name: String, in expected: OneDrivePage,
                                        into child: OneDriveItem? = nil,
                                        history: OneDrivePublicationHistory,
                                        progress: (@MainActor @Sendable (OneDriveStagedUploadProgress) -> Void)? = nil,
                                        confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> OneDrivePublicationOutcome {
        if case .googleDrive(let selected) = source {
            guard selected.destinationPage == expected.id, selected.destinationItem == child?.id else { throw OneDriveFailure.changed }
        } else if child != nil {
            throw OneDriveFailure.changed
        }
        if let child {
            let (graph, displayed) = try checkedPage(expected)
            guard Self.acceptsName(name), let target = displayed.childUploadFolder(child) else { throw OneDriveFailure.changed }
            return try await run(deliveringSettlement: true) {
                try await Self.uploadCheckedCopy(.connected(source), named: name, in: target.location,
                    graph: graph, history: history, confirming: current, matchingFolderRevision: target.revision)
            }
        }
        if case .oneDrive(let selected) = source {
            let (_, displayed) = try checkedPage(expected)
            guard selected.session !== self, displayed.canReceiveFileCopy(from: selected.page) else { throw OneDriveFailure.changed }
            if let length = selected.item.entry.stagedCopyLength {
                let (graph, target) = try checkedNewItem(name, in: expected)
                let folder = target.folder
                return try await run(deliveringSettlement: true) { [receive] in
                    try await graph.validateNewItemSlot(name, in: folder)
                    guard await current() else { throw OneDriveFailure.changed }
                    let staged = try await history.stageCopy(length: length) {
                        try await selected.session.receivePaneCopy(selected, into: $0, confirming: current, progress: progress)
                    }
                    return try await staged.publishing {
                        try await Self.uploadStagedCopy($0, named: name, in: folder, from: selected.item.entry.id,
                            graph: graph, history: history, receiving: receive, validatingSource: {
                                try await selected.session.revalidateCopySource(selected.item, in: selected.page,
                                    requiringUnshared: true, allowingStaging: true)
                            }, confirming: current, progress: progress)
                    }
                }
            }
        }
        return try await uploadNewCopy(.connected(source), named: name, in: expected, history: history,
            deliveringSettlement: true, confirming: current)
    }

    public func uploadNewFiles(_ sources: [OneDriveUploadSelection], excluding cloudRoots: [URL], in expected: OneDrivePage,
                               history: OneDrivePublicationHistory,
                               confirming current: @escaping @MainActor @Sendable () -> Bool,
                               reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> CloudUploadGroupReport {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.canCreateFolder else { throw OneDriveFailure.changesUnavailable }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        guard CloudUploadGroup.valid(files, acceptsName: Self.acceptsName, matches: OneDrivePublicationIntent.matches)
        else { throw OneDriveFailure.invalidUploadGroup }
        return try await run(deliveringSettlement: true) {
            await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw OneDriveFailure.changed }
                guard !displayed.items.contains(where: { OneDrivePublicationIntent.matches($0.name, file.name) })
                else { throw OneDriveFailure.nameInUse }
                try await graph.validateNewItemSlot(file.name, in: displayed.folder)
                try await file.source.validate(excluding: cloudRoots)
            }, reporting: progress, writing: { file in
                let outcome = try await Self.uploadCheckedCopy(.local(file.source, excluding: cloudRoots), named: file.name,
                    in: displayed.folder, graph: graph, history: history, confirming: current)
                return try Self.groupOutcome(outcome)
            }, message: { ($0 as? OneDriveFailure ?? .unavailable).userMessage })
        }
    }

    private static func groupOutcome(_ outcome: OneDrivePublicationOutcome) throws -> CloudUploadGroup.Outcome {
        switch outcome {
        case .created: return .verified
        case .createdWithLocalRecord: return .verifiedWithRecord
        case .nameInUse: throw OneDriveFailure.nameInUse
        case .needsReview: return .unconfirmed
        case .stoppedWithLocalRecord: return .stoppedWithRecord
        }
    }

    private enum NewCopySource: Sendable {
        case local(OneDriveUploadSelection, excluding: [URL])
        case folderMember(OneDriveUploadFolder, ResidentLocalFileSource, excluding: [URL])
        case nextcloudFolderMember(NextcloudOneDriveFolderCopy, Int, ContinuousClock.Instant)
        case googleDriveFolderMember(GoogleDriveOneDriveFolderCopy, Int, ContinuousClock.Instant)
        case oneDriveFolderMember(OneDriveFolderPaneCopy, Int, ContinuousClock.Instant)
        case connected(OneDriveConnectedCopy)
        case draft(TextDocumentValue)
        case sameFolder(OneDriveGraph.Item)
        case earlierVersion(OneDrivePriorVersion, OneDriveVersionMetadata, OneDriveGraph.Item)

        var originalFile: OneDriveGraph.Item? {
            switch self {
            case .sameFolder(let file), .earlierVersion(_, _, let file): file
            default: nil
            }
        }

        func recheckOriginal(in folder: OneDriveFolderLocation, with graph: OneDriveGraph) async throws {
            switch self {
            case .sameFolder(let file):
                try await graph.checkSelectedItem(file, in: folder, requiringUnshared: true)
            case .earlierVersion(let earlier, let current, let file):
                try await graph.checkPriorVersion(earlier, current: current, of: file, in: folder, requiringUnshared: true)
            default: break
            }
        }

        func read(from graph: OneDriveGraph, in folder: OneDriveFolderLocation,
                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
            switch self {
            case .local(let source, let roots):
                let bytes = try await source.read(excluding: roots)
                guard bytes.count == source.byteCount else { throw OneDriveFailure.localUploadChanged }
                return bytes
            case .folderMember(let folder, let file, let roots):
                let bytes = try await folder.read(file, excluding: roots)
                guard bytes.count == file.byteCount else { throw OneDriveFailure.localUploadChanged }
                return bytes
            case .nextcloudFolderMember(let source, let index, let deadline):
                return try await source.readFile(at: index, before: deadline, confirming: current)
            case .googleDriveFolderMember(let source, let index, let deadline):
                guard let body = try await source.check(index, deadline, current) else { throw GoogleDriveFailure.changed }
                return body
            case .oneDriveFolderMember(let source, let index, let deadline):
                guard let contents = try await source.recheck(index, before: deadline, confirming: current)
                else { throw OneDriveFailure.changed }
                return contents
            case .connected(let source): return try await source.read(confirming: current)
            case .draft(let contents):
                return contents.encoded
            case .sameFolder(let file):
                return try await graph.read(file, in: folder, atMost: OneDriveUploadSelection.maximumBytes, requiringUnshared: true)
            case .earlierVersion(let earlier, _, let file):
                try await recheckOriginal(in: folder, with: graph)
                let body = try await graph.readPriorVersion(earlier, of: file, upTo: OneDriveUploadSelection.maximumBytes)
                try await recheckOriginal(in: folder, with: graph)
                return body
            }
        }
    }

    private func uploadNewCopy(_ source: NewCopySource, named name: String, in expected: OneDrivePage,
                               history: OneDrivePublicationHistory, deliveringSettlement: Bool = false,
                               confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> OneDrivePublicationOutcome {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        return try await run(deliveringSettlement: deliveringSettlement) {
            try await Self.uploadCheckedCopy(source, named: name, in: displayed.folder, graph: graph,
                history: history, confirming: current)
        }
    }

    private static func uploadCheckedCopy(_ source: NewCopySource, named name: String, in folder: OneDriveFolderLocation,
                                          graph: OneDriveGraph, history: OneDrivePublicationHistory,
                                          confirming current: @escaping @MainActor @Sendable () -> Bool,
                                          matchingFolderRevision: OneDriveFolderRevision? = nil) async throws -> OneDrivePublicationOutcome {
        try await graph.validateNewItemSlot(name, in: folder, matchingRevision: matchingFolderRevision)
        guard await current() else { throw OneDriveFailure.changed }
        let bytes = try await source.read(from: graph, in: folder, confirming: current)
        let upload = try OneDriveUploadFingerprint(bytes)
        let intent = OneDrivePublicationIntent(account: graph.account, name: name, upload: upload, folder: folder)
        let record = try await history.add(intent)
        var submitted = false
        do {
            try await graph.validateNewItemSlot(name, in: folder, matchingRevision: matchingFolderRevision)
            guard await current() else { throw OneDriveFailure.changed }
            let address = try await graph.beginNewUpload(intent, in: folder)
            switch source {
            case .local(let source, let roots):
                try await graph.validateNewItemSlot(name, in: folder, matchingRevision: matchingFolderRevision)
                guard await current() else { throw OneDriveFailure.changed }
                try await source.validate(excluding: roots)
            case .folderMember(let source, _, let roots):
                try await graph.validateNewItemSlot(name, in: folder)
                guard await current() else { throw OneDriveFailure.changed }
                try await source.validate(excluding: roots)
            case .connected(let source):
                guard await current() else { throw OneDriveFailure.changed }
                try await source.revalidate(confirming: current)
                try await graph.validateNewItemSlot(name, in: folder, matchingRevision: matchingFolderRevision)
            case .nextcloudFolderMember(let source, _, let deadline):
                try await source.validate(before: deadline, confirming: current)
                try await graph.validateNewItemSlot(name, in: folder)
            case .googleDriveFolderMember(let source, _, let deadline):
                _ = try await source.check(nil, deadline, current)
                try await graph.validateNewItemSlot(name, in: folder)
            case .oneDriveFolderMember(let source, _, let deadline):
                _ = try await source.recheck(before: deadline, confirming: current)
                try await graph.validateNewItemSlot(name, in: folder)
            case .draft:
                try await graph.validateNewItemSlot(name, in: folder)
            case .sameFolder, .earlierVersion:
                try await graph.validateNewItemSlot(name, in: folder)
                guard await current() else { throw OneDriveFailure.changed }
                try await source.recheckOriginal(in: folder, with: graph)
            }
            guard await current() else { throw OneDriveFailure.changed }
            try Task.checkCancellation()
            submitted = true
            switch try await graph.submitUpload(bytes, with: intent, at: address, in: folder) {
            case .occupied:
                guard try await graph.publicationState(intent, in: folder, compareBytes: false) != .nameVacant else { return .needsReview }
                return await Self.retirePublication(record, in: history) ? .nameInUse : .stoppedWithLocalRecord
            case .accepted(let item):
                if let original = source.originalFile, item.id == original.id { return .needsReview }
                guard try await graph.verifyNewFile(item, with: intent, bytes: bytes, in: folder) else { return .needsReview }
                try await source.recheckOriginal(in: folder, with: graph)
                try Task.checkCancellation()
                return await Self.retirePublication(record, in: history) ? .created : .createdWithLocalRecord
            }
        } catch {
            if submitted { return .needsReview }
            guard await Self.retirePublication(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    private static func uploadStagedCopy(_ staged: OneDriveStagedUpload, named name: String, in folder: OneDriveFolderLocation,
        from originalID: String? = nil, graph: OneDriveGraph,
        history: OneDrivePublicationHistory, receiving receive: @escaping OneDriveGraph.Stream,
        validatingSource: () async throws -> Void,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        progress: (@MainActor @Sendable (OneDriveStagedUploadProgress) -> Void)?) async throws -> OneDrivePublicationOutcome {
        let intent = OneDrivePublicationIntent(account: graph.account, name: name, stagedUpload: staged.fingerprint, folder: folder)
        let record = try await history.add(intent)
        var submitted = false
        do {
            try await graph.validateNewItemSlot(name, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            var address = try await graph.beginNewUpload(intent, in: folder)
            let total = staged.body.length
            await progress?(.transmitting(0, total: total))
            for start in stride(from: 0, to: total, by: OneDriveGraph.uploadPartBytes) {
                let end = min(start + OneDriveGraph.uploadPartBytes, total)
                let bytes = try await staged.body.readUploadPart(start..<end, maximumBytes: OneDriveGraph.uploadPartBytes)
                if start == 0 || end == total {
                    do { try await graph.validateNewItemSlot(name, in: folder) }
                    catch OneDriveFailure.nameInUse {
                        // Neither an unused session nor a partial file can publish a new item.
                        return await Self.retirePublication(record, in: history) ? .nameInUse : .stoppedWithLocalRecord
                    }
                    try await validatingSource()
                }
                guard await current() else { throw OneDriveFailure.changed }
                try Task.checkCancellation()
                let request = try graph.stagedUploadRequest(bytes, offset: start, with: intent, at: address, in: folder)
                submitted = true
                switch try await graph.sendStagedUploadPart(request, end: end, with: intent, at: address, in: folder) {
                case .progress(let updatedAddress):
                    address = updatedAddress
                    await progress?(.transmitting(end, total: total))
                case .occupied:
                    guard try await graph.publicationState(intent, in: folder, compareBytes: false) != .nameVacant
                    else { return .needsReview }
                    return await Self.retirePublication(record, in: history) ? .nameInUse : .stoppedWithLocalRecord
                case .accepted(let id):
                    guard id != originalID else { return .needsReview }
                    await progress?(.verifying(total: total))
                    guard try await graph.publicationState(intent, in: folder, receiving: receive, expectedID: id,
                        confirming: current) == .matchingFileVisible else { return .needsReview }
                    if originalID != nil { try await validatingSource() }
                    try Task.checkCancellation()
                    return await Self.retirePublication(record, in: history) ? .created : .createdWithLocalRecord
                }
            }
            return .needsReview
        } catch {
            if submitted { return .needsReview }
            guard await Self.retirePublication(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    public func pendingPublications(in expected: OneDrivePage, history: OneDrivePublicationHistory) async throws -> [OneDrivePublicationReview] {
        let (graph, _) = try checkedPage(expected)
        return try await run { try await history.pending(account: graph.account) }
    }

    public func hasLocalActivity(in expected: OneDrivePage, history: OneDrivePublicationHistory) async throws -> Bool {
        let (graph, _) = try checkedPage(expected)
        guard pending == nil else { throw OneDriveFailure.busy }
        let records = try await history.pending(account: graph.account)
        let (current, _) = try checkedPage(expected)
        guard current.account == graph.account else { throw OneDriveFailure.changed }
        return !records.isEmpty
    }

    public func renameFile(_ item: OneDriveItem, to name: String, in expected: OneDrivePage,
                           history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> OneDriveRenameOutcome {
        try await renameItem(item, to: name, in: expected, kind: nil, history: history, confirming: current)
    }

    public func renameFolder(_ item: OneDriveItem, to name: String, in expected: OneDrivePage,
                             history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> OneDriveRenameOutcome {
        try await renameItem(item, to: name, in: expected, kind: .folder, history: history, confirming: current)
    }

    private func renameItem(_ item: OneDriveItem, to name: String, in expected: OneDrivePage, kind: OneDriveItemRevision.Kind?,
                            history: OneDrivePublicationHistory, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> OneDriveRenameOutcome {
        let (graph, displayed) = try checkedNewItem(name, in: expected)
        guard let selected = displayed.items.first(where: { $0.id == item.id }), selected.canRename,
              let rename = selected.entry.renameRevision, rename.kind == kind,
              Self.acceptsRename(name, from: rename.originalName) else { throw OneDriveFailure.changed }
        let folder = displayed.folder
        let intent = OneDrivePublicationIntent(account: graph.account, name: name, rename: rename, folder: folder)
        return try await run(deliveringSettlement: true) {
            try await graph.checkRename(intent, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await graph.checkRename(intent, in: folder)
                guard await current() else { throw OneDriveFailure.changed }
                try Task.checkCancellation()
                submitted = true
                switch try await graph.submitRename(intent, in: folder) {
                case .sourceChanged:
                    return await Self.retirePublication(receipt, in: history) ? .changed : .stoppedWithLocalRecord
                case .occupied:
                    let original: OneDrivePublicationState = rename.isFolder ? .originalFolderVisible : .originalFileVisible
                    guard try await graph.renameState(intent, in: folder, requiringCollision: true) == original else {
                        return .needsReview
                    }
                    return await Self.retirePublication(receipt, in: history) ? .nameInUse : .stoppedWithLocalRecord
                case .accepted:
                    let changed: OneDrivePublicationState = rename.isFolder ? .renamedFolderVisible : .renamedFileVisible
                    guard try await graph.renameState(intent, in: folder) == changed else { return .needsReview }
                    try Task.checkCancellation()
                    return await Self.retirePublication(receipt, in: history) ? .renamed : .renamedWithLocalRecord
                }
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func moveFile(_ item: OneDriveItem, in expected: OneDrivePage, to receiver: OneDriveSession,
                         in destination: OneDrivePage, history: OneDrivePublicationHistory,
                         confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveMoveOutcome {
        try await moveItem(item, in: expected, to: receiver, in: destination, movingFolder: false, history: history, confirming: current)
    }

    public func moveEmptyFolder(_ item: OneDriveItem, in expected: OneDrivePage, to receiver: OneDriveSession,
                                in destination: OneDrivePage, history: OneDrivePublicationHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveMoveOutcome {
        try await moveItem(item, in: expected, to: receiver, in: destination, movingFolder: true, history: history, confirming: current)
    }

    private func moveItem(_ item: OneDriveItem, in expected: OneDrivePage, to receiver: OneDriveSession,
                          in destination: OneDrivePage, movingFolder: Bool, history: OneDrivePublicationHistory,
                          confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveMoveOutcome {
        let (graph, displayed) = try checkedPage(expected)
        let revision: OneDriveItemRevision
        if movingFolder {
            guard destination.canReceiveFolderMove(item, from: displayed),
                  let observed = displayed.items.first(where: { $0.id == item.id })?.entry.renameRevision, observed.isFolder
            else { throw OneDriveFailure.changesUnavailable }
            revision = observed
        } else {
            let (_, selected) = try checkedFile(item, in: displayed)
            guard destination.canReceiveFileMove(item, from: displayed), let observed = selected.renameRevision
            else { throw OneDriveFailure.changesUnavailable }
            revision = observed
        }
        guard receiver !== self else { throw OneDriveFailure.changesUnavailable }
        let intent = OneDrivePublicationIntent(account: graph.account, moving: revision, from: displayed.folder, to: destination.folder)
        try intent.validate()
        return try await run(deliveringSettlement: true) {
            try await receiver.receiveMove(intent, in: destination, history: history, confirming: current)
        }
    }

    private func receiveMove(_ intent: OneDrivePublicationIntent, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                             confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveMoveOutcome {
        let (graph, displayed) = try checkedNewItem(intent.name, in: expected)
        guard let move = intent.move, intent.account == graph.account,
              intent.moveDestination(in: displayed.folder.connectionID) == displayed.folder else {
            throw OneDriveFailure.changed
        }
        return try await run(deliveringSettlement: true) {
            try await graph.checkMove(intent, in: displayed.folder)
            guard await current() else { throw OneDriveFailure.changed }
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await graph.checkMove(intent, in: displayed.folder)
                guard await current() else { throw OneDriveFailure.changed }
                try Task.checkCancellation()
                submitted = true
                switch try await graph.submitMove(intent, in: displayed.folder) {
                case .sourceChanged:
                    return await Self.retirePublication(receipt, in: history) ? .changed : .stoppedWithLocalRecord
                case .occupied:
                    guard try await graph.moveState(intent, in: displayed.folder, requiringCollision: true) == .moveSourceVisible else {
                        return .needsReview
                    }
                    return await Self.retirePublication(receipt, in: history) ? .nameInUse : .stoppedWithLocalRecord
                case .accepted:
                    guard try await graph.moveState(intent, in: displayed.folder) == move.visibleState else { return .needsReview }
                    try Task.checkCancellation()
                    return await Self.retirePublication(receipt, in: history) ? .moved : .movedWithLocalRecord
                }
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func moveFileToRecycleBin(_ item: OneDriveItem, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                                     confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> CloudFileTrashOutcome {
        try await moveItemToRecycleBin(item, in: expected, kind: nil, history: history, confirming: current)
    }

    public func moveFolderToRecycleBin(_ item: OneDriveItem, in expected: OneDrivePage, history: OneDrivePublicationHistory,
                                       confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> CloudFileTrashOutcome {
        try await moveItemToRecycleBin(item, in: expected, kind: .folder, history: history, confirming: current)
    }

    private func moveItemToRecycleBin(_ item: OneDriveItem, in expected: OneDrivePage, kind: OneDriveItemRevision.Kind?,
                                     history: OneDrivePublicationHistory,
                                     confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> CloudFileTrashOutcome {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.canCreateFolder else { throw OneDriveFailure.changesUnavailable }
        guard let selected = displayed.items.first(where: { $0.id == item.id }), selected.isFolder == (kind == .folder)
        else { throw OneDriveFailure.changed }
        if !selected.isFolder && !selected.canDownload { throw OneDriveFailure.unsupportedFile }
        guard selected.canRename, let source = selected.entry.renameRevision, source.kind == kind
        else { throw OneDriveFailure.changesUnavailable }
        let folder = displayed.folder
        let intent = OneDrivePublicationIntent(account: graph.account, trash: source, folder: folder)
        return try await run(deliveringSettlement: true) {
            try await graph.checkTrash(intent, in: folder)
            guard await current() else { throw OneDriveFailure.changed }
            let receipt = try await history.add(intent)
            var submitted = false
            do {
                try await graph.checkTrash(intent, in: folder)
                guard await current() else { throw OneDriveFailure.changed }
                try Task.checkCancellation()
                submitted = true
                guard try await graph.submitTrash(intent, in: folder) else {
                    return await Self.retirePublication(receipt, in: history) ? .changed : .stoppedWithLocalRecord
                }
                guard try await graph.trashState(intent, in: folder) == .trashSourceAbsent else { return .needsReview }
                return .moved(localRecordRetained: await !Self.retirePublication(receipt, in: history))
            } catch {
                if submitted { return .needsReview }
                guard await Self.retirePublication(receipt, in: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func checkPublication(_ review: OneDrivePublicationReview, in expected: OneDrivePage, history: OneDrivePublicationHistory)
        async throws -> OneDrivePublicationState {
        let (graph, displayed) = try checkedPage(expected)
        guard graph.account == review.intent.account else { throw OneDriveFailure.changed }
        let receive = self.receive
        return try await run {
            let record = try await history.reserve(review)
            defer { withExtendedLifetime(record) {} }
            return try await graph.publicationState(review.intent, in: review.intent.location(in: displayed.folder.connectionID),
                receiving: receive)
        }
    }

    public func clearPublication(_ review: OneDrivePublicationReview, in expected: OneDrivePage, history: OneDrivePublicationHistory) async throws {
        let (graph, _) = try checkedPage(expected)
        guard graph.account == review.intent.account else { throw OneDriveFailure.changed }
        try await run {
            let record = try await history.reserve(review)
            try await history.retire(record)
        }
    }

    private func checkedPage(_ expected: OneDrivePage) throws -> (OneDriveGraph, OneDrivePage) {
        try Task.checkCancellation()
        guard let connection, connection.id == expected.folder.connectionID, let page, page.id == expected.id
        else { throw OneDriveFailure.changed }
        return (connection.graph, page)
    }

    private func checkedNewItem(_ name: String, in expected: OneDrivePage) throws -> (OneDriveGraph, OneDrivePage) {
        let (graph, displayed) = try checkedPage(expected)
        guard displayed.canCreateFolder else { throw OneDriveFailure.changesUnavailable }
        guard Self.acceptsName(name) else { throw FileOperationFailure.invalidRequest }
        guard !displayed.items.contains(where: { OneDrivePublicationIntent.matches(name, $0.name) }) else {
            throw OneDriveFailure.nameInUse
        }
        return (graph, displayed)
    }

    private static func retirePublication(_ record: OneDrivePublicationHistory.Reservation, in history: OneDrivePublicationHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(record); return true }
            catch { return false }
        }.value
    }

    public func readText(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> TextDocumentValue {
        let (graph, file) = try checkedFile(item, in: expected)
        let bytes = try await run { try await graph.read(file, in: expected.folder, atMost: Self.maximumTextBytes) }
        _ = try checkedFile(item, in: expected)
        do { return try TextDocumentValue.original(bytes) }
        catch { throw OneDriveFailure.unsupportedText }
    }

    public func checkSharing(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDriveSharingSummary {
        let (graph, displayed) = try checkedPage(expected)
        guard let selected = displayed.metadataSelection(item) else { throw OneDriveFailure.changed }
        let folder = displayed.folder
        let report = try await run { try await graph.checkSharing(of: selected, in: folder) }
        _ = try checkedPage(expected)
        return report
    }

    public func checkMediaDetails(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDriveMediaDetails {
        let (graph, displayed) = try checkedPage(expected)
        guard let selected = displayed.metadataSelection(item), let kind = selected.mediaKind else {
            throw OneDriveFailure.changed
        }
        let report = try await run { try await graph.checkMediaDetails(of: selected, kind: kind, in: displayed.folder) }
        _ = try checkedPage(expected)
        return report
    }

    public func compareChecksum(_ item: OneDriveItem, in expected: OneDrivePage, to localURL: URL,
                                excluding cloudRoots: [URL], retaining access: any Sendable) async throws -> OneDriveChecksumComparison {
        let (graph, displayed) = try checkedPage(expected)
        guard let selection = displayed.metadataSelection(item), let witness = selection.witness else { throw OneDriveFailure.changed }
        let folder = displayed.folder
        let comparison = try await run {
            defer { withExtendedLifetime(access) {} }
            let check: @Sendable () throws -> Void = { try Task.checkCancellation() }
            let local = try await OneDriveChecksumComparison.localWork {
                try ResidentLocalFileSource.observe(localURL, maximumBytes: CloudDownloadProducer.maximumBufferedBytes,
                    excluding: cloudRoots, check: check)
            }
            try await graph.checkChecksumSelection(selection, in: folder)
            let result = try await OneDriveChecksumComparison.localWork { try witness.compare(local) }
            try await graph.checkChecksumSelection(selection, in: folder)
            try await OneDriveChecksumComparison.localWork {
                try local.withRegularFile(requiresUnquarantinedSource: false, check: check) { _ in }
            }
            return result
        }
        _ = try checkedPage(expected)
        return comparison
    }

    public func selectedBrowserAddress(for item: OneDriveItem, in expected: OneDrivePage) async throws -> URL {
        let (graph, displayed) = try checkedPage(expected)
        guard let selected = displayed.metadataSelection(item) else { throw OneDriveFailure.changed }
        let folder = displayed.folder
        let url = try await run { try await graph.selectedBrowserAddress(for: selected, in: folder) }
        _ = try checkedPage(expected)
        return url
    }

    public func validateTextSelection(_ item: OneDriveItem, in expected: OneDrivePage) async throws {
        let (graph, file) = try checkedFile(item, in: expected)
        guard let witness = file.witness, witness.length <= Self.maximumTextBytes else { throw OneDriveFailure.unsupportedFile }
        try await run { try await graph.checkSelectedItem(file, in: expected.folder) }
        _ = try checkedFile(item, in: expected)
    }

    public func readImage(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> CloudRasterSnapshot {
        guard item.canPreviewImage else { throw ArchiveImagePreviewFailure.invalidImage }
        let thumbnail = item.previewsProviderThumbnail
        let (graph, file) = try checkedFile(item, in: expected, allowingStaging: thumbnail)
        let snapshot = try await run {
            if thumbnail { return try await graph.readThumbnail(file, in: expected.folder) }
            let bytes = try await graph.read(file, in: expected.folder, atMost: CloudRasterSnapshot.maximumBytes)
            return try await CloudRasterSnapshot.decode(bytes, named: item.name)
        }
        _ = try checkedFile(item, in: expected, allowingStaging: thumbnail)
        return snapshot
    }

    public func prepareDownload(_ item: OneDriveItem, in expected: OneDrivePage, to destination: URL,
                                using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                retaining access: any Sendable, observing directorySelection: FileOperationSelection? = nil,
                                stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        try await prepareSelectedDownload(item, in: expected, to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            retaining: access, observing: directorySelection, earlier: nil, stagingIn: stateDirectory, receivedBytes: receivedBytes,
            confirming: current)
    }

    private struct EarlierDownload: Sendable {
        let version: OneDrivePriorVersion
        let current: OneDriveVersionMetadata
    }

    private func prepareSelectedDownload(_ item: OneDriveItem, in expected: OneDrivePage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection?, earlier: EarlierDownload?, stagingIn stateDirectory: URL?,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (graph, file) = try checkedFile(item, in: expected, allowingStaging: true)
        let stagedLength = if let earlier {
            earlier.version.requiresDownloadStaging ? earlier.version.byteCount.map { Int($0) } : nil
        } else { file.stagedWitness?.length }
        guard stagedLength == nil || stateDirectory != nil else { throw OneDriveFailure.downloadStagingUnavailable }
        let name = destination.lastPathComponent
        let parent = destination.deletingLastPathComponent()
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) { [receive] in
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: directorySelection)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            if let earlier {
                try await graph.checkPriorVersion(earlier.version, current: earlier.current, of: file, in: expected.folder)
                guard await current() else { throw FileOperationFailure.sourceChanged }
            }
            if let stagedLength, let stateDirectory {
                let spool = try await ProviderTransferSpool.openOneDriveDownload(in: stateDirectory, expectedBytes: stagedLength)
                do {
                    if let earlier {
                        try await graph.receivePriorVersion(earlier.version, of: file, length: stagedLength, into: spool,
                            receiving: receive, confirming: current, progress: receivedBytes)
                        try await graph.checkPriorVersion(earlier.version, current: earlier.current, of: file, in: expected.folder)
                    } else {
                        try await graph.receiveFile(file, in: expected.folder, into: spool, receiving: receive,
                            confirming: current, progress: receivedBytes)
                    }
                    return (target, .init(staged: try await spool.seal(expectedSHA256: nil), access: access))
                } catch {
                    await spool.closeAndDrain()
                    throw error
                }
            }
            let contents: Data
            if let earlier {
                contents = try await graph.readPriorVersion(earlier.version, of: file, upTo: CloudDownloadProducer.maximumBufferedBytes)
                try await graph.checkPriorVersion(earlier.version, current: earlier.current, of: file, in: expected.folder)
            } else {
                contents = try await graph.read(file, in: expected.folder, atMost: CloudDownloadProducer.maximumBufferedBytes)
            }
            return (target, .init(body: contents, access: access))
        }
        func validate() async throws {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            _ = try checkedFile(item, in: expected, allowingStaging: true)
        }
        let plan: ReceivedFilePlan
        do {
            try await validate()
            plan = try await operations.prepareLocalDownload(directory, name: name) { check in
                try check()
                return producer
            }
        } catch {
            await producer.closeAndDrain()
            throw error
        }
        do {
            try await validate()
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    public func inspectFolderDownload(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDriveFolderDownload {
        let (graph, displayed) = try checkedPage(expected)
        guard let folder = displayed.folderDownloadSource(item) else { throw OneDriveFailure.folderDownloadUnavailable }
        let snapshot = try await run { try await graph.captureFolderDownload(folder) }
        _ = try checkedPage(expected)
        return .init(pageID: displayed.id, itemID: item.id, snapshot: snapshot)
    }

    public func nextcloudFolderCopySource(_ item: OneDriveItem, in expected: OneDrivePage, to destination: WebDAVFolderPage)
        async throws -> NextcloudIncomingFolderCopy {
        guard destination.canCreateFolder, destination.canCreateFileCopy else { throw OneDriveFailure.folderPaneCopyUnavailable }
        let (displayed, original, files) = try await paneFolder(item, in: expected)
        guard CloudUploadGroup.valid(files, minimum: 0, acceptsName: WebDAVFolderIntent.validName, matches: WebDAVFolderIntent.matchesName)
        else { throw OneDriveFailure.folderPaneCopyUnavailable }
        return .init(provider: .oneDrive, destinationPage: destination.id, files: files, recheck: { [self] member, deadline, current in
            try await checkedPaneFolderSource(original, in: displayed, member: member, before: deadline, confirming: current)
        }, name: original.name)
    }

    public func googleDriveCopySource(_ item: OneDriveItem, in expected: OneDrivePage, to destination: GoogleDriveFolderPage,
        into child: GoogleDriveSelectedItem? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> OneDriveGoogleDriveCopy {
        guard destination.canReceiveConnectedCopy, !expected.isIncomplete, expected.folder.nameSearch == nil,
              child.map({ !item.isFolder && destination.allowsConnectedDropIntoFolder($0) }) != false, await current()
        else { throw OneDriveFailure.changed }
        if item.isFolder {
            let (displayed, original, files) = try await paneFolder(item, in: expected, maximumSubfolderDepth: 1)
            let snapshot = original.snapshot
            let subfolders = snapshot.folders.dropFirst().map { folder in
                OneDriveGoogleDriveCopy.Subfolder(name: folder.location.name,
                    files: files.filter { snapshot.files[$0.source].parent == folder })
            }
            guard subfolders.count <= 4, files.count <= CloudUploadGroupReport.maximumFiles,
                  subfolders.allSatisfy({ GoogleDriveCopyHistory.validName($0.name) }),
                  destination.canReceiveConnectedFolderCopy(withSubfolders: !subfolders.isEmpty),
                  await current() else { throw OneDriveFailure.folderPaneCopyUnavailable }
            let nested = Set(subfolders.flatMap(\.files).map(\.source))
            let folders = [files.filter { !nested.contains($0.source) }] + subfolders.map(\.files)
            guard folders.allSatisfy({ members in
                CloudUploadGroup.valid(members, minimum: 0, acceptsName: GoogleDriveCopyHistory.validName,
                    matches: { $0.utf8.elementsEqual($1.utf8) })
            }) else { throw OneDriveFailure.folderPaneCopyUnavailable }
            _ = try checkedPage(expected)
            return .init(destinationPage: destination.id, destinationItem: nil, name: original.name, isFolder: true,
                files: files, subfolders: subfolders,
                check: { [self] member, deadline, present in
                    try await checkedPaneFolderSource(original, in: displayed, member: member, before: deadline,
                        maximumSubfolderDepth: 1, confirming: present)
                })
        }
        let (_, file) = try checkedFile(item, in: expected)
        guard file.canDuplicateData, let witness = file.witness else { throw OneDriveFailure.unsupportedFile }
        try await revalidateCopySource(item, in: expected, requiringUnshared: true)
        guard await current() else { throw OneDriveFailure.changed }
        _ = try checkedFile(item, in: expected)
        return .init(destinationPage: destination.id, destinationItem: child?.id, name: item.name, isFolder: false,
            files: [.init(name: item.name, bytes: witness.length, source: 0)], subfolders: [], check: { [self] member, deadline, present in
                try Task.checkCancellation()
                guard await present(), .now < deadline else { throw OneDriveFailure.changed }
                if let member {
                    guard member == 0 else { throw OneDriveFailure.changed }
                    let bytes = try await readCopySource(item, in: expected, maximum: OneDriveUploadSelection.maximumBytes,
                        requiringUnshared: true)
                    guard await present(), .now < deadline else { throw OneDriveFailure.changed }
                    return bytes
                }
                try await revalidateCopySource(item, in: expected, requiringUnshared: true)
                guard await present(), .now < deadline else { throw OneDriveFailure.changed }
                return nil
            })
    }

    public func oneDriveFolderPaneCopySource(_ item: OneDriveItem, in expected: OneDrivePage, to destination: OneDrivePage)
        async throws -> OneDriveFolderPaneCopy {
        guard destination.canReceiveFolderCopy(item, from: expected) else { throw OneDriveFailure.folderPaneCopyUnavailable }
        let (displayed, original, files) = try await paneFolder(item, in: expected)
        try Self.validateFolderCopyFiles(files)
        return .init(session: self, page: displayed, selected: item, original: original, files: files,
            destinationPage: destination.id, purpose: .betweenPanes)
    }

    public func prepareFolderDuplicate(_ item: OneDriveItem, in expected: OneDrivePage) async throws -> OneDriveFolderPaneCopy {
        guard expected.canDuplicateFolder(item) else { throw OneDriveFailure.folderPaneCopyUnavailable }
        let (displayed, original, files) = try await paneFolder(item, in: expected)
        try Self.validateFolderCopyFiles(files)
        let (graph, _) = try checkedPage(expected)
        // Keep the source reader independent of the publishing session's one
        // pending request while retaining the exact displayed page identity.
        let reader = OneDriveSession(send: send, receive: receive, graph: graph, page: displayed)
        return .init(session: reader, page: displayed, selected: item, original: original, files: files,
            destinationPage: displayed.id, purpose: .duplicate)
    }

    private static func validateFolderCopyFiles(_ files: [CloudUploadGroup.File<Int>]) throws {
        guard files.allSatisfy({ $0.bytes > 0 }), CloudUploadGroup.valid(files, minimum: 0,
                acceptsName: OneDrivePublicationIntent.validName, matches: OneDrivePublicationIntent.matches)
        else { throw OneDriveFailure.folderPaneCopyUnavailable }
    }

    private func paneFolder(_ item: OneDriveItem, in expected: OneDrivePage, maximumSubfolderDepth: Int = 0)
        async throws -> (OneDrivePage, OneDriveFolderDownload, [CloudUploadGroup.File<Int>]) {
        let (graph, displayed) = try checkedPage(expected)
        guard let folder = displayed.folderDownloadSource(item)
        else { throw OneDriveFailure.folderDownloadUnavailable }
        let snapshot = try await run { try await graph.captureFolderDownload(folder, maximumSubfolderDepth: maximumSubfolderDepth) }
        _ = try checkedPage(expected)
        let files = snapshot.files.enumerated().compactMap { (index, file) -> CloudUploadGroup.File<Int>? in
            guard let witness = file.entry.witness else { return nil }
            return .init(name: file.entry.name, bytes: witness.length, source: index)
        }
        guard files.count == snapshot.files.count else { throw OneDriveFailure.folderPaneCopyUnavailable }
        let original = OneDriveFolderDownload(pageID: displayed.id, itemID: item.id, snapshot: snapshot)
        return (displayed, original, files)
    }

    fileprivate func checkedPaneFolderSource(_ original: OneDriveFolderDownload, in expected: OneDrivePage, member: Int?,
        before deadline: ContinuousClock.Instant, maximumSubfolderDepth: Int = 0,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        let (graph, displayed) = try checkedPage(expected)
        let snapshot = original.snapshot
        guard original.pageID == displayed.id,
              let item = displayed.items.first(where: { $0.id == original.itemID }),
              let folder = displayed.folderDownloadSource(item), folder == snapshot.folders.first,
              member.map({ snapshot.files.indices.contains($0) }) != false else { throw OneDriveFailure.changed }
        let data: Data? = try await run {
            func recheck() async throws {
                try Task.checkCancellation()
                guard await current(), ContinuousClock.now < deadline else { throw OneDriveFailure.changed }
                let fresh = try await graph.captureFolderDownload(folder, deadline: deadline, maximumSubfolderDepth: maximumSubfolderDepth)
                guard snapshot.matches(fresh), await current(), ContinuousClock.now < deadline else { throw OneDriveFailure.changed }
            }
            try await recheck()
            guard let member else { return nil }
            let file = snapshot.files[member]
            let bytes = try await graph.read(file.entry, in: file.parent.location, atMost: CloudUploadGroupReport.maximumFileBytes,
                downloadFolderRevision: file.parent.revision)
            try await recheck()
            return bytes
        }
        _ = try checkedPage(expected)
        return data
    }

    public func prepareFolderDownload(_ download: OneDriveFolderDownload, in expected: OneDrivePage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedDirectoryPlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (graph, displayed) = try checkedPage(expected)
        guard download.pageID == displayed.id, let item = displayed.items.first(where: { $0.id == download.itemID }),
              let source = displayed.folderDownloadSource(item), source == download.snapshot.folders.first
        else { throw OneDriveFailure.changed }
        let name = destination.lastPathComponent
        let (target, producer): (LocalFilePublicationDirectory, CloudFolderDownloadProducer) = try await run {
            let directory = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalFolderDownload(directory, name: name,
                longestPathBytes: download.snapshot.manifest.longestPathBytes, observing: directorySelection)
            let deadline = ContinuousClock.now + .seconds(60)
            func checkInventory() async throws {
                guard await current() else { throw FileOperationFailure.sourceChanged }
                let observed = try await graph.captureFolderDownload(source, deadline: deadline)
                guard download.snapshot.matches(observed) else { throw OneDriveFailure.changed }
            }
            try await checkInventory()
            var contents: [CloudDownloadProducer] = []
            for (index, file) in download.snapshot.files.enumerated() {
                guard await current() else { throw FileOperationFailure.sourceChanged }
                guard ContinuousClock.now < deadline else { throw OneDriveFailure.unavailable }
                let body = try await graph.read(file.entry, in: file.parent.location, atMost: CloudDownloadProducer.maximumBufferedBytes,
                    downloadFolderRevision: file.parent.revision)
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

    private func checkedFile(_ item: OneDriveItem, in expected: OneDrivePage, allowingStaging: Bool = false)
        throws -> (OneDriveGraph, OneDriveGraph.Item) {
        try Task.checkCancellation()
        guard let connection, connection.id == expected.folder.connectionID, let page, page.id == expected.id,
              let selected = page.items.first(where: { $0.id == item.id }), !selected.isFolder else { throw OneDriveFailure.changed }
        guard selected.canDownload || allowingStaging && selected.requiresDownloadStaging else { throw OneDriveFailure.unsupportedFile }
        return (connection.graph, selected.entry)
    }

    public func disconnect() async {
        generation = UUID()
        connection = nil
        page = nil
        unsavedSignIn = nil
        pending?.cancel()
        await pending?.drain()
    }

    private func run<Value: Sendable>(deliveringSettlement: Bool = false,
        discarding dispose: @Sendable (Value) async -> Void = { _ in },
        _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard pending == nil else { throw OneDriveFailure.busy }
        let generation = generation, id = UUID()
        let worker = Task { try await work() }
        pending = .init(id: id, cancel: { worker.cancel() }, drain: { _ = await worker.result })
        defer { if pending?.id == id { pending = nil } }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            do {
                if !deliveringSettlement { try Task.checkCancellation() }
                guard generation == self.generation else { throw OneDriveFailure.changed }
                return result
            } catch {
                await dispose(result)
                throw error
            }
        } onCancel: { worker.cancel() }
    }
}

extension OneDriveGraph {
    func priorVersions(of file: Item, in folder: OneDriveFolderLocation)
        async throws -> (current: OneDriveVersionMetadata, versions: [OneDrivePriorVersion], isIncomplete: Bool) {
        try await checkSelectedItem(file, in: folder, stagedDownload: file.witness == nil)
        let path = itemPath(file) + "/versions"
        let current = try await currentVersion(of: file)
        let reply: Collection<OneDriveListedVersion> = try await get(Self.url(path), limit: 256 << 10)
        guard reply.value.count <= 256 else { throw OneDriveFailure.responseLimit }
        var seen = Set<String>()
        var incomplete = reply.continuation != nil
        var earlier: [OneDrivePriorVersion] = []
        for version in reply.value {
            let row = version.metadata
            guard OneDriveVersionMetadata.validID(row.id), seen.insert(row.id).inserted else { throw OneDriveFailure.changed }
            if row.id == current.id {
                guard row.size.map({ $0 == current.size }) ?? true,
                      row.lastModifiedDateTime.map({ $0 == current.lastModifiedDateTime }) ?? true
                else { throw OneDriveFailure.changed }
                continue
            }
            guard let timestamp = row.timestamp, row.size.map({ $0 >= 0 }) ?? true, earlier.count < 20 else {
                incomplete = true
                continue
            }
            earlier.append(.init(timestamp: timestamp, modifiedBy: version.modifiedBy, metadata: row))
        }
        guard try await currentVersion(of: file) == current else { throw OneDriveFailure.changed }
        try await checkSelectedItem(file, in: folder, stagedDownload: file.witness == nil)
        return (current, earlier, incomplete)
    }

    private func currentVersion(of file: Item) async throws -> OneDriveVersionMetadata {
        let result: OneDriveVersionMetadata = try await get(Self.url(itemPath(file) + "/versions/current"), limit: 64 << 10)
        guard OneDriveVersionMetadata.validID(result.id), let length = (file.witness ?? file.stagedWitness)?.length,
              result.size == Int64(length)
        else { throw OneDriveFailure.changed }
        return result
    }

    func checkPriorVersion(_ version: OneDrivePriorVersion, current: OneDriveVersionMetadata, of file: Item,
                           in folder: OneDriveFolderLocation, requiringUnshared: Bool = false) async throws {
        guard try await currentVersion(of: file) == current, version.metadata.id != current.id,
              OneDriveVersionMetadata.validID(version.metadata.id) else { throw OneDriveFailure.changed }
        let path = itemPath(file) + "/versions/" + version.metadata.id
        let found: OneDriveVersionMetadata = try await get(Self.url(path), limit: 64 << 10)
        guard found == version.metadata else { throw OneDriveFailure.changed }
        try await checkSelectedItem(file, in: folder, requiringUnshared: requiringUnshared, stagedDownload: file.witness == nil)
    }

    func readPriorVersion(_ version: OneDrivePriorVersion, of file: Item,
                          upTo limit: Int = OneDriveSession.maximumTextBytes) async throws -> Data {
        guard let length = version.byteCount, (0...Int64(limit)).contains(length) else { throw OneDriveFailure.unsupportedFile }
        return try await readContent(at: priorContentPath(version, of: file), length: Int(length))
    }

    private func priorContentPath(_ version: OneDrivePriorVersion, of file: Item) throws -> String {
        guard OneDriveVersionMetadata.validID(version.metadata.id) else { throw OneDriveFailure.unsupportedFile }
        return itemPath(file) + "/versions/" + version.metadata.id + "/content"
    }

    func prepareVersionRestore(_ earlier: OneDrivePriorVersion, current: OneDriveVersionMetadata, of file: Item,
                               in folder: OneDriveFolderLocation) async throws -> OneDriveVersionRestoration {
        let limit = OneDriveSession.maximumVersionRestoreBytes
        guard allowsChanges, let source = file.renameRevision, current.supportsRestore(upTo: limit), earlier.canRestore
        else { throw OneDriveFailure.changesUnavailable }
        try await checkPriorVersion(earlier, current: current, of: file, in: folder, requiringUnshared: true)
        let priorBytes = try await readPriorVersion(earlier, of: file, upTo: limit)
        let currentBytes = try await read(file, in: folder, atMost: limit, requiringUnshared: true)
        try await checkPriorVersion(earlier, current: current, of: file, in: folder, requiringUnshared: true)
        guard priorBytes != currentBytes, Int64(currentBytes.count) == current.size else { throw OneDriveFailure.changed }
        let textLimit = OneDriveSession.maximumTextBytes
        let text = priorBytes.count <= textLimit && currentBytes.count <= textLimit
            && (try? TextDocumentValue.original(priorBytes)) != nil && (try? TextDocumentValue.original(currentBytes)) != nil
        return .init(source: source, current: current, currentSHA256: Data(SHA256.hash(data: currentBytes)),
            earlier: earlier.metadata, earlierSHA256: Data(SHA256.hash(data: priorBytes)), contents: text ? nil : .storedFile)
    }

    func submitVersionRestore(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws {
        guard allowsChanges, let restore = intent.versionRestore, restore.isValid, intent.account == account, intent.matches(folder),
              isChildID(restore.source.itemID, in: folder) else { throw OneDriveFailure.changesUnavailable }
        let path = "/v1.0/drives/\(driveID)/items/\(restore.source.itemID)/versions/\(restore.earlier.id)/restoreVersion"
        var request = try Self.graphRequest(Self.url(path), bearer: bearer, expires: expires)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard Self.isVersionRestoreRequest(request) else { throw OneDriveFailure.invalidConfiguration }
        try Task.checkCancellation()
        let reply = try await send(request, 0)
        guard reply.status == 204, reply.body.isEmpty else { throw OneDriveFailure.apiStatus(reply.status) }
    }

    func versionRestoreState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation)
        async throws -> OneDrivePublicationState {
        guard let restore = intent.versionRestore, restore.isValid, let savedAt = restore.current.timestamp,
              intent.account == account, intent.matches(folder), try await validate(folder),
              case .item(let file) = try await checkName(intent.name, in: folder),
              file.id == restore.source.itemID, file.name.utf8.elementsEqual(intent.name.utf8),
              let revision = file.renameRevision, !revision.isFolder else { return .versionRestoreUnconfirmed }
        let current = try await currentVersion(of: file)
        let before = current == restore.current && file.matchesOriginalRevision(restore.source)
        if !before {
            guard current.supportsRestore(upTo: restore.maximumBytes), current.id != restore.current.id, current.id != restore.earlier.id,
                  current.size == restore.earlier.size, revision.itemTag != restore.source.itemTag
            else { return .versionRestoreUnconfirmed }
        }
        let bytes = try await read(file, in: folder, atMost: restore.maximumBytes, requiringUnshared: true)
        guard Data(SHA256.hash(data: bytes)) == (before ? restore.currentSHA256 : restore.earlierSHA256)
        else { return .versionRestoreUnconfirmed }
        if !before {
            let previous = OneDrivePriorVersion(timestamp: savedAt, modifiedBy: nil, metadata: restore.current)
            try await checkPriorVersion(previous, current: current, of: file, in: folder, requiringUnshared: true)
            let previousBytes = try await readPriorVersion(previous, of: file, upTo: restore.maximumBytes)
            guard Data(SHA256.hash(data: previousBytes)) == restore.currentSHA256 else { return .versionRestoreUnconfirmed }
            try await checkPriorVersion(previous, current: current, of: file, in: folder, requiringUnshared: true)
        }
        guard try await currentVersion(of: file) == current,
              case .item(let after) = try await checkName(intent.name, in: folder), after.matchesOriginalRevision(revision),
              try await validate(folder) else { return .versionRestoreUnconfirmed }
        return before ? .preRestoreVersionVisible : .earlierVersionRestored
    }

    func receivePriorVersion(_ version: OneDrivePriorVersion, of file: Item, length: Int, into spool: ProviderTransferSpool,
        receiving receive: Stream, confirming current: @escaping @MainActor @Sendable () -> Bool,
        progress: (@Sendable (Int, Int) async -> Void)?) async throws {
        guard version.requiresDownloadStaging, version.byteCount == Int64(length) else { throw OneDriveFailure.unsupportedFile }
        try await receiveContent(at: priorContentPath(version, of: file), length: length, receiving: receive,
            confirming: current, progress: progress) { bytes, offset in
            try await spool.append(bytes, offset: offset)
        }
    }
}

extension OneDriveGraph {
    private struct StorageReply: Decodable {
        struct Quota: Decodable {
            let used: Int64?
            let remaining: Int64?
            let total: Int64?
            let deleted: Int64?
            let state: String?

            var status: OneDriveStorageStatus? {
                let counts = [used, remaining, total].compactMap { $0 }
                guard !counts.isEmpty, counts.allSatisfy({ $0 >= 0 }),
                      (remaining ?? 0) <= (total ?? Int64.max), (deleted ?? 0) >= 0 else { return nil }
                return .init(used: used, remaining: remaining, total: total, recycleBinBytes: deleted,
                             state: state.flatMap(OneDriveStorageStatus.State.init(rawValue:)))
            }
        }
        let id: String
        let driveType: String
        let quota: Quota?
    }

    private struct CreateFolderArgument: Encodable {
        struct Folder: Encodable {}
        enum CodingKeys: String, CodingKey {
            case name, folder
            case conflict = "@microsoft.graph.conflictBehavior"
        }
        let name: String
        let folder = Folder()
        let conflict = "fail"
    }

    private struct ErrorReply: Decodable {
        struct Failure: Decodable { let code: String }
        let error: Failure
    }

    private struct PermissionEntry: Decodable {
        let id: String
        let roles: [String]
        let inheritedFrom: ItemReply.Facet?
        let expiration: Date?
        let hasPassword: Bool?

        private enum Field: String, CodingKey { case id, roles, inheritedFrom, expirationDateTime, hasPassword }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Field.self)
            id = try values.decode(String.self, forKey: .id)
            roles = try values.decode([String].self, forKey: .roles)
            inheritedFrom = try values.decodeIfPresent(ItemReply.Facet.self, forKey: .inheritedFrom)
            hasPassword = try? values.decode(Bool.self, forKey: .hasPassword)
            expiration = (try? values.decode(String.self, forKey: .expirationDateTime)).flatMap { time in
                // Graph uses DateTime.MinValue to report no expiration.
                guard (20...48).contains(time.utf8.count), !time.hasPrefix("0001-") else { return nil }
                return try? Date.ISO8601FormatStyle(includingFractionalSeconds: time.contains(".")).parse(time)
            }
        }
    }

    private struct MoveArgument: Codable {
        struct ParentReference: Codable { let id: String }
        let parentReference: ParentReference
    }

    private struct CreateUploadArgument: Encodable {
        struct Item: Encodable {
            enum CodingKeys: String, CodingKey {
                case name, fileSize
                case conflict = "@microsoft.graph.conflictBehavior"
            }
            let name: String
            let fileSize: Int
            let conflict = "fail"
        }
        let item: Item
    }

    private struct UploadSessionReply: Decodable {
        let uploadUrl: String
        let expirationDateTime: String
        let nextExpectedRanges: [String]?
    }

    private struct UploadProgressReply: Decodable {
        let expirationDateTime: String
        let nextExpectedRanges: [String]
    }

    struct UploadAddress: Sendable, CustomReflectable {
        fileprivate let url: URL
        fileprivate let expiration: Date
        var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    private enum FolderSlot: Sendable { case vacant, item(Item), other }
    enum PublicationReply: Sendable { case occupied, accepted(Item) }
    enum StagedUploadReply: Sendable { case progress(UploadAddress), occupied, accepted(String) }
    static let uploadPartBytes = 5 << 20
    enum RenameReply: Sendable { case sourceChanged, occupied, accepted }

    func checkStorage() async throws -> OneDriveStorageStatus {
        let report: StorageReply = try await get(Self.url("/v1.0/drives/\(driveID)", fields: "id,driveType,quota"), limit: 32 << 10)
        guard report.id == driveID, report.driveType == "personal", let quota = report.quota else { throw OneDriveFailure.changed }
        guard let status = quota.status else { throw OneDriveFailure.unexpectedReply }
        return status
    }

    func checkSharing(of selection: Item, in folder: OneDriveFolderLocation) async throws -> OneDriveSharingSummary {
        func recheck() async throws {
            try await validate(folder)
            let current = try await observeItem(selection.id, in: folder, observingFolder: selection.isFolder)
            guard let tag = selection.metadataTag, current.metadataTag == tag, !current.isPending,
                  current.name.utf8.elementsEqual(selection.name.utf8) else { throw OneDriveFailure.changed }
        }
        try await recheck()
        let path = itemPath(selection) + "/permissions"
        let fields = "id,roles,inheritedFrom,expirationDateTime,hasPassword"
        let first = Self.url(path, fields: fields)
        var address = first, visited: Set<URL> = [first]
        var permissions: [PermissionEntry] = [], permissionIDs = Set<String>(), hasMore = false
        for page in 1...4 {
            try Task.checkCancellation()
            let response: Collection<PermissionEntry> = try await get(address, limit: 128 << 10)
            guard response.value.count <= 100, response.value.allSatisfy({ entry in
                (1...256).contains(entry.id.utf8.count) && (1...16).contains(entry.roles.count)
                    && entry.roles.allSatisfy { (1...64).contains($0.utf8.count) }
                    && permissionIDs.insert(entry.id).inserted
            }) else { throw OneDriveFailure.unexpectedReply }
            permissions.append(contentsOf: response.value)
            try await recheck()
            hasMore = response.continuation != nil
            guard page < 4, let link = response.continuation,
                  let next = Self.sharingContinuation(link, from: first, fields: fields), visited.insert(next).inserted
            else { break }
            address = next
        }
        let canEdit = permissions.count(where: { $0.roles.contains("write") })
        let canRead = permissions.count(where: { !$0.roles.contains("write") && $0.roles.contains("read") })
        let expirations = permissions.compactMap(\.expiration)
        return .init(count: permissions.count, canEdit: canEdit, canRead: canRead, other: permissions.count - canEdit - canRead,
            reportedInherited: permissions.count(where: { $0.inheritedFrom != nil }),
            reportedExpirations: expirations.count, firstReportedExpiration: expirations.min(),
            reportedPasswordProtection: permissions.count(where: { $0.hasPassword == true }), hasMore: hasMore)
    }

    private static func sharingContinuation(_ text: String, from first: URL, fields: String) -> URL? {
        // The original projection keeps links, recipients and share tokens out
        // of the requested reply. Use the full nextLink only for the same query.
        guard (1...8_192).contains(text.utf8.count), text.utf8.allSatisfy({ (33...126).contains($0) }),
              let url = URL(string: text), url.absoluteString == text, isGraphURL(url),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.percentEncodedPath == URLComponents(url: first, resolvingAgainstBaseURL: false)?.percentEncodedPath,
              let query = parts.queryItems, query.count == 2,
              query.contains(.init(name: "$select", value: fields)),
              let page = query.first(where: { $0.name != "$select" }), let value = page.value else { return nil }
        switch page.name {
        case "$skiptoken" where (1...4_096).contains(value.utf8.count) && value.utf8.allSatisfy({ (33...126).contains($0) }): return url
        case "$skip" where UInt32(value).map({ $0 > 0 && String($0) == value }) == true: return url
        default: return nil
        }
    }

    func selectedBrowserAddress(for selection: Item, in folder: OneDriveFolderLocation) async throws -> URL {
        try await validate(folder)
        guard let wire = try await readItemMetadata(selection.id, in: folder, includingBrowserAddress: true),
              let current = Item(wire, drive: driveID, parent: parentID(in: folder)), current.id == selection.id,
              current.isFolder == selection.isFolder, current.name.utf8.elementsEqual(selection.name.utf8),
              let tag = selection.metadataTag, current.metadataTag == tag, !current.isPending else { throw OneDriveFailure.changed }
        guard let address = wire.webUrl, let checked = Self.personalBrowserAddress(address, itemID: current.id) else {
            throw OneDriveFailure.unverifiedBrowserAddress
        }
        try await validate(folder)
        return checked
    }

    func checkMediaDetails(of selection: Item, kind: OneDriveMediaDetails.Kind, in folder: OneDriveFolderLocation)
        async throws -> OneDriveMediaDetails {
        func matches(_ current: Item) -> Bool {
            current.id == selection.id && current.name.utf8.elementsEqual(selection.name.utf8)
                && current.size == selection.size && current.mediaKind == kind && !current.isPending
                && selection.metadataTag != nil && current.metadataTag == selection.metadataTag
        }
        try await validate(folder)
        guard isChildID(selection.id, in: folder) else { throw OneDriveFailure.changed }
        let fields = Self.selectedFields + (kind == .image ? ",image,photo" : ",\(kind.rawValue)")
        let selected: MediaReply = try await get(Self.url(itemPath(selection), fields: fields), limit: 64 << 10)
        guard let current = Item(selected.item, drive: driveID, parent: parentID(in: folder)), matches(current)
        else { throw OneDriveFailure.changed }
        try await validate(folder)
        guard matches(try await observeItem(selection.id, in: folder)) else { throw OneDriveFailure.changed }
        return selected.details(kind)
    }

    func checkChecksumSelection(_ selection: Item, in folder: OneDriveFolderLocation) async throws {
        try await validate(folder)
        let current = try await observeItem(selection.id, in: folder)
        guard selection.matchesVersion(current), !current.isPending else { throw OneDriveFailure.changed }
    }

    private static func personalBrowserAddress(_ address: String, itemID: String) -> URL? {
        guard (1...2_048).contains(address.utf8.count), !address.contains("\\"),
              address.utf8.allSatisfy({ (33...126).contains($0) }),
              let parts = URLComponents(string: address, encodingInvalidCharacters: false),
              parts.scheme == "https", parts.host == "onedrive.live.com", parts.port == nil, parts.user == nil, parts.password == nil,
              parts.fragment == nil, parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
              let query = parts.queryItems, (1...2).contains(query.count), Set(query.map(\.name)).count == query.count,
              query.allSatisfy({ ["id", "resid", "cid"].contains($0.name) }) else { return nil }
        let resource = query.filter { $0.name == "id" || $0.name == "resid" }
        guard resource.count == 1, let proved = resource.first, proved.value?.utf8.elementsEqual(itemID.utf8) == true else { return nil }
        if let drive = query.first(where: { $0.name == "cid" }) {
            guard let owner = itemID.split(separator: "!", maxSplits: 1).first, itemID.contains("!"),
                  let value = drive.value, value.utf8.elementsEqual(owner.utf8) else { return nil }
        }
        var clean = URLComponents()
        clean.scheme = "https"
        clean.host = "onedrive.live.com"
        clean.path = "/"
        clean.queryItems = query.sorted { $0.name < $1.name }
        return clean.url
    }

    func validateNewItemSlot(_ name: String, in folder: OneDriveFolderLocation,
                             matchingRevision: OneDriveFolderRevision? = nil) async throws {
        guard allowsChanges, OneDrivePublicationIntent.supports(folder),
              try await validate(folder, matchingRevision: matchingRevision) else { throw OneDriveFailure.changesUnavailable }
        guard case .vacant = try await checkName(name, in: folder) else { throw OneDriveFailure.nameInUse }
        guard try await validate(folder, matchingRevision: matchingRevision) else { throw OneDriveFailure.changesUnavailable }
    }

    func checkRename(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws {
        guard let rename = intent.rename, allowsChanges, intent.account == account, intent.matches(folder),
              OneDrivePublicationIntent.supports(folder), try await validate(folder) else {
            throw OneDriveFailure.changesUnavailable
        }
        guard case .item(let fromName) = try await checkName(rename.originalName, in: folder),
              fromName.matchesOriginalRevision(rename) else { throw OneDriveFailure.changed }
        guard case .vacant = try await checkName(intent.name, in: folder) else { throw OneDriveFailure.nameInUse }
        guard try await validate(folder),
              try await observeItem(rename.itemID, in: folder, observingFolder: rename.isFolder).matchesOriginalRevision(rename)
        else { throw OneDriveFailure.changed }
    }

    func submitRename(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> RenameReply {
        guard let rename = intent.rename, allowsChanges, intent.account == account, intent.matches(folder),
              Self.validID(rename.itemID), isChildID(rename.itemID, in: folder) else { throw OneDriveFailure.changesUnavailable }
        let endpoint = Self.url("/v1.0/drives/\(driveID)/items/\(rename.itemID)")
        var request = try Self.graphRequest(endpoint, bearer: bearer, expires: expires)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(rename.itemTag, forHTTPHeaderField: "If-Match")
        request.httpBody = try JSONEncoder().encode(["name": intent.name])
        try Task.checkCancellation()
        let limit = 64 << 10
        let reply = try await send(request, limit)
        guard reply.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if reply.status == 412 { return .sourceChanged }
        if Self.isNameConflict(reply) { return .occupied }
        guard reply.status == 200 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: reply.body),
              let accepted = Item(wire, drive: driveID, parent: parentID(in: folder)), accepted.isFolder == rename.isFolder,
              accepted.id == rename.itemID, accepted.name.utf8.elementsEqual(intent.name.utf8)
        else { throw OneDriveFailure.changed }
        return .accepted
    }

    func renameState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation, requiringCollision: Bool = false)
        async throws -> OneDrivePublicationState {
        guard let rename = intent.rename, intent.account == account, intent.matches(folder) else { throw OneDriveFailure.changed }
        guard try await validate(folder) else { return .renameUncertain }
        let old = try await checkName(rename.originalName, in: folder)
        let new = try await checkName(intent.name, in: folder)
        let source = try await observeItem(rename.itemID, in: folder, observingFolder: rename.isFolder)
        guard try await validate(folder) else { return .renameUncertain }
        if case .item(let before) = old, source.matchesRenameObservation(before), source.matchesOriginalRevision(rename) {
            let original: OneDrivePublicationState = rename.isFolder ? .originalFolderVisible : .originalFileVisible
            if case .vacant = new, !requiringCollision { return original }
            if case .item(let occupied) = new, occupied.id != rename.itemID { return original }
        }
        if !requiringCollision, case .vacant = old, case .item(let after) = new, source.matchesRenameObservation(after),
           source.name.utf8.elementsEqual(intent.name.utf8), source.matchesRenamedRevision(rename) {
            return rename.isFolder ? .renamedFolderVisible : .renamedFileVisible
        }
        return .renameUncertain
    }

    func checkMove(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws {
        let origin = intent.location(in: folder.connectionID)
        guard let move = intent.move, allowsChanges, intent.account == account,
              intent.moveDestination(in: folder.connectionID) == folder,
              OneDrivePublicationIntent.supportsMove(from: origin, to: folder),
              try await validate(origin), try await validate(folder) else { throw OneDriveFailure.changesUnavailable }
        guard case .item(let named) = try await checkName(intent.name, in: origin), named.matchesOriginalRevision(move.source)
        else { throw OneDriveFailure.changed }
        guard case .vacant = try await checkName(intent.name, in: folder) else { throw OneDriveFailure.nameInUse }
        let movingFolder = move.source.isFolder
        guard try await reportsNoSharing(for: move.source.itemID, requiringOwner: movingFolder),
              try await reportsNoSharing(for: parentID(in: folder), requiringOwner: movingFolder)
        else { throw OneDriveFailure.changesUnavailable }
        if movingFolder {
            guard try await reportsNoSharing(for: parentID(in: origin), requiringOwner: true) else {
                throw OneDriveFailure.changesUnavailable
            }
        }
        guard try await validate(origin), try await validate(folder) else { throw OneDriveFailure.changesUnavailable }
        guard try await confirmsMoveRevision(of: named, in: origin) else {
            throw OneDriveFailure.changed
        }
    }

    func submitMove(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> RenameReply {
        let origin = intent.location(in: folder.connectionID)
        guard let move = intent.move, allowsChanges, intent.account == account, move.source.isValid,
              intent.moveDestination(in: folder.connectionID) == folder,
              parentID(in: origin) != parentID(in: folder), isChildID(move.source.itemID, in: origin),
              isChildID(move.source.itemID, in: folder) else { throw OneDriveFailure.changesUnavailable }
        let endpoint = Self.url("/v1.0/drives/\(driveID)/items/\(move.source.itemID)")
        var request = try Self.graphRequest(endpoint, bearer: bearer, expires: expires)
        request.httpMethod = "PATCH"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(move.source.itemTag, forHTTPHeaderField: "If-Match")
        request.httpBody = try JSONEncoder().encode(MoveArgument(parentReference: .init(id: parentID(in: folder))))
        guard Self.isMoveRequest(request) else { throw OneDriveFailure.invalidConfiguration }
        try Task.checkCancellation()
        let limit = 64 << 10
        let reply = try await send(request, limit)
        guard reply.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if reply.status == 412 { return .sourceChanged }
        if Self.isNameConflict(reply) { return .occupied }
        guard reply.status == 200 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: reply.body),
              let accepted = Item(wire, drive: driveID, parent: parentID(in: folder)), accepted.isFolder == move.source.isFolder,
              accepted.id == move.source.itemID, accepted.name.utf8.elementsEqual(intent.name.utf8) else {
            throw OneDriveFailure.changed
        }
        return .accepted
    }

    private func reportsNoSharing(for itemID: String, requiringOwner: Bool = false) async throws -> Bool {
        guard Self.validID(itemID) else { return false }
        let path = "/v1.0/drives/\(driveID)/items/\(itemID)/permissions"
        let permissions: Collection<PermissionEntry> = try await get(Self.url(path, fields: "id,roles,inheritedFrom"), limit: 32 << 10)
        guard permissions.continuation == nil, permissions.value.count <= 1,
              !requiringOwner || permissions.value.count == 1 else { return false }
        return permissions.value.allSatisfy { (1...256).contains($0.id.utf8.count) && $0.roles == ["owner"] && $0.inheritedFrom == nil }
    }

    private func confirmsMoveRevision(of item: Item, in folder: OneDriveFolderLocation) async throws -> Bool {
        guard let revision = item.renameRevision else { return false }
        if item.isFolder {
            guard item.isEmptyMoveFolder else { return false }
            struct Child: Decodable { let id: String }
            let path = "/v1.0/drives/\(driveID)/items/\(item.id)/children"
            let children: Collection<Child> = try await get(Self.url(path, fields: "id", limit: 1), limit: 8 << 10)
            guard children.value.isEmpty, children.continuation == nil else { return false }
        }
        let confirmed = try await observeItem(item.id, in: folder, observingFolder: item.isFolder)
        return confirmed.matchesOriginalRevision(revision) && (!item.isFolder || confirmed.isEmptyMoveFolder)
    }

    func moveState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation, requiringCollision: Bool = false)
        async throws -> OneDrivePublicationState {
        let origin = intent.location(in: folder.connectionID)
        guard let move = intent.move, intent.account == account, intent.moveDestination(in: folder.connectionID) == folder,
              try await validate(origin), try await validate(folder) else { return .moveUnconfirmed }
        let old = try await checkName(intent.name, in: origin)
        let new = try await checkName(intent.name, in: folder)
        if case .item(let before) = old, before.matchesOriginalRevision(move.source) {
            guard try await confirmsMoveRevision(of: before, in: origin), try await validate(origin), try await validate(folder)
            else { return .moveUnconfirmed }
            if case .vacant = new, !requiringCollision { return .moveSourceVisible }
            if case .item(let occupied) = new, occupied.id != before.id { return .moveSourceVisible }
        }
        let movingFolder = move.source.isFolder
        if !requiringCollision, case .vacant = old, case .item(let after) = new, after.name.utf8.elementsEqual(intent.name.utf8),
           after.matchesRenamedRevision(move.source), try await reportsNoSharing(for: after.id, requiringOwner: movingFolder),
           try await reportsNoSharing(for: parentID(in: folder), requiringOwner: movingFolder),
           try await validate(origin), try await validate(folder), try await confirmsMoveRevision(of: after, in: folder) {
            if movingFolder {
                guard case .vacant = try await checkName(intent.name, in: origin) else { return .moveUnconfirmed }
            }
            return move.visibleState
        }
        return .moveUnconfirmed
    }

    func checkTrash(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws {
        guard let original = intent.trash, allowsChanges, intent.account == account, intent.matches(folder),
              OneDrivePublicationIntent.supports(folder), try await validate(folder) else { throw OneDriveFailure.changesUnavailable }
        guard case .item(let byName) = try await checkName(original.originalName, in: folder), byName.matchesOriginalRevision(original),
              try await validate(folder), try await observeItem(original.itemID, in: folder, observingFolder: original.isFolder)
                .matchesOriginalRevision(original) else {
            throw OneDriveFailure.changed
        }
    }

    func submitTrash(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> Bool {
        guard let original = intent.trash, allowsChanges, intent.account == account, intent.matches(folder),
              Self.validID(original.itemID), isChildID(original.itemID, in: folder) else { throw OneDriveFailure.changesUnavailable }
        let endpoint = Self.url("/v1.0/drives/\(driveID)/items/\(original.itemID)")
        var request = try Self.graphRequest(endpoint, bearer: bearer, expires: expires)
        request.httpMethod = "DELETE"
        request.setValue(original.itemTag, forHTTPHeaderField: "If-Match")
        guard Self.isTrashRequest(request) else { throw OneDriveFailure.invalidConfiguration }
        try Task.checkCancellation()
        let reply = try await send(request, 0)
        if reply.status == 412 { return false }
        guard reply.status == 204, reply.body.isEmpty else { throw OneDriveFailure.apiStatus(reply.status) }
        return true
    }

    func trashState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> OneDrivePublicationState {
        guard let original = intent.trash, intent.account == account, intent.matches(folder),
              try await validate(folder) else { return .trashUnconfirmed }
        let wire = try await readItemMetadata(original.itemID, in: folder)
        let identified = wire.flatMap { Item($0, drive: driveID, parent: parentID(in: folder)) }
        if wire != nil, identified?.id != original.itemID || identified?.isFolder != original.isFolder {
            return .trashUnconfirmed
        }
        let named = try await checkName(original.originalName, in: folder)
        guard try await validate(folder) else { return .trashUnconfirmed }
        if let identified, case .item(let byName) = named, identified.matchesOriginalRevision(original),
           identified.matchesRenameObservation(byName) {
            return original.isFolder ? .originalFolderVisible : .originalFileVisible
        }
        if identified == nil {
            if case .vacant = named { return .trashSourceAbsent }
            if case .item(let occupant) = named, occupant.id != original.itemID { return .trashSourceAbsent }
        }
        return .trashUnconfirmed
    }

    private func reviewTrashState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws
        -> OneDrivePublicationState {
        let state = try await trashState(intent, in: folder)
        guard state == .trashSourceAbsent, let original = intent.trash, Self.validID(original.itemID),
              isChildID(original.itemID, in: folder) else { return state }
        guard let record = try await readItemMetadata(original.itemID, in: folder, includingDeletedItem: true)
        else { return .trashSourceAbsent }
        // The provider can omit descriptive metadata from a deleted item. Any
        // metadata it does return must still agree with the checked selection.
        guard record.id == original.itemID, record.deleted != nil, record.root == nil,
              original.isFolder ? record.file == nil : record.folder == nil,
              record.package == nil, record.remoteItem == nil,
              record.name.map({ $0.utf8.elementsEqual(original.originalName.utf8) }) ?? true,
              record.parentReference?.id.map({ $0 == parentID(in: folder) }) ?? true,
              record.parentReference?.driveId.map({ $0 == driveID }) ?? true,
              record.parentReference?.driveType.map({ $0 == "personal" }) ?? true,
              try await validate(folder) else { return .trashUnconfirmed }
        return .trashReportedDeleted
    }

    private func observeItem(_ id: String, in folder: OneDriveFolderLocation, observingFolder: Bool = false) async throws -> Item {
        guard let wire = try await readItemMetadata(id, in: folder),
              let item = Item(wire, drive: driveID, parent: parentID(in: folder)), item.id == id, item.isFolder == observingFolder
        else { throw OneDriveFailure.changed }
        return item
    }

    private func readItemMetadata(_ id: String, in folder: OneDriveFolderLocation, includingDeletedItem: Bool = false,
                                  includingBrowserAddress: Bool = false)
        async throws -> ItemReply? {
        guard Self.validID(id), isChildID(id, in: folder) else { throw OneDriveFailure.changed }
        let fields = includingDeletedItem ? Self.deletedItemFields : Self.selectedFields + (includingBrowserAddress ? ",webUrl" : "")
        let route = Self.url("/v1.0/drives/\(driveID)/items/\(id)", fields: fields, includingDeletedItem: includingDeletedItem)
        let limit = includingDeletedItem ? 16 << 10 : 64 << 10
        var request = try Self.graphRequest(route, bearer: bearer, expires: expires)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let reply = try await send(request, limit)
        try Task.checkCancellation()
        if reply.status == 404 { return nil }
        return try Self.decode(reply, limit: limit)
    }

    func submitFolder(_ intent: OneDrivePublicationIntent, in parent: OneDriveFolderLocation) async throws -> PublicationReply {
        guard allowsChanges, intent.account == account, intent.upload == nil, intent.rename == nil, intent.trash == nil, intent.move == nil,
              intent.matches(parent), OneDrivePublicationIntent.validName(intent.name) else {
            throw OneDriveFailure.changesUnavailable
        }
        let parentID = parentID(in: parent)
        var request = try Self.graphRequest(Self.url("/v1.0/drives/\(driveID)/items/\(parentID)/children"), bearer: bearer, expires: expires)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(CreateFolderArgument(name: intent.name))
        let limit = 64 << 10
        let result = try await send(request, limit)
        guard result.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if result.status == 409, (try? JSONDecoder().decode(ErrorReply.self, from: result.body))?.error.code == "nameAlreadyExists" {
            return .occupied
        }
        guard result.status == 201 else { throw OneDriveFailure.apiStatus(result.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: result.body), let folder = Item(wire, drive: driveID, parent: parentID),
              folder.isFolder, isChildID(folder.id, in: parent), folder.name.utf8.elementsEqual(intent.name.utf8)
        else { throw OneDriveFailure.changed }
        return .accepted(folder)
    }

    func submitEmptyText(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> PublicationReply {
        guard allowsChanges, intent.isEmptyTextFile, intent.upload == .emptyText,
              intent.account == account, intent.matches(folder), OneDrivePublicationIntent.validName(intent.name)
        else { throw OneDriveFailure.changesUnavailable }
        let parent = parentID(in: folder)
        let path = "/v1.0/drives/\(driveID)/items/\(parent):/\(intent.name):/content"
        var components = URLComponents(url: Self.url(path), resolvingAgainstBaseURL: false)!
        components.queryItems = [Self.refuseNameConflict]
        guard let url = components.url else { throw OneDriveFailure.invalidConfiguration }
        var request = try Self.graphRequest(url, bearer: bearer, expires: expires)
        request.httpMethod = "PUT"
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        request.httpBody = Data()
        guard Self.isCreateEmptyTextRequest(request) else { throw OneDriveFailure.invalidConfiguration }
        let limit = 64 << 10
        let reply = try await send(request, limit)
        guard reply.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if Self.isNameConflict(reply) || reply.status == 412 { return .occupied }
        guard reply.status == 201 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: reply.body),
              let file = Item(wire, drive: driveID, parent: parent), !file.isFolder, !file.isSharedOrPending,
              isChildID(file.id, in: folder), file.name.utf8.elementsEqual(intent.name.utf8), file.size == 0
        else { throw OneDriveFailure.changed }
        return .accepted(file)
    }

    func beginNewUpload(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation) async throws -> UploadAddress {
        guard allowsChanges, intent.account == account, intent.matches(folder), let upload = intent.upload,
              intent.isStagedUpload ? upload.isValidStaged : upload.isValid,
              OneDrivePublicationIntent.validName(intent.name) else { throw OneDriveFailure.changesUnavailable }
        let route = "/v1.0/drives/\(driveID)/items/\(parentID(in: folder)):/\(intent.name):/createUploadSession"
        var request = try Self.graphRequest(Self.url(route), bearer: bearer, expires: expires)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(CreateUploadArgument(item: .init(name: intent.name, fileSize: upload.length)))
        let limit = 32 << 10
        let response = try await send(request, limit)
        guard response.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if Self.isNameConflict(response) { throw OneDriveFailure.nameInUse }
        guard response.status == 200 else { throw OneDriveFailure.apiStatus(response.status) }
        guard let reply = try? JSONDecoder().decode(UploadSessionReply.self, from: response.body),
              reply.nextExpectedRanges.map({ $0 == ["0-"] }) ?? true,
              reply.uploadUrl.utf8.count <= 8_192, let address = URL(string: reply.uploadUrl),
              address.absoluteString == reply.uploadUrl, Self.isUploadAddress(address),
              let expiration = Self.uploadExpiration(reply.expirationDateTime) else { throw OneDriveFailure.unverifiedUploadAddress }
        try Task.checkCancellation()
        return .init(url: address, expiration: expiration)
    }

    func submitUpload(_ bytes: Data, with intent: OneDrivePublicationIntent, at address: UploadAddress,
                      in folder: OneDriveFolderLocation) async throws -> PublicationReply {
        guard allowsChanges, intent.account == account, intent.matches(folder), let upload = intent.upload, upload.length == bytes.count,
              upload.isValid, address.expiration > Date(), Self.isUploadAddress(address.url) else {
            throw OneDriveFailure.unverifiedUploadAddress
        }
        try Task.checkCancellation()
        let request = Self.uploadRequest(bytes, offset: 0, total: upload.length, address: address.url)
        let limit = 64 << 10
        let response = try await send(request, limit)
        guard response.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if Self.isNameConflict(response) { return .occupied }
        guard response.status == 201 else { throw OneDriveFailure.apiStatus(response.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: response.body),
              let file = Item(wire, drive: driveID, parent: parentID(in: folder)), isChildID(file.id, in: folder), !file.isFolder,
              file.name.utf8.elementsEqual(intent.name.utf8), file.size == Int64(upload.length) else { throw OneDriveFailure.changed }
        return .accepted(file)
    }

    func stagedUploadRequest(_ bytes: Data, offset: Int, with intent: OneDrivePublicationIntent, at address: UploadAddress,
        in folder: OneDriveFolderLocation) throws -> URLRequest {
        guard allowsChanges, intent.account == account, intent.matches(folder), intent.isStagedUpload,
              let upload = intent.upload, upload.isValidStaged, (0..<upload.length).contains(offset),
              offset.isMultiple(of: Self.uploadPartBytes), bytes.count == min(Self.uploadPartBytes, upload.length - offset),
              address.expiration > Date(), Self.isUploadAddress(address.url) else { throw OneDriveFailure.unverifiedUploadAddress }
        let request = Self.uploadRequest(bytes, offset: offset, total: upload.length, address: address.url)
        guard Self.uploadStatuses(for: request) != nil else { throw OneDriveFailure.invalidConfiguration }
        return request
    }

    private static func uploadRequest(_ bytes: Data, offset: Int, total: Int, address: URL) -> URLRequest {
        var request = URLRequest(url: address)
        request.httpMethod = "PUT"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(String(bytes.count), forHTTPHeaderField: "Content-Length")
        request.setValue(uploadRange(offset: offset, count: bytes.count, total: total), forHTTPHeaderField: "Content-Range")
        request.httpBody = bytes
        return request
    }

    private static func uploadRange(offset: Int, count: Int, total: Int) -> String {
        "bytes \(offset)-\(offset + count - 1)/\(total)"
    }

    static func uploadStatuses(for request: URLRequest) -> Set<Int>? {
        guard let url = request.url, isUploadAddress(url), request.httpMethod == "PUT", let body = request.httpBody,
              (1...uploadPartBytes).contains(body.count), request.value(forHTTPHeaderField: "Authorization") == nil,
              request.value(forHTTPHeaderField: "Cookie") == nil,
              request.value(forHTTPHeaderField: "Content-Length") == String(body.count),
              let range = request.value(forHTTPHeaderField: "Content-Range"), range.utf8.count <= 80,
              range.hasPrefix("bytes ") else { return nil }
        let fields = range.dropFirst(6).split(whereSeparator: { $0 == "-" || $0 == "/" })
        guard fields.count == 3, let offset = Int(fields[0]), let total = Int(fields[2]),
              (1...OneDriveUploadSelection.maximumSingleFileBytes).contains(total), (0..<total).contains(offset),
              body.count <= total - offset, range == uploadRange(offset: offset, count: body.count, total: total)
        else { return nil }
        if total <= OneDriveUploadSelection.maximumBytes {
            return offset == 0 && body.count == total ? [201, 409] : nil
        }
        guard offset.isMultiple(of: uploadPartBytes), body.count == min(uploadPartBytes, total - offset) else { return nil }
        return offset + body.count == total ? [201, 409] : [202, 409]
    }

    func sendStagedUploadPart(_ request: URLRequest, end: Int, with intent: OneDrivePublicationIntent,
        at address: UploadAddress, in folder: OneDriveFolderLocation) async throws -> StagedUploadReply {
        guard let upload = intent.upload, request.url == address.url, address.expiration > Date() else {
            throw OneDriveFailure.unverifiedUploadAddress
        }
        try Task.checkCancellation()
        let limit = 64 << 10
        let response = try await send(request, limit)
        guard response.body.count <= limit else { throw OneDriveFailure.responseLimit }
        if Self.isNameConflict(response) { return .occupied }
        if end < upload.length {
            guard response.status == 202,
                  let reply = try? JSONDecoder().decode(UploadProgressReply.self, from: response.body),
                  let expiration = Self.uploadExpiration(reply.expirationDateTime),
                  reply.nextExpectedRanges == ["\(end)-"] || reply.nextExpectedRanges == ["\(end)-\(upload.length - 1)"]
            else { throw OneDriveFailure.unexpectedReply }
            return .progress(.init(url: address.url, expiration: expiration))
        }
        // Only a creation receipt can confirm a new copy. A generic 200 is reviewed separately.
        guard response.status == 201 else { throw OneDriveFailure.apiStatus(response.status) }
        guard let wire = try? JSONDecoder().decode(ItemReply.self, from: response.body), let id = wire.id,
              Self.validID(id), isChildID(id, in: folder), wire.name?.utf8.elementsEqual(intent.name.utf8) == true,
              wire.size == Int64(upload.length), wire.file != nil, wire.folder == nil, wire.remoteItem == nil,
              wire.root == nil, wire.package == nil, wire.deleted == nil,
              wire.parentReference.map({ $0.id == parentID(in: folder) && $0.driveId == driveID }) != false
        else { throw OneDriveFailure.changed }
        return .accepted(id)
    }

    func verifyNewFile(_ accepted: Item, with intent: OneDrivePublicationIntent, bytes: Data, in folder: OneDriveFolderLocation)
        async throws -> Bool {
        guard let upload = intent.upload, case .item(let byName) = try await checkName(intent.name, in: folder),
              byName.id == accepted.id, byName.name.utf8.elementsEqual(accepted.name.utf8), !byName.isFolder,
              byName.witness?.matches(upload) == true else { return false }
        guard try await read(byName, in: folder, atMost: OneDriveUploadSelection.maximumBytes) == bytes,
              case .item(let again) = try await checkName(intent.name, in: folder), byName.matchesVersion(again) else { return false }
        return try await validate(folder)
    }

    func verifyNewFolder(_ accepted: Item, in folder: OneDriveFolderLocation) async throws -> Bool {
        guard case .item(let byName) = try await checkName(accepted.name, in: folder), byName.isFolder, byName.id == accepted.id,
              byName.name.utf8.elementsEqual(accepted.name.utf8) else { return false }
        let url = Self.url("/v1.0/drives/\(driveID)/items/\(accepted.id)/children", fields: "id", limit: 1)
        let empty: Collection<ItemReply> = try await get(url, limit: 16 << 10)
        guard empty.value.isEmpty, empty.continuation == nil else { return false }
        let byIDURL = Self.url("/v1.0/drives/\(driveID)/items/\(accepted.id)", fields: Self.selectedFields)
        let live: ItemReply = try await get(byIDURL, limit: 64 << 10)
        guard let checked = Item(live, drive: driveID, parent: parentID(in: folder)), checked.isFolder, checked.id == accepted.id,
              checked.name.utf8.elementsEqual(accepted.name.utf8) else { return false }
        return try await validate(folder)
    }

    func publicationState(_ intent: OneDrivePublicationIntent, in folder: OneDriveFolderLocation,
                          compareBytes: Bool = true, receiving receive: Stream? = nil, expectedID: String? = nil,
                          confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> OneDrivePublicationState {
        if intent.trash != nil { return try await reviewTrashState(intent, in: folder) }
        if intent.versionRestore != nil { return try await versionRestoreState(intent, in: folder) }
        if intent.rename != nil { return try await renameState(intent, in: folder) }
        if let target = intent.moveDestination(in: folder.connectionID) { return try await moveState(intent, in: target) }
        guard intent.account == account, intent.matches(folder) else { throw OneDriveFailure.changed }
        try await validate(folder)
        let found = try await checkName(intent.name, in: folder)
        try await validate(folder)
        switch found {
        case .vacant: return .nameVacant
        case .item(let item):
            guard item.name.utf8.elementsEqual(intent.name.utf8) else { return .differentItemVisible }
            guard let upload = intent.upload else { return item.isFolder ? .folderVisible : .differentItemVisible }
            if intent.isStagedUpload {
                guard compareBytes, let receive, !item.isFolder, !item.isSharedOrPending, expectedID.map({ item.id == $0 }) != false,
                      (item.witness ?? item.stagedWitness)?.matches(upload) == true else { return .differentItemVisible }
                return try await verifyStagedFile(item, matches: upload, in: folder, receiving: receive, confirming: current)
                    ? .matchingFileVisible : .differentItemVisible
            }
            guard compareBytes, !item.isFolder, item.witness?.matches(upload) == true else { return .differentItemVisible }
            let contents = try await read(item, in: folder, atMost: OneDriveUploadSelection.maximumBytes)
            guard Data(SHA256.hash(data: contents)) == upload.sha256,
                  case .item(let again) = try await checkName(intent.name, in: folder), item.matchesVersion(again)
            else { return .differentItemVisible }
            try await validate(folder)
            return .matchingFileVisible
        case .other: return .differentItemVisible
        }
    }

    private func verifyStagedFile(_ file: Item, matches upload: OneDriveUploadFingerprint, in folder: OneDriveFolderLocation,
        receiving receive: Stream, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Bool {
        guard try await validate(folder) else { return false }
        let digest = ProviderStreamDigest(length: upload.length, changed: OneDriveFailure.changed)
        let usesStagedWitness = file.stagedWitness != nil
        try await receiveCheckedFile(file, in: folder, stagedDownload: usesStagedWitness, receiving: receive,
            confirming: current, progress: nil) { try await digest.append($0, at: $1) }
        guard try await digest.digest() == upload.sha256,
              case .item(let again) = try await checkName(file.name, in: folder), !again.isSharedOrPending,
              file.matchesVersion(again, forStagedDownload: usesStagedWitness), try await validate(folder), await current()
        else { return false }
        return true
    }

    private func checkName(_ name: String, in folder: OneDriveFolderLocation) async throws -> FolderSlot {
        guard OneDrivePublicationIntent.validName(name) else { throw OneDriveFailure.changed }
        let parentID = parentID(in: folder)
        let route = folder.isRoot ? "root" : "items/\(parentID)"
        let url = Self.url("/v1.0/drives/\(driveID)/\(route):/\(name)", fields: Self.selectedFields)
        var request = try Self.graphRequest(url, bearer: bearer, expires: expires)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let limit = 64 << 10
        let reply = try await send(request, limit)
        if reply.status == 404 { return .vacant }
        guard reply.status == 200 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard reply.body.count <= limit, let wire = try? JSONDecoder().decode(ItemReply.self, from: reply.body),
              let id = wire.id, Self.validID(id), isChildID(id, in: folder), let spelling = wire.name,
              OneDrivePublicationIntent.matches(name, spelling), wire.parentReference?.driveId == driveID,
              wire.parentReference?.id == parentID else { throw OneDriveFailure.changed }
        if let item = Item(wire, drive: driveID, parent: parentID) { return .item(item) }
        return .other
    }

    private func parentID(in folder: OneDriveFolderLocation) -> String { folder.segments.last?.id ?? rootID }

    private func isChildID(_ id: String, in folder: OneDriveFolderLocation) -> Bool {
        id != rootID && !folder.segments.contains { $0.id == id }
    }

    private static func isNameConflict(_ reply: BoundedProviderHTTPS.Reply) -> Bool {
        reply.status == 409 && (try? JSONDecoder().decode(ErrorReply.self, from: reply.body))?.error.code == "nameAlreadyExists"
    }

    private static func parseDate(_ value: String) -> Date? {
        guard value.utf8.count <= 64 else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
    }

    private static func uploadExpiration(_ value: String) -> Date? {
        guard let date = parseDate(value), date > Date(), date.timeIntervalSinceNow <= 7 * 24 * 3600 else { return nil }
        return date
    }
}

private struct OneDriveGraph: Sendable {
    typealias Transport = @Sendable (URLRequest, Int) async throws -> BoundedProviderHTTPS.Reply
    typealias Stream = @Sendable (URLRequest, Int, @Sendable (BoundedProviderHTTPS.Reply) throws -> Void,
                                  @Sendable (Data, Int) async throws -> Void) async throws -> Void
    private static let selectedFields = "id,name,folder,file,remoteItem,package,deleted,root,parentReference,size,lastModifiedDateTime,eTag,cTag,shared,pendingOperations"
    private static let deletedItemFields = "id,name,deleted,parentReference,folder,remoteItem,package,root"
    private static let pageSize = 100
    private static let maximumPages = 6
    private static let maximumDepth = 12

    private let send: Transport
    private let bearer: String
    private let expires: ContinuousClock.Instant
    private let driveID: String
    private let rootID: String
    fileprivate let allowsChanges: Bool
    private let accountDisplayName: String?
    private let storageAtSignIn: OneDriveStorageStatus?
    var account: Data { Data(SHA256.hash(data: Data("OneDrive Personal\n\(driveID)\n\(rootID)".utf8))) }

    private struct TokenReply: Decodable {
        let access_token: String
        let token_type: String
        let expires_in: Int
        let scope: String
        let refresh_token: String?
        let id_token: String?
    }

    private struct Drive: Decodable {
        struct Owner: Decodable {
            struct User: Decodable { let displayName: String? }
            let user: User?
        }

        let id: String
        let driveType: String
        let owner: Owner?
        let quota: StorageReply.Quota?

        private enum CodingKeys: String, CodingKey { case id, driveType, owner, quota }

        init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(String.self, forKey: .id)
            driveType = try fields.decode(String.self, forKey: .driveType)
            owner = try? fields.decode(Owner.self, forKey: .owner)
            quota = try? fields.decode(StorageReply.Quota.self, forKey: .quota)
        }
    }

    private struct Collection<Value: Decodable>: Decodable {
        enum CodingKeys: String, CodingKey { case value, continuation = "@odata.nextLink" }
        let value: [Value]
        let continuation: String?
    }

    fileprivate struct ItemReply: Decodable {
        struct Facet: Decodable {
            private enum Field: CodingKey { case object }
            init(from decoder: any Decoder) throws { _ = try decoder.container(keyedBy: Field.self) }
        }
        struct Parent: Decodable {
            let id: String?
            let driveId: String?
            let driveType: String?
        }
        struct File: Decodable {
            struct Hashes: Decodable {
                let quickXorHash: String?
                let sha1Hash: String?
            }
            let hashes: Hashes?
            let mimeType: String?
        }
        struct Folder: Decodable {
            private enum Field: CodingKey { case childCount }
            let childCount: Int?

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: Field.self)
                let count = try? fields.decode(Int32.self, forKey: .childCount)
                childCount = count.flatMap { $0 >= 0 ? Int($0) : nil }
            }
        }
        struct SpecialFolder: Decodable { let name: String? }
        let id: String?
        let name: String?
        let size: Int64?
        let lastModifiedDateTime: String?
        let folder: Folder?
        let file: File?
        let root: Facet?
        let remoteItem: Facet?
        let deleted: Facet?
        let package: Facet?
        let parentReference: Parent?
        let eTag: String?
        let cTag: String?
        let shared: Facet?
        let pendingOperations: Facet?
        let webUrl: String?
        let specialFolder: SpecialFolder?
    }

    private struct MediaReply: Decodable {
        private enum Field: String, CodingKey { case image, photo, video, audio }
        private struct Dimensions: Decodable { let width: Int?; let height: Int? }
        private struct Photo: Decodable { let takenDateTime: String? }
        private struct Video: Decodable {
            let width: Int?
            let height: Int?
            let duration: Int?
            let frameRate: Double?
        }
        private struct Audio: Decodable {
            let duration: Int?
            let artist: String?
            let album: String?
        }
        let item: ItemReply
        private let image: Dimensions?
        private let photo: Photo?
        private let video: Video?
        private let audio: Audio?

        init(from decoder: any Decoder) throws {
            item = try ItemReply(from: decoder)
            let values = try decoder.container(keyedBy: Field.self)
            image = try? values.decode(Dimensions.self, forKey: .image)
            photo = try? values.decode(Photo.self, forKey: .photo)
            video = try? values.decode(Video.self, forKey: .video)
            audio = try? values.decode(Audio.self, forKey: .audio)
        }

        func details(_ kind: OneDriveMediaDetails.Kind) -> OneDriveMediaDetails {
            switch kind {
            case .image:
                let date = photo?.takenDateTime.flatMap { text -> Date? in
                    guard text.utf8.count <= 40 else { return nil }
                    return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
                        ?? (try? Date.ISO8601FormatStyle().parse(text))
                }
                return .init(kind: kind, dimensions: Self.dimensions(image?.width, image?.height), durationMilliseconds: nil,
                    framesPerSecond: nil, captureDate: date, artist: nil, album: nil)
            case .video:
                let rate = video?.frameRate.flatMap { $0.isFinite && $0 > 0 && $0 <= 10_000 ? $0 : nil }
                return .init(kind: kind, dimensions: Self.dimensions(video?.width, video?.height),
                    durationMilliseconds: Self.duration(video?.duration), framesPerSecond: rate, captureDate: nil,
                    artist: nil, album: nil)
            case .audio:
                return .init(kind: kind, dimensions: nil, durationMilliseconds: Self.duration(audio?.duration),
                    framesPerSecond: nil, captureDate: nil, artist: Self.displayText(audio?.artist), album: Self.displayText(audio?.album))
            }
        }

        private static func dimensions(_ width: Int?, _ height: Int?) -> OneDriveMediaDetails.Dimensions? {
            guard let width, let height, (1...1_000_000).contains(width), (1...1_000_000).contains(height) else { return nil }
            return .init(width: width, height: height)
        }

        private static func duration(_ value: Int?) -> Int? {
            value.flatMap { (1...2_678_400_000).contains($0) ? $0 : nil }
        }

        private static func displayText(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespaces), (1...256).contains(text.utf8.count),
                  !text.unicodeScalars.contains(where: {
                    switch $0.properties.generalCategory {
                    case .control, .format, .lineSeparator, .paragraphSeparator: true
                    default: false
                    }
                  }) else { return nil }
            return text
        }
    }

    struct Item: Sendable {
        let id: String
        let name: String
        let size: Int64?
        let modifiedAt: Date?
        let isFolder: Bool
        let witness: OneDriveContentWitness?
        let stagedWitness: OneDriveContentWitness?
        let isSharedOrPending: Bool
        let isPending: Bool
        let metadataTag: String?
        let mediaKind: OneDriveMediaDetails.Kind?
        let folderRevision: OneDriveFolderRevision?
        let childCount: Int?
        var canRename: Bool { renameRevision != nil }
        var isEmptyMoveFolder: Bool { isFolder && childCount == 0 && canRename }

        var renameRevision: OneDriveItemRevision? {
            guard !isSharedOrPending, OneDrivePublicationIntent.validName(name) else { return nil }
            if isFolder, let folderRevision, let tag = WebDAVETag(folderRevision.itemTag), tag.isStrong {
                return .init(itemID: id, originalName: name, itemTag: tag.value,
                    contentFingerprint: Data(SHA256.hash(data: Data(folderRevision.contentTag.utf8))), kind: .folder)
            }
            guard let witness, let tag = witness.conditionalItemTag else { return nil }
            return .init(itemID: id, originalName: name, itemTag: tag, contentFingerprint: witness.contentFingerprint)
        }
        var canDuplicateData: Bool {
            !isSharedOrPending && OneDrivePublicationIntent.validName(name)
                && witness.map { (1...OneDriveUploadSelection.maximumBytes).contains($0.length) } == true
        }
        var stagedCopyLength: Int? {
            guard !isSharedOrPending, OneDrivePublicationIntent.validName(name),
                  let length = (witness ?? stagedWitness)?.length, OneDriveUploadSelection.stagedSizes.contains(length) else { return nil }
            return length
        }

        fileprivate init?(_ wire: ItemReply, drive: String, parent: String?) {
            guard let id = wire.id, OneDriveGraph.validID(id), let name = wire.name,
                  (1...512).contains(name.utf8.count), name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
                  !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  wire.remoteItem == nil, wire.deleted == nil, wire.package == nil,
                  wire.size.map({ $0 >= 0 }) ?? true,
                  (wire.folder == nil) != (wire.file == nil) else { return nil }
            if let parent {
                guard wire.root == nil, let actual = wire.parentReference, actual.id == parent, actual.driveId == drive,
                      actual.driveType.map({ $0 == "personal" }) ?? true else { return nil }
            } else {
                guard wire.root != nil, wire.folder != nil, wire.parentReference?.id == nil,
                      wire.parentReference?.driveId.map({ $0 == drive }) ?? true,
                      wire.parentReference?.driveType.map({ $0 == "personal" }) ?? true else { return nil }
            }
            self.id = id
            self.name = name
            size = wire.size
            modifiedAt = wire.lastModifiedDateTime.flatMap {
                (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                    ?? (try? Date.ISO8601FormatStyle().parse($0))
            }
            isFolder = wire.folder != nil
            childCount = wire.folder?.childCount
            isPending = wire.pendingOperations != nil
            isSharedOrPending = wire.shared != nil || isPending
            metadataTag = wire.eTag.flatMap { OneDriveContentWitness.validTag($0) ? $0 : nil }
            mediaKind = wire.file?.mimeType.flatMap { mime in
                guard mime.utf8.count <= 100,
                      let slash = mime.firstIndex(of: "/"), !mime[mime.index(after: slash)...].isEmpty else { return nil }
                return OneDriveMediaDetails.Kind(rawValue: String(mime[..<slash]).lowercased())
            }
            folderRevision = isFolder ? .init(itemTag: wire.eTag, contentTag: wire.cTag) : nil
            witness = isFolder ? nil : .init(itemTag: wire.eTag, contentTag: wire.cTag, length: wire.size,
                quickXor: wire.file?.hashes?.quickXorHash, sha1: wire.file?.hashes?.sha1Hash)
            if !isFolder, let length = wire.size, OneDriveSession.stagedDownloadSizes.contains(Int(length)) {
                stagedWitness = .init(itemTag: wire.eTag, contentTag: wire.cTag, length: length,
                    quickXor: wire.file?.hashes?.quickXorHash, sha1: wire.file?.hashes?.sha1Hash,
                    maximumBytes: OneDriveSession.stagedDownloadSizes.upperBound)
            } else { stagedWitness = nil }
        }

        func matchesVersion(_ other: Self, forStagedDownload: Bool = false) -> Bool {
            let selected = forStagedDownload ? stagedWitness : witness
            return !isFolder && !other.isFolder && id == other.id && name.utf8.elementsEqual(other.name.utf8)
                && selected != nil && selected == (forStagedDownload ? other.stagedWitness : other.witness)
        }

        func matchesRenameObservation(_ other: Self) -> Bool {
            if !isFolder { return matchesVersion(other) }
            return other.isFolder && id == other.id && name.utf8.elementsEqual(other.name.utf8)
                && folderRevision != nil && folderRevision == other.folderRevision && !isSharedOrPending && !other.isSharedOrPending
        }

        func matchesOriginalRevision(_ intent: OneDriveItemRevision) -> Bool {
            name.utf8.elementsEqual(intent.originalName.utf8) && renameRevision == intent
        }

        func matchesRenamedRevision(_ intent: OneDriveItemRevision) -> Bool {
            guard let current = renameRevision else { return false }
            return current.kind == intent.kind && current.itemID == intent.itemID
                && current.contentFingerprint == intent.contentFingerprint && current.itemTag != intent.itemTag
        }
    }

    static func connect(tokenRequest: URLRequest, allowsChanges: Bool, remembersSignIn: Bool, send: @escaping Transport)
        async throws -> (graph: Self, refreshToken: String?) {
        let budget = 32 << 10
        let reply = try await send(tokenRequest, budget)
        guard reply.status == 200 else {
            throw reply.status == 400 || reply.status == 401 ? OneDriveFailure.incompleteGrant : .apiStatus(reply.status)
        }
        guard reply.body.count <= budget, let token = try? JSONDecoder().decode(TokenReply.self, from: reply.body),
              token.token_type.lowercased() == "bearer", token.id_token == nil,
              remembersSignIn ? token.refresh_token.map(OneDriveSavedGrant.validRefreshToken) == true : token.refresh_token == nil,
              (1...86_400).contains(token.expires_in), (1...16_384).contains(token.access_token.utf8.count),
              token.access_token.utf8.allSatisfy({ NativeOAuthPKCE.isUnreserved($0) || [43, 47, 61].contains($0) }),
              OneDriveConsent.acceptsScope(token.scope, allowsChanges: allowsChanges, remembersSignIn: remembersSignIn)
        else { throw OneDriveFailure.incompleteGrant }
        let expires = ContinuousClock.now + .seconds(token.expires_in)
        let discover = Self.url("/v1.0/me/drives", fields: "id,driveType,owner,quota", limit: 4)
        let discovery: Collection<Drive> = try await fetch(discover, bearer: token.access_token, expires: expires,
            send: send, limit: 32 << 10)
        guard discovery.continuation == nil, discovery.value.count == 1, let drive = discovery.value.first,
              drive.driveType == "personal", validID(drive.id) else { throw OneDriveFailure.personalDriveUnavailable }
        let rootURL = Self.url("/v1.0/drives/\(drive.id)/root", fields: selectedFields)
        let wire: ItemReply = try await fetch(rootURL, bearer: token.access_token, expires: expires, send: send, limit: 64 << 10)
        guard let root = Item(wire, drive: drive.id, parent: nil) else { throw OneDriveFailure.personalDriveUnavailable }
        return (.init(send: send, bearer: token.access_token, expires: expires, driveID: drive.id, rootID: root.id,
            allowsChanges: allowsChanges, accountDisplayName: ConnectionNickname.normalized(drive.owner?.user?.displayName),
            storageAtSignIn: drive.quota?.status), token.refresh_token)
    }

    func list(_ folder: OneDriveFolderLocation, maximumPages: Int = Self.maximumPages, downloadRevision: OneDriveFolderRevision? = nil)
        async throws -> OneDrivePage {
        guard folder.nameSearch == nil, folder.segments.count <= Self.maximumDepth else { throw OneDriveFailure.responseLimit }
        let initiallyUnshared = try await validate(folder, matchingRevision: downloadRevision)
        guard downloadRevision == nil || initiallyUnshared else { throw OneDriveFailure.folderDownloadUnavailable }
        let parent = parentID(in: folder)
        let path = "/v1.0/drives/\(driveID)/items/\(parent)/children"
        let pageSize = downloadRevision == nil ? Self.pageSize
            : CloudFolderDownloadProducer.maximumFiles + CloudFolderDownloadProducer.maximumFolders + 1
        var next = Self.url(path, fields: Self.selectedFields, limit: pageSize)
        var seenLinks: Set<URL> = [next], seenIDs: Set<String> = []
        var rows: [OneDriveItem] = []
        var incomplete = false
        for number in 1...maximumPages {
            let reply: Collection<ItemReply> = try await get(next, limit: 1 << 20)
            guard reply.value.count <= pageSize else { throw OneDriveFailure.responseLimit }
            for wire in reply.value {
                guard let item = Item(wire, drive: driveID, parent: parent),
                      item.id != rootID, !folder.segments.contains(where: { $0.id == item.id }) else {
                    incomplete = true
                    continue
                }
                guard seenIDs.insert(item.id).inserted else { throw OneDriveFailure.unexpectedReply }
                rows.append(.init(item, in: folder))
            }
            guard let link = reply.continuation else { break }
            if downloadRevision != nil && rows.count >= pageSize { incomplete = true; break }
            next = try Self.continuation(link, for: path, pageSize: pageSize)
            guard seenLinks.insert(next).inserted else { throw OneDriveFailure.unexpectedReply }
            if number == maximumPages { incomplete = true }
        }
        let stillUnshared = try await validate(folder, matchingRevision: downloadRevision)
        guard downloadRevision == nil || stillUnshared else { throw OneDriveFailure.folderDownloadUnavailable }
        let ancestors = (0...folder.segments.count).map {
            OneDriveFolderLocation(connectionID: folder.connectionID, segments: Array(folder.segments.prefix($0)))
        }
        return .init(id: UUID(), path: ancestors, items: rows, isIncomplete: incomplete,
            canCreateFolder: allowsChanges && initiallyUnshared && stillUnshared && OneDrivePublicationIntent.supports(folder),
            reconnectIdentity: .init(account: account), accountDisplayName: accountDisplayName, storageAtSignIn: storageAtSignIn)
    }

    func listSpecialFolder(_ special: OneDriveSpecialFolder, connectionID: UUID) async throws -> OneDrivePage {
        let url = Self.url("/v1.0/me/drive/special/\(special.rawValue)", fields: Self.selectedFields + ",specialFolder")
        func readAlias() async throws -> (selection: Item, parent: String) {
            let wire: ItemReply
            do { wire = try await get(url, limit: 64 << 10) }
            catch let failure as OneDriveFailure where failure == .accessDenied || failure == .changed {
                throw OneDriveFailure.specialFolderUnavailable
            }
            guard wire.specialFolder?.name == special.rawValue, let parent = wire.parentReference?.id,
                  Self.validID(parent), let item = Item(wire, drive: driveID, parent: parent),
                  item.id != rootID, item.isFolder, !item.isPending else { throw OneDriveFailure.specialFolderUnavailable }
            return (item, parent)
        }
        let original = try await readAlias()
        var parent = original.parent
        var seen = Set([original.selection.id])
        var trail: [OneDriveFolderLocation.Segment] = [.init(id: original.selection.id, name: original.selection.name)]
        while parent != rootID {
            guard trail.count < Self.maximumDepth, seen.insert(parent).inserted else { throw OneDriveFailure.specialFolderUnavailable }
            let address = Self.url("/v1.0/drives/\(driveID)/items/\(parent)", fields: Self.selectedFields)
            let wire: ItemReply = try await get(address, limit: 64 << 10)
            guard let next = wire.parentReference?.id, Self.validID(next),
                  let ancestor = Item(wire, drive: driveID, parent: next), ancestor.id == parent, ancestor.isFolder, !ancestor.isPending
            else { throw OneDriveFailure.specialFolderUnavailable }
            trail.append(.init(id: ancestor.id, name: ancestor.name))
            parent = next
        }
        let folder = OneDriveFolderLocation(connectionID: connectionID, segments: Array(trail.reversed()))
        let page = try await list(folder)
        let checked = try await readAlias()
        guard checked.parent == original.parent, checked.selection.id == original.selection.id,
              checked.selection.name.utf8.elementsEqual(original.selection.name.utf8) else { throw OneDriveFailure.changed }
        try await validate(folder)
        return page
    }

    func captureFolderDownload(_ source: OneDriveFolderDownloadSnapshot.Folder,
                               deadline: ContinuousClock.Instant = .now + .seconds(60),
                               maximumSubfolderDepth: Int? = nil) async throws -> OneDriveFolderDownloadSnapshot {
        try Task.checkCancellation()
        guard source.location.nameSearch == nil, let root = source.location.segments.last else {
            throw OneDriveFailure.folderDownloadUnavailable
        }
        let limits = CloudFolderDownloadProducer.self
        var nodes: [DownloadTreeManifest.Node] = []
        var folders: [OneDriveFolderDownloadSnapshot.Folder] = []
        var files: [OneDriveFolderDownloadSnapshot.File] = []
        var knownIDs: Set<String> = [root.id]
        var remainingBytes = CloudDownloadProducer.maximumBufferedBytes

        func capture(_ folder: OneDriveFolderDownloadSnapshot.Folder, at relative: [Data]) async throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw OneDriveFailure.unavailable }
            guard relative.count <= limits.maximumDepth, folders.count <= limits.maximumFolders
            else { throw OneDriveFailure.folderDownloadUnavailable }
            let listing = try await list(folder.location, maximumPages: 2, downloadRevision: folder.revision)
            guard !listing.isIncomplete, listing.items.count <= limits.maximumFiles + limits.maximumFolders,
                  relative.count < limits.maximumDepth || listing.items.isEmpty else { throw OneDriveFailure.folderDownloadUnavailable }
            folders.append(folder)
            nodes.append(.init(components: relative, size: nil))
            for row in listing.items.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
                let name = Data(row.name.utf8)
                guard DownloadTreeManifest.localName(name) != nil, !row.entry.isSharedOrPending,
                      knownIDs.insert(row.entry.id).inserted else { throw OneDriveFailure.folderDownloadUnavailable }
                let components = relative + [name]
                if let child = row.folder {
                    if let maximumSubfolderDepth, components.count > maximumSubfolderDepth { throw OneDriveFailure.folderPaneCopyUnavailable }
                    guard let revision = row.entry.folderRevision else { throw OneDriveFailure.folderDownloadUnavailable }
                    try await capture(.init(location: child, revision: revision), at: components)
                } else {
                    guard files.count < limits.maximumFiles, let witness = row.entry.witness, witness.length <= remainingBytes
                    else { throw OneDriveFailure.folderDownloadUnavailable }
                    remainingBytes -= witness.length
                    nodes.append(.init(components: components, size: UInt64(witness.length)))
                    files.append(.init(entry: row.entry, parent: folder))
                }
            }
        }

        try await capture(source, at: [])
        guard try await validate(source.location, matchingRevision: source.revision) else {
            throw OneDriveFailure.folderDownloadUnavailable
        }
        guard ContinuousClock.now < deadline else { throw OneDriveFailure.unavailable }
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw OneDriveFailure.folderDownloadUnavailable }
        return .init(manifest: manifest, folders: folders, files: files)
    }

    static func filenameQuery(_ text: String) -> String? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...120).contains(query.utf8.count), !query.contains("/"), !query.contains("\\"),
              !query.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return query
    }

    /// Uses only the existing checked folder metadata API. The search text
    /// never leaves Traverse, and none of its rows can read or write a file.
    func findNames(_ text: String, beneath scope: OneDriveFolderLocation) async throws -> OneDrivePage {
        guard let query = Self.filenameQuery(text), scope.nameSearch == nil,
              scope.segments.count <= Self.maximumDepth else { throw OneDriveFailure.changed }
        let collection = OneDriveFolderLocation(connectionID: scope.connectionID, segments: scope.segments, nameSearch: query)
        let deadline = ContinuousClock.now + .seconds(12)
        let maximumDepth = min(scope.segments.count + 3, Self.maximumDepth)
        let locale = Locale(identifier: "en_US_POSIX")
        // One page plus two complete route checks per folder. Keep one
        // further route check in reserve to verify the search scope at return.
        var callsRemaining = 72 - (scope.segments.count + 1)
        var folders = [scope], cursor = 0
        var seenIDs = Set<String>(), matches: [String: OneDriveItem] = [:]
        var incomplete = false
        while cursor < folders.count {
            try Task.checkCancellation()
            let folder = folders[cursor]
            let cost = 2 * (folder.segments.count + 1) + 1
            guard cursor < 12, cost <= callsRemaining, ContinuousClock.now < deadline else { incomplete = true; break }
            cursor += 1
            callsRemaining -= cost
            let observed: OneDrivePage
            do { observed = try await list(folder, maximumPages: 1) }
            catch let failure as OneDriveFailure where folder != scope && (failure == .changed || failure == .accessDenied) {
                incomplete = true
                continue
            }
            incomplete = incomplete || observed.isIncomplete
            for row in observed.items {
                let item = row.entry
                guard seenIDs.insert(item.id).inserted else {
                    matches.removeValue(forKey: item.id)
                    incomplete = true
                    continue
                }
                if let child = row.folder {
                    if child.segments.count <= maximumDepth { folders.append(child) }
                    else { incomplete = true }
                }
                guard item.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil else { continue }
                guard matches.count < 100 else { incomplete = true; continue }
                matches[item.id] = .init(item, in: folder, isSearchResult: true)
            }
        }
        try await validate(scope)
        let ancestors = (0...scope.segments.count).map {
            OneDriveFolderLocation(connectionID: scope.connectionID, segments: Array(scope.segments.prefix($0)))
        }
        let ordered = matches.values.sorted { ($0.name, $0.containingPath ?? "", $0.entry.id) < ($1.name, $1.containingPath ?? "", $1.entry.id) }
        return .init(id: UUID(), path: ancestors + [collection], items: ordered, isIncomplete: incomplete,
            canCreateFolder: false, reconnectIdentity: .init(account: account), accountDisplayName: accountDisplayName, storageAtSignIn: storageAtSignIn)
    }

    // A folder remains browseable when Graph reports sharing or a pending
    // operation. Creation must recheck the whole route before making a request.
    @discardableResult
    private func validate(_ folder: OneDriveFolderLocation, matchingRevision: OneDriveFolderRevision? = nil) async throws -> Bool {
        let root: ItemReply = try await get(Self.url("/v1.0/drives/\(driveID)/root", fields: Self.selectedFields), limit: 64 << 10)
        guard let root = Item(root, drive: driveID, parent: nil), root.id == rootID else { throw OneDriveFailure.changed }
        var unshared = !root.isSharedOrPending
        var parent = root
        for segment in folder.segments {
            guard Self.validID(segment.id), parent.id != segment.id else { throw OneDriveFailure.changed }
            let url = Self.url("/v1.0/drives/\(driveID)/items/\(segment.id)", fields: Self.selectedFields)
            let wire: ItemReply = try await get(url, limit: 64 << 10)
            guard let checked = Item(wire, drive: driveID, parent: parent.id), checked.isFolder,
                  checked.id == segment.id, checked.name.utf8.elementsEqual(segment.name.utf8) else {
                throw OneDriveFailure.changed
            }
            unshared = unshared && !checked.isSharedOrPending
            parent = checked
        }
        if let matchingRevision, parent.folderRevision != matchingRevision { throw OneDriveFailure.changed }
        return unshared
    }

    func read(_ file: Item, in folder: OneDriveFolderLocation, atMost limit: Int, requiringUnshared: Bool = false,
              downloadFolderRevision: OneDriveFolderRevision? = nil) async throws -> Data {
        guard let witness = file.witness, witness.length <= limit else { throw OneDriveFailure.unsupportedFile }
        try await checkSelectedItem(file, in: folder, requiringUnshared: requiringUnshared, downloadRevision: downloadFolderRevision)
        let body = try await readContent(at: itemPath(file) + "/content", length: witness.length)
        guard try witness.matches(body) else { throw OneDriveFailure.changed }
        try await checkSelectedItem(file, in: folder, requiringUnshared: requiringUnshared, downloadRevision: downloadFolderRevision)
        return body
    }

    func receiveFile(_ file: Item, in folder: OneDriveFolderLocation, into spool: ProviderTransferSpool, receiving receive: Stream,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?) async throws {
        try await receiveCheckedFile(file, in: folder, stagedDownload: true, receiving: receive,
            confirming: current, progress: progress) { try await spool.append($0, offset: $1) }
    }

    fileprivate func receiveCheckedFile(_ file: Item, in folder: OneDriveFolderLocation, stagedDownload: Bool,
        requiringUnshared: Bool = false, receiving receive: Stream,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?,
        appending append: @escaping @Sendable (Data, Int) async throws -> Void) async throws {
        guard let witness = stagedDownload ? file.stagedWitness : file.witness else { throw OneDriveFailure.unsupportedFile }
        try await checkSelectedItem(file, in: folder, requiringUnshared: requiringUnshared, stagedDownload: stagedDownload)
        let verification = OneDriveContentWitness.Stream(witness)
        try await receiveContent(at: itemPath(file) + "/content", length: witness.length, receiving: receive,
            confirming: current, progress: progress) { chunk, offset in
            try await verification.append(chunk, at: offset)
            try await append(chunk, offset)
        }
        guard await current(), await verification.matches() else { throw OneDriveFailure.changed }
        try await checkSelectedItem(file, in: folder, requiringUnshared: requiringUnshared, stagedDownload: stagedDownload)
        guard await current() else { throw OneDriveFailure.changed }
    }

    private func receiveContent(at path: String, length: Int, receiving receive: Stream,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?,
        appending append: @escaping @Sendable (Data, Int) async throws -> Void) async throws {
        guard await current() else { throw OneDriveFailure.changed }
        let request = try await mediaRequest(at: path)
        guard await current() else { throw OneDriveFailure.changed }
        try await receive(request, length, { reply in
            try Self.checkContentReply(reply, length: length)
        }, { chunk, offset in
            try await append(chunk, offset)
            let received = offset + chunk.count
            if received == length || received >> 20 != offset >> 20 {
                guard await current() else { throw OneDriveFailure.changed }
                await progress?(received, length)
            }
        })
        guard await current() else { throw OneDriveFailure.changed }
    }

    private func itemPath(_ file: Item) -> String { "/v1.0/drives/\(driveID)/items/\(file.id)" }

    fileprivate func checkSelectedItem(_ file: Item, in folder: OneDriveFolderLocation, requiringUnshared: Bool = false,
                                       downloadRevision: OneDriveFolderRevision? = nil, stagedDownload: Bool = false) async throws {
        let parent = folder.segments.last?.id ?? rootID
        let unshared = try await validate(folder, matchingRevision: downloadRevision)
        if requiringUnshared && !unshared { throw OneDriveFailure.changesUnavailable }
        if downloadRevision != nil && !unshared { throw OneDriveFailure.folderDownloadUnavailable }
        let metadata: ItemReply = try await get(Self.url(itemPath(file), fields: Self.selectedFields), limit: 64 << 10)
        guard let current = Item(metadata, drive: driveID, parent: parent), file.matchesVersion(current, forStagedDownload: stagedDownload),
              !requiringUnshared || current.canDuplicateData || current.stagedCopyLength != nil,
              downloadRevision == nil || !current.isSharedOrPending else {
            throw OneDriveFailure.changed
        }
    }

    private func readContent(at path: String, length: Int) async throws -> Data {
        let reply = try await send(mediaRequest(at: path), length)
        try Self.checkContentReply(reply, length: length)
        guard reply.body.count == length else { throw OneDriveFailure.changed }
        try Task.checkCancellation()
        return reply.body
    }

    fileprivate func readThumbnail(_ file: Item, in folder: OneDriveFolderLocation) async throws -> CloudRasterSnapshot {
        try await checkSelectedItem(file, in: folder, stagedDownload: true)
        let path = itemPath(file) + "/thumbnails/0/large/content"
        let request: URLRequest
        do { request = try await mediaRequest(at: path) }
        catch let failure as OneDriveFailure where failure == .apiStatus(404) {
            throw ArchiveImagePreviewFailure.invalidImage
        }
        let limit = 2 << 20
        let reply = try await send(request, limit)
        guard reply.status == 200, (1...limit).contains(reply.body.count),
              reply.headers["Content-Range"] == nil,
              reply.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) != false
        else { throw ArchiveImagePreviewFailure.invalidImage }
        let name: String
        if reply.body.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { name = "Thumbnail.png" }
        else if reply.body.starts(with: [0xff, 0xd8, 0xff]) { name = "Thumbnail.jpg" }
        else { throw ArchiveImagePreviewFailure.invalidImage }
        let snapshot = try await CloudRasterSnapshot.decode(reply.body, named: name)
        try await checkSelectedItem(file, in: folder, stagedDownload: true)
        return snapshot
    }

    private func mediaRequest(at path: String) async throws -> URLRequest {
        let request = try Self.graphRequest(Self.url(path), bearer: bearer, expires: expires)
        let redirect = try await send(request, 0)
        guard redirect.status == 302 else { throw OneDriveFailure.apiStatus(redirect.status) }
        guard let text = redirect.headers["Location"], (1...16_384).contains(text.utf8.count),
              text.utf8.allSatisfy({ (33...126).contains($0) }), let download = URL(string: text),
              download.absoluteString == text, Self.isConsumerContentURL(download) else {
            throw OneDriveFailure.unverifiedDownloadAddress
        }
        var downloadRequest = URLRequest(url: download)
        downloadRequest.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        try Task.checkCancellation()
        return downloadRequest
    }

    private static func checkContentReply(_ reply: BoundedProviderHTTPS.Reply, length: Int) throws {
        guard reply.status == 200 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard reply.headers["Content-Range"] == nil,
              reply.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) != false,
              reply.headers["Content-Length"].map({ Int($0) == length }) != false else { throw OneDriveFailure.changed }
    }

    static func transportFailure(_ failure: BoundedProviderHTTPS.Failure) -> OneDriveFailure {
        switch failure {
        case .invalidAddress: .invalidConfiguration
        case .unexpectedReply: .unexpectedReply
        case .responseLimit: .responseLimit
        case .unavailable: .unavailable
        }
    }

    private func get<Value: Decodable>(_ url: URL, limit: Int) async throws -> Value {
        try await Self.fetch(url, bearer: bearer, expires: expires, send: send, limit: limit)
    }

    private static func fetch<Value: Decodable>(_ url: URL, bearer: String, expires: ContinuousClock.Instant,
                                                send: Transport, limit: Int) async throws -> Value {
        var request = try graphRequest(url, bearer: bearer, expires: expires)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let reply = try await send(request, limit)
        try Task.checkCancellation()
        return try decode(reply, limit: limit)
    }

    private static func decode<Value: Decodable>(_ reply: BoundedProviderHTTPS.Reply, limit: Int) throws -> Value {
        guard reply.status == 200 else { throw OneDriveFailure.apiStatus(reply.status) }
        guard reply.body.count <= limit else { throw OneDriveFailure.responseLimit }
        guard let decoded = try? JSONDecoder().decode(Value.self, from: reply.body) else {
            throw OneDriveFailure.unexpectedReply
        }
        return decoded
    }

    private static func graphRequest(_ url: URL, bearer: String, expires: ContinuousClock.Instant) throws -> URLRequest {
        try Task.checkCancellation()
        guard ContinuousClock.now < expires else { throw OneDriveFailure.disconnected }
        guard isGraphURL(url) else { throw OneDriveFailure.invalidConfiguration }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        return request
    }

    private static func url(_ path: String, fields: String? = nil, limit: Int? = nil, includingDeletedItem: Bool = false) -> URL {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = "graph.microsoft.com"
        parts.path = path
        var query: [URLQueryItem] = []
        if let fields { query.append(.init(name: "$select", value: fields)) }
        if let limit { query.append(.init(name: "$top", value: String(limit))) }
        if includingDeletedItem { query.append(.init(name: "includeDeletedItems", value: "true")) }
        parts.queryItems = query.isEmpty ? nil : query
        return parts.url!
    }

    static func isGraphURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return parts.scheme == "https" && parts.host == "graph.microsoft.com" && parts.path.hasPrefix("/v1.0/")
            && parts.user == nil && parts.password == nil && parts.port == nil && parts.fragment == nil
    }

    static func isCreateFolderURL(_ url: URL) -> Bool {
        guard isGraphURL(url), url.query == nil else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 6 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && validID(String(parts[4])) && parts[5] == "children"
    }

    static func isNewUploadSessionURL(_ url: URL) -> Bool {
        guard isGraphURL(url), url.query == nil else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 7 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && parts[4].hasSuffix(":") && validID(String(parts[4].dropLast()))
            && parts[5].hasSuffix(":") && OneDrivePublicationIntent.validName(String(parts[5].dropLast()))
            && parts[6] == "createUploadSession"
    }

    private static let refuseNameConflict = URLQueryItem(name: "@microsoft.graph.conflictBehavior", value: "fail")

    static func isCreateEmptyTextRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "PUT", let url = request.url, isGraphURL(url),
              URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [refuseNameConflict],
              request.httpBody?.isEmpty == true, request.httpBodyStream == nil,
              request.value(forHTTPHeaderField: "If-None-Match") == "*",
              request.value(forHTTPHeaderField: "Content-Type") == "text/plain" else { return false }
        let parts = url.path.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 8 && parts[0].isEmpty && parts[1] == "v1.0" && parts[2] == "drives" && validID(String(parts[3]))
            && parts[4] == "items" && parts[5].hasSuffix(":") && validID(String(parts[5].dropLast()))
            && parts[6].hasSuffix(":") && OneDrivePublicationIntent.validName(String(parts[6].dropLast())) && parts[7] == "content"
    }

    static func isRenameRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "PATCH", let url = request.url, isGraphURL(url), url.query == nil,
              let etag = request.value(forHTTPHeaderField: "If-Match"), WebDAVETag(etag)?.isStrong == true,
              request.value(forHTTPHeaderField: "Content-Type") == "application/json",
              let bytes = request.httpBody, (1...4_096).contains(bytes.count),
              let payload = try? JSONDecoder().decode([String: String].self, from: bytes), payload.count == 1,
              payload["name"].map(OneDrivePublicationIntent.validName) == true else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 5 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && validID(String(parts[4]))
    }

    static func isMoveRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "PATCH", let url = request.url, isGraphURL(url), url.query == nil,
              let etag = request.value(forHTTPHeaderField: "If-Match"), WebDAVETag(etag)?.isStrong == true,
              request.value(forHTTPHeaderField: "Content-Type") == "application/json",
              let bytes = request.httpBody, (1...512).contains(bytes.count),
              let payload = try? JSONDecoder().decode([String: [String: String]].self, from: bytes), payload.count == 1,
              let parent = payload["parentReference"], parent.count == 1, let id = parent["id"], validID(id) else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 5 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && validID(String(parts[4])) && id != parts[4]
    }

    static func isTrashRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "DELETE", let url = request.url, isGraphURL(url), url.query == nil,
              request.httpBody == nil, request.httpBodyStream == nil, request.value(forHTTPHeaderField: "Prefer") == nil,
              let header = request.value(forHTTPHeaderField: "If-Match"), WebDAVETag(header)?.isStrong == true else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 5 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && validID(String(parts[4]))
    }

    static func isVersionRestoreRequest(_ request: URLRequest) -> Bool {
        guard request.httpMethod == "POST", let url = request.url, isGraphURL(url), url.query == nil,
              request.httpBody == nil, request.httpBodyStream == nil,
              request.value(forHTTPHeaderField: "Content-Type") == "application/json" else { return false }
        let parts = url.path.split(separator: "/")
        return parts.count == 8 && parts[1] == "drives" && validID(String(parts[2])) && parts[3] == "items"
            && validID(String(parts[4])) && parts[5] == "versions" && OneDriveVersionMetadata.validID(String(parts[6]))
            && parts[7] == "restoreVersion"
    }

    static func isUploadAddress(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = parts.host?.lowercased(),
              parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil,
              parts.fragment == nil, host.hasSuffix(".up.1drv.com"), parts.percentEncodedPath.hasPrefix("/up/"),
              (5...5_000).contains(parts.percentEncodedPath.utf8.count),
              !parts.path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) else { return false }
        return true
    }

    static func isConsumerContentURL(_ url: URL) -> Bool {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), let host = parts.host?.lowercased(),
              parts.scheme == "https", parts.user == nil, parts.password == nil, parts.port == nil,
              parts.fragment == nil, parts.path.hasPrefix("/"), parts.path.count > 1 else { return false }
        return host.hasSuffix(".files.1drv.com") || host == "storage.live.com" || host.hasSuffix(".storage.live.com")
    }

    private static func continuation(_ text: String, for path: String, pageSize: Int) throws -> URL {
        guard (1...8_192).contains(text.utf8.count), text.utf8.allSatisfy({ (33...126).contains($0) }),
              let url = URL(string: text), url.absoluteString == text, isGraphURL(url),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false), parts.path == path,
              let query = parts.queryItems, (1...3).contains(query.count) else { throw OneDriveFailure.unexpectedReply }
        var fields: [String: String] = [:]
        for item in query {
            guard let value = item.value, fields.updateValue(value, forKey: item.name.lowercased()) == nil else {
                throw OneDriveFailure.unexpectedReply
            }
        }
        guard fields.keys.allSatisfy({ ["$skiptoken", "$select", "$top"].contains($0) }),
              let token = fields["$skiptoken"], (1...4_096).contains(token.utf8.count),
              token.utf8.allSatisfy({ (33...126).contains($0) }),
              fields["$select"].map({ $0 == selectedFields }) ?? true,
              fields["$top"].map({ $0 == String(pageSize) }) ?? true else { throw OneDriveFailure.unexpectedReply }
        return url
    }

    private static func validID(_ value: String) -> Bool {
        OneDrivePublicationIntent.validItemID(value)
    }

}
