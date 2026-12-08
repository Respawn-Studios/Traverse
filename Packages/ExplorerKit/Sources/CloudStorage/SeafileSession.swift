import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum SeafileFailure: Error, Equatable, Sendable {
    case invalidAddress, invalidCredentials, verificationRequired, disconnected, busy, unavailable
    case accessDenied, changed, unexpectedReply, responseLimit
    case unsupportedFile, unsupportedText, unexpectedFileLink, folderDownloadUnavailable, downloadStagingUnavailable
    case missingFormerFile
    case savedConnectionMissing, savedConnectionUnavailable, savedConnectionExists, savedAccountChanged, reconnectAccountChanged
    case uploadUnavailable, localUploadUnavailable, localUploadChanged, unexpectedUploadLink, uploadNeedsReview, activityUnavailable
    case invalidUploadGroup, invalidUploadFolder, folderPaneCopyUnavailable, nameInUse
    case invalidDraft, libraryRenameUnavailable

    public var userMessage: String {
        switch self {
        case .invalidAddress: "Enter the HTTPS address of your Seafile installation."
        case .invalidCredentials: "Seafile didn’t accept this sign-in. Check the server and account details."
        case .verificationRequired: "Enter your Seafile two-factor verification code."
        case .disconnected: "Sign in to Seafile again to continue."
        case .busy: "Wait for the current Seafile request to finish."
        case .unavailable: "Traverse couldn’t reach this Seafile installation."
        case .accessDenied: "Seafile denied access to this location."
        case .changed: "The Seafile library or folder changed. Return to its parent and choose it again."
        case .unexpectedReply: "The server didn’t return the expected Seafile information."
        case .responseLimit: "This Seafile response is too large to show completely."
        case .unsupportedFile: "This Seafile file doesn’t have a readable version within the download limit."
        case .unsupportedText: "Traverse couldn’t open this Seafile file as supported text."
        case .missingFormerFile: "There’s no file at the deleted item’s recorded location to compare."
        case .unexpectedFileLink: "The file link doesn’t match the connected Seafile server."
        case .folderDownloadUnavailable: "Choose a fully readable Seafile folder with up to 16 files, eight subfolders, and 16 MiB of data."
        case .downloadStagingUnavailable: "Traverse couldn’t open private storage for this Seafile download."
        case .savedConnectionMissing: "There’s no saved Seafile sign-in on this Mac."
        case .savedConnectionUnavailable: "Traverse couldn’t access the saved Seafile sign-in in Keychain."
        case .savedConnectionExists: "Forget the previous saved Seafile sign-in before saving a different one."
        case .savedAccountChanged: "The saved Seafile sign-in now opens a different account."
        case .reconnectAccountChanged: "Sign in to the Seafile server and account that originally opened this tab."
        case .uploadUnavailable: "Open a writable library and allow new files and folders when signing in to Seafile."
        case .localUploadUnavailable: "Choose an available local file with data up to 4 MB outside cloud storage."
        case .localUploadChanged: "The selected local file changed. Choose it again before uploading."
        case .unexpectedUploadLink: "The upload link doesn’t match the connected Seafile server."
        case .uploadNeedsReview: "Check the unconfirmed request in Seafile Activity before using this name again."
        case .activityUnavailable: "Traverse couldn’t access the local Seafile Activity record."
        case .invalidUploadGroup: "Choose up to eight local files with valid, distinct Seafile names."
        case .invalidUploadFolder: "Choose an empty local folder or one with up to eight files of 1 byte to 4 MiB each and no subfolders."
        case .folderPaneCopyUnavailable: "Choose an empty Seafile folder or one with up to eight nonempty files of at most 4 MiB each and no subfolders."
        case .nameInUse: "That name is already in use on Seafile."
        case .invalidDraft: "A new Seafile draft copy needs nonempty text up to 64 KB and a different file name."
        case .libraryRenameUnavailable: "Allow library renames when signing in and choose an owned, writable library."
        }
    }

    static func status(_ code: Int) -> Self {
        switch code {
        case 401: .disconnected
        case 403: .accessDenied
        case 404, 410: .changed
        case 429: .busy
        case 500...599: .unavailable
        default: .unexpectedReply
        }
    }
}

@_spi(ApplicationOwnership)
public struct SeafileServer: Equatable, Sendable, CustomStringConvertible, CustomReflectable {
    private let installation: WebDAVServer
    public var displayName: String { installation.displayName }
    public var description: String { "<Seafile installation>" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public init(address: String) throws {
        do { installation = try WebDAVServer(address: address) }
        catch { throw SeafileFailure.invalidAddress }
    }

    func savedAddress() throws -> String { try installation.endpoint([]).absoluteString }

    func endpoint(_ route: [String], query: [URLQueryItem] = []) throws -> URL {
        do {
            let endpoint = try installation.endpoint(route, collection: true)
            if query.isEmpty { return endpoint }
            guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false), let body = NativeOAuthPKCE.formBody(query)
            else { throw SeafileFailure.invalidAddress }
            parts.percentEncodedQuery = String(decoding: body, as: UTF8.self)
            guard let result = parts.url, result.absoluteString.utf8.count <= 16_384 else { throw SeafileFailure.responseLimit }
            return result
        } catch let failure as SeafileFailure { throw failure }
        catch { throw SeafileFailure.invalidAddress }
    }

    func browserFileURL(library: String, path: [String]) throws -> URL {
        let encoded = path.compactMap(WebDAVServer.wireSegment)
        guard UUID(uuidString: library)?.uuidString.lowercased() == library,
              !encoded.isEmpty, encoded.count == path.count else { throw SeafileFailure.unexpectedFileLink }
        let address = try installation.endpoint(["lib", library, "file"] + encoded)
        guard address.absoluteString.utf8.count <= 16_384 else { throw SeafileFailure.responseLimit }
        return address
    }

    func mediaURL(_ address: String, filename: String) throws -> URL {
        let connected = try endpoint(["api2"])
        guard address.utf8.count <= 8_192,
              let parts = URLComponents(string: address, encodingInvalidCharacters: false),
              parts.scheme?.lowercased() == "https", parts.host?.lowercased() == connected.host?.lowercased(),
              (parts.port ?? 443) == (connected.port ?? 443), parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, let url = parts.url else { throw SeafileFailure.unexpectedFileLink }
        let segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let route = Array(segments.dropFirst().dropLast(2))
        guard segments.first == "", segments.count >= 5,
              route == ["seafhttp", "files"] || route == installation.path + ["seafhttp", "files"],
              let offeredName = segments.last?.removingPercentEncoding, offeredName.utf8.elementsEqual(filename.utf8)
        else { throw SeafileFailure.unexpectedFileLink }
        let ticket = segments[segments.count - 2].utf8
        guard (16...128).contains(ticket.count), ticket.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }) else { throw SeafileFailure.unexpectedFileLink }
        return url
    }

    func uploadURL(_ address: String) throws -> URL {
        let connected = try endpoint(["api2"])
        guard (1...8_192).contains(address.utf8.count), address.utf8.allSatisfy({ (33...126).contains($0) }),
              var parts = URLComponents(string: address, encodingInvalidCharacters: false),
              parts.scheme == "https", parts.host?.lowercased() == connected.host?.lowercased(),
              (parts.port ?? 443) == (connected.port ?? 443), parts.user == nil, parts.password == nil,
              parts.percentEncodedQuery == nil, parts.fragment == nil else { throw SeafileFailure.unexpectedUploadLink }
        let segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let route = Array(segments.dropFirst().dropLast())
        guard segments.first == "", route == ["seafhttp", "upload-api"] || route == installation.path + ["seafhttp", "upload-api"],
              let ticket = segments.last, ticket.utf8.count == 36, UUID(uuidString: ticket) != nil
        else { throw SeafileFailure.unexpectedUploadLink }
        parts.percentEncodedQuery = "ret-json=1"
        guard let url = parts.url else { throw SeafileFailure.unexpectedUploadLink }
        return url
    }
}

@_spi(ApplicationOwnership)
public struct SeafileItem: Identifiable, Sendable, CustomReflectable {
    struct StoredFile: Equatable, Sendable {
        let objectID: String
        let bytes: Int64
        let modified: Int64
    }

    fileprivate struct SearchMatch: Sendable {
        let parent: SeafileLocation
        let file: StoredFile?
        let folder: SeafileLocation?

        func matches(_ row: SeafileItem, result: SeafileItem) -> Bool {
            row.name.utf8.elementsEqual(result.name.utf8) && row.folder == folder && row.storedFile == file
        }
    }

    public let id: UUID
    public let name: String
    public let folder: SeafileLocation?
    public let byteCount: Int64?
    public let modifiedAt: Date?
    let storedFile: StoredFile?
    fileprivate var searchMatch: SearchMatch? = nil
    fileprivate var libraryAllowsChanges = false
    public var isFolder: Bool { folder != nil || searchMatch?.folder != nil }
    public var containingPath: String? {
        guard let parent = searchMatch?.parent, let library = parent.library else { return nil }
        return ([library.name] + parent.directories.map(\.name)).joined(separator: " / ")
    }
    public var canDownload: Bool { storedFile.map { $0.bytes <= CloudDownloadProducer.maximumBufferedBytes } == true }
    public var requiresDownloadStaging: Bool {
        storedFile.map { SeafileSession.stagedDownloadSizes.contains(Int($0.bytes)) } == true
    }
    public var canDuplicate: Bool { storedFile.map { (1...Int64(SeafileUploadSelection.maximumBytes)).contains($0.bytes) } == true }
    public var canReadText: Bool { storedFile.map { $0.bytes <= SeafileSession.maximumTextBytes } == true }
    public var canOpenInBrowser: Bool { storedFile != nil && searchMatch == nil }
    public var canPreviewImage: Bool { canDownload && CloudRasterSnapshot.supports(name, byteCount: byteCount) }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public func matchesDraftOriginal(_ original: Self) -> Bool {
        canReadText && original.canReadText && storedFile == original.storedFile && name.utf8.elementsEqual(original.name.utf8)
    }
}

@_spi(ApplicationOwnership)
public struct SeafileLibraryProperties: Sendable {
    public let byteCount: Int64?
    public let fileCount: Int64?
    public let modifiedAt: Date?
    public let serverAllowsChanges: Bool
}

@_spi(ApplicationOwnership)
public struct SeafileStarredReport: Sendable, CustomReflectable {
    public struct Item: Identifiable, Sendable, CustomReflectable {
        public let id: UUID
        public let name: String
        public let containingFolder: String
        public let isFolder: Bool
        fileprivate let parent: [String]
        fileprivate let path: Data
        fileprivate let modified: Date
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        fileprivate func matches(_ other: Item) -> Bool {
            path == other.path && isFolder == other.isFolder && modified == other.modified
        }

        fileprivate func matches(_ row: SeafileItem) -> Bool {
            row.name.utf8.elementsEqual(name.utf8) && row.isFolder == isFolder && row.modifiedAt == modified
                && (isFolder || row.storedFile != nil)
        }
    }

    public let items: [Item]
    public let isIncomplete: Bool
    fileprivate let page: UUID
    fileprivate let library: SeafileLocation.Library
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct SeafileStarReview: Sendable, CustomReflectable {
    public let isStarred: Bool
    fileprivate let id: UUID
    fileprivate let page: UUID
    fileprivate let item: UUID
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum SeafileStarChange: Equatable, Sendable {
    case verified(isStarred: Bool), needsReview
}

@_spi(ApplicationOwnership)
public struct SeafileReconnectIdentity: Equatable, Sendable, CustomReflectable {
    public let serverAddress: String
    public let accountLabel: String?
    private let binding: Data
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    init(server: SeafileServer, account: String) throws {
        serverAddress = try server.savedAddress()
        accountLabel = (1...128).contains(account.utf16.count)
            && !account.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) ? account : nil
        binding = Data(SHA256.hash(data: Data(["Traverse Seafile reconnect v1", serverAddress, account].joined(separator: "\0").utf8)))
    }
}

@_spi(ApplicationOwnership)
public struct SeafilePage: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let serverName: String
    public let path: [SeafileLocation]
    public let items: [SeafileItem]
    public let isIncomplete: Bool
    public let allowsNewCopies: Bool
    public let canUploadNewFile: Bool
    public let canCreateNewItem: Bool
    public fileprivate(set) var canCreateLibrary = false
    fileprivate(set) var canRenameLibraries = false
    public var canCreateNewFolder: Bool { canCreateNewItem && folder.directories.count < SeafileLocation.maximumDirectoryDepth }
    public var canCopyEarlierVersions: Bool { canUploadNewFile && !isIncomplete && directoryVersion != nil }
    public let reconnectIdentity: SeafileReconnectIdentity
    let directoryVersion: String?
    public let savedNickname: String?
    public var folder: SeafileLocation { path[path.count - 1] }
    public var canReviewLibraryHistory: Bool {
        folder.library != nil && folder.directories.isEmpty && folder.nameSearch == nil
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public func canRenameLibrary(_ item: SeafileItem) -> Bool {
        canRenameLibraries && folder.isRoot && !isIncomplete
            && items.contains { $0.id == item.id && $0.libraryAllowsChanges && SeafileSession.acceptsLibraryName($0.name) }
    }

    public func canChangeStar(_ item: SeafileItem) -> Bool {
        canCreateNewItem && !isIncomplete && directoryVersion != nil && folder.nameSearch == nil
            && folder.library != nil && items.contains { $0.id == item.id && $0.canOpenInBrowser }
    }

    public func canReceiveFileCopy(from source: Self, allowingDifferentAccount: Bool = false) -> Bool {
        guard canUploadNewFile, !isIncomplete, !source.isIncomplete, directoryVersion != nil, source.directoryVersion != nil,
              folder.connectionID != source.folder.connectionID, folder.nameSearch == nil, source.folder.nameSearch == nil,
              let library = folder.library, let origin = source.folder.library else { return false }
        if reconnectIdentity != source.reconnectIdentity {
            guard allowingDifferentAccount, reconnectIdentity.accountLabel != nil, source.reconnectIdentity.accountLabel != nil
            else { return false }
        }
        return reconnectIdentity.serverAddress != source.reconnectIdentity.serverAddress || library.id != origin.id
            || folder.directories.count != source.folder.directories.count
            || !zip(folder.directories, source.folder.directories).allSatisfy { $0.name.utf8.elementsEqual($1.name.utf8) }
    }

    public func canDownloadFolder(_ item: SeafileItem) -> Bool { folderDownloadSource(item) != nil }

    public func canReceiveFolderCopy(_ item: SeafileItem, from source: Self) -> Bool {
        guard canCreateNewFolder, canReceiveFileCopy(from: source), let selection = source.folderDownloadSource(item),
              let library = folder.library, let origin = selection.library else { return false }
        return library.id != origin.id
    }

    public func canOpenFolderInNewTab(_ item: SeafileItem) -> Bool { separateFolder(item) != nil }

    public var canOpenCurrentFolderInNewTab: Bool {
        folder.nameSearch == nil && !isIncomplete && (folder.isRoot || directoryVersion != nil)
    }

    fileprivate func separateFolder(_ item: SeafileItem) -> SeafileLocation? {
        guard folder.nameSearch == nil,
              let child = items.first(where: { $0.id == item.id })?.folder,
              child.connectionID == folder.connectionID, child.library != nil else { return nil }
        if folder.isRoot { return child.directories.isEmpty ? child : nil }
        return directoryVersion != nil && child.library == folder.library
            && child.directories.count == folder.directories.count + 1
            && child.directories.dropLast().elementsEqual(folder.directories) ? child : nil
    }

    fileprivate func folderDownloadSource(_ item: SeafileItem) -> SeafileLocation? {
        guard folder.library != nil, folder.nameSearch == nil, !isIncomplete, directoryVersion != nil,
              let row = items.first(where: { $0.id == item.id }), let child = row.folder,
              child.library == folder.library, child.connectionID == folder.connectionID,
              child.directories.count == folder.directories.count + 1, child.directories.dropLast().elementsEqual(folder.directories),
              DownloadTreeManifest.localName(Data(row.name.utf8)) != nil else { return nil }
        return child
    }
}

/// Provenance of an already-read local draft. This value has no remote read
/// authority and does not retain the session or its grant.
@_spi(ApplicationOwnership)
public struct SeafileCachedDraftSource: Sendable, CustomReflectable {
    fileprivate let account: Data
    fileprivate let identity: SeafileReconnectIdentity
    fileprivate let folder: SeafileLocation
    fileprivate let item: SeafileItem

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public func canPublish(to destination: SeafilePage) -> Bool {
        guard item.canReadText, let library = folder.library, destination.folder.library == library,
              destination.folder.connectionID == folder.connectionID, destination.reconnectIdentity == identity,
              destination.folder.nameSearch == nil, destination.canUploadNewFile,
              !destination.isIncomplete, destination.directoryVersion != nil else { return false }
        return !destination.folder.matchesNamedFolder(folder)
    }
}

/// One displayed file owned by an independently navigable, connected pane.
@_spi(ApplicationOwnership)
public struct SeafilePaneCopySource: Sendable, CustomReflectable {
    fileprivate enum Revision: Sendable {
        case current
        case earlier(SeafilePriorVersion, receivingPage: UUID)
    }

    fileprivate let session: SeafileSession
    fileprivate let page: SeafilePage
    fileprivate let file: SeafileItem
    fileprivate let revision: Revision

    fileprivate var earlierVersion: SeafilePriorVersion? {
        if case .earlier(let version, _) = revision { return version }
        return nil
    }

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct SeafileFolderTab: Sendable, CustomReflectable {
    public let session: SeafileSession
    public let page: SeafilePage
    fileprivate let origin: UUID
    fileprivate let selection: UUID?
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public func matchesCurrentFolder(from displayed: SeafilePage) -> Bool {
        origin == displayed.id && selection == nil && displayed.canOpenCurrentFolderInNewTab && page.canOpenCurrentFolderInNewTab
            && page.folder.connectionID != displayed.folder.connectionID && page.folder.library == displayed.folder.library
            && page.folder.directories == displayed.folder.directories && page.directoryVersion == displayed.directoryVersion
            && page.reconnectIdentity == displayed.reconnectIdentity && page.allowsNewCopies == displayed.allowsNewCopies
    }

    public func matches(_ item: SeafileItem, from displayed: SeafilePage) -> Bool {
        guard origin == displayed.id, selection == item.id, let child = displayed.separateFolder(item),
              page.folder.connectionID != displayed.folder.connectionID, page.folder.library == child.library,
              page.folder.directories == child.directories, page.reconnectIdentity == displayed.reconnectIdentity else { return false }
        return page.folder.nameSearch == nil && page.allowsNewCopies == displayed.allowsNewCopies
    }

    public func matchesFormerFolder(_ item: SeafileTrashReport.Item, from report: SeafileTrashReport, in displayed: SeafilePage) -> Bool {
        let path = "/" + page.folder.directories.map(\.name).joined(separator: "/")
        return origin == displayed.id && origin == report.pageID && selection == item.id
            && item.canOpenFormerFolder && path.utf8.elementsEqual(item.originalFolder.utf8)
            && page.folder.library == displayed.folder.library && page.folder.library?.id == report.libraryID
            && page.folder.connectionID != displayed.folder.connectionID && page.folder.nameSearch == nil
            && page.reconnectIdentity == displayed.reconnectIdentity && page.allowsNewCopies == displayed.allowsNewCopies
    }
}

@_spi(ApplicationOwnership)
public struct SeafileFolderDownload: Sendable, CustomReflectable {
    fileprivate let pageID: UUID
    fileprivate let itemID: UUID
    fileprivate let snapshot: SeafileFolderDownloadSnapshot

    public var name: String { snapshot.folders[0].name }
    public var fileCount: Int { snapshot.manifest.files }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct SeafileFolderPaneCopy: Sendable, CustomReflectable {
    fileprivate let session: SeafileSession
    fileprivate let page: SeafilePage
    fileprivate let item: SeafileItem
    fileprivate let destination: UUID
    fileprivate let snapshot: SeafileFolderDownloadSnapshot
    fileprivate let files: [CloudUploadGroup.File<Int>]

    public var name: String { item.name }
    public var fileNames: [String] { files.map(\.name) }
    public var byteCount: Int { Int(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

private struct SeafileFolderDownloadSnapshot: Sendable {
    struct File: Sendable {
        let item: SeafileItem
        let parent: SeafileLocation

        func matches(_ other: Self) -> Bool {
            parent == other.parent && item.name.utf8.elementsEqual(other.item.name.utf8) && item.storedFile == other.item.storedFile
        }
    }

    let manifest: DownloadTreeManifest
    let folders: [SeafileLocation]
    let files: [File]

    func matches(_ other: Self) -> Bool {
        manifest == other.manifest && folders == other.folders && files.count == other.files.count
            && zip(files, other.files).allSatisfy { $0.matches($1) }
    }
}

@_spi(ApplicationOwnership)
public struct SeafileStorageStatus: Equatable, Sendable {
    public let used: Int64?
    public let total: Int64?
}

@_spi(ApplicationOwnership)
public actor SeafileSession {
    public nonisolated let allowsServerChanges: Bool
    public static let maximumTextBytes = 64 << 10
    static let stagedDownloadSizes = (CloudDownloadProducer.maximumBufferedBytes + 1)...(64 << 20)
    public static func acceptsUploadName(_ name: String) -> Bool { SeafileUploadIntent.acceptsName(name) }
    public static func acceptsDraftName(_ name: String, differingFrom original: String) -> Bool {
        acceptsUploadName(name) && !SeafileUploadRoot.namesMatch(name, original)
    }
    public static func acceptsNewName(_ name: String, kind: SeafileNewItemKind) -> Bool { kind.acceptsName(name) }
    public static func acceptsNameSearch(_ text: String) -> Bool { SeafileClient.filenameQuery(text) != nil }

    private struct SignIn: Sendable {
        let server: SeafileServer
        let username: String
        let password: String
        let allowsUploads: Bool
        let allowsNewItems: Bool
        let allowsLibraryCreation: Bool
        let allowsLibraryRename: Bool
        let expected: SeafileReconnectIdentity?
        let device = UUID()
    }

    private let send: SeafileClient.Transport
    private let receive: SeafileClient.Stream
    private var slot = ProviderSessionSlot()
    private var client: SeafileClient?
    private var page: SeafilePage?
    private var verification: SignIn?
    private var starReview: UUID?

    public init(allowingServerChanges: Bool = true) {
        allowsServerChanges = allowingServerChanges
        let transport = BoundedProviderHTTPS()
        let streaming = BoundedProviderHTTPS(resourceTimeout: 300)
        send = { request, limit in
            do {
                let client = (request.httpMethod == "POST" || request.httpMethod == "PUT") ? streaming : transport
                return try await client.send(request, reading: [200, 201], limit: limit,
                    headers: ["X-Seafile-OTP", "oid", "dir_perm", "Content-Encoding", "Content-Range", "Location"])
            } catch let failure as BoundedProviderHTTPS.Failure { throw Self.transportFailure(failure) }
        }
        receive = { request, length, verify, consume in
            do {
                try await streaming.receive(request, exactly: length, chunkBytes: ProviderTransferSpool.chunkBytes,
                    headers: ["Content-Encoding", "Content-Range", "Content-Length"], verify: verify, consume: consume)
            } catch let failure as BoundedProviderHTTPS.Failure { throw Self.transportFailure(failure) }
        }
    }

    private static func transportFailure(_ failure: BoundedProviderHTTPS.Failure) -> SeafileFailure {
        switch failure {
        case .invalidAddress: .invalidAddress
        case .unavailable: .unavailable
        case .responseLimit: .responseLimit
        case .unexpectedReply: .unexpectedReply
        }
    }

    private init(client: SeafileClient, page: SeafilePage, allowingServerChanges: Bool,
                 send: @escaping SeafileClient.Transport, receive: @escaping SeafileClient.Stream) {
        allowsServerChanges = allowingServerChanges
        self.client = client
        self.page = page
        self.send = send
        self.receive = receive
    }

    #if DEBUG
    @_spi(Qualification)
    public init(allowingServerChanges: Bool = true,
                generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String])) {
        allowsServerChanges = allowingServerChanges
        send = { request, limit in
            let (status, body, headers) = try await generatedRequest(request, limit)
            return .init(status: status, headers: headers, body: body)
        }
        receive = { request, length, verify, consume in
            let (status, body, headers) = try await generatedRequest(request, length)
            try verify(.init(status: status, headers: headers))
            guard body.count == length else { throw SeafileFailure.unexpectedReply }
            for offset in stride(from: 0, to: length, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                try await consume(body.subdata(in: offset..<min(length, offset + ProviderTransferSpool.chunkBytes)), offset)
            }
        }
    }
    #endif

    /// Probe only the entered HTTPS installation. Obtaining a device token is
    /// a separate, explicit sign-in.
    public func checkServer(at server: SeafileServer) async throws -> String {
        guard client == nil, verification == nil else { throw SeafileFailure.changed }
        return try await run { [send] in
            struct ServerInfo: Decodable { let version: String }
            let limit = 16 << 10
            var request = URLRequest(url: try server.endpoint(["api2", "server-info"]))
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            let reply = try await send(request, limit)
            guard reply.status == 200 else {
                let failure: SeafileFailure = switch reply.status {
                case 401, 403: .accessDenied
                case 429: .busy
                case 500...599: .unavailable
                default: .unexpectedReply
                }
                throw failure
            }
            guard reply.body.count <= limit else { throw SeafileFailure.responseLimit }
            guard let info = try? JSONDecoder().decode(ServerInfo.self, from: reply.body), info.version.utf8.count <= 48,
                  info.version.range(of: #"\A[0-9]+(\.[0-9]+){1,3}([-+][A-Za-z0-9][A-Za-z0-9.+-]*)?\z"#,
                    options: .regularExpression) != nil else { throw SeafileFailure.unexpectedReply }
            return info.version
        }
    }

    public func connect(to server: SeafileServer, username: String, password: String, allowingUploads: Bool = false,
                        allowingNewItems: Bool = false, allowingLibraryCreation: Bool = false,
                        allowingLibraryRename: Bool = false,
                        matching expected: SeafileReconnectIdentity? = nil) async throws -> SeafilePage {
        guard client == nil, verification == nil else { throw SeafileFailure.changed }
        if let expected, try server.savedAddress().utf8.elementsEqual(expected.serverAddress.utf8) == false {
            throw SeafileFailure.reconnectAccountChanged
        }
        let uploads = allowsServerChanges && allowingUploads
        return try await connect(.init(server: server, username: username, password: password, allowsUploads: uploads,
            allowsNewItems: uploads && allowingNewItems, allowsLibraryCreation: uploads && allowingNewItems && allowingLibraryCreation,
            allowsLibraryRename: allowsServerChanges && allowingLibraryRename,
            expected: expected), code: nil)
    }

    public func verify(code: String) async throws -> SeafilePage {
        guard !slot.isBusy, client == nil, let verification else { throw SeafileFailure.changed }
        guard (6...12).contains(code.utf8.count), code.utf8.allSatisfy({ (48...57).contains($0) }) else {
            throw SeafileFailure.verificationRequired
        }
        self.verification = nil
        return try await connect(verification, code: code)
    }

    public func connectSaved(from vault: SeafileSavedConnection, allowingWritesForThisSession: Bool = false,
                             allowingLibraryRenameForThisSession: Bool = false,
                             matching expected: SeafileReconnectIdentity? = nil,
                             shortcut: SeafileSavedConnection.SavedShortcut? = nil) async throws -> SeafilePage {
        guard client == nil, verification == nil else { throw SeafileFailure.changed }
        let (connected, initial) = try await run { [send, allowsServerChanges] in
            let saved = try await vault.load(matching: shortcut)
            let grant = saved.grant
            if let expected, try SeafileReconnectIdentity(server: grant.server, account: grant.account) != expected {
                throw SeafileFailure.reconnectAccountChanged
            }
            let connected = try await SeafileClient.authorize(on: grant.server, token: grant.deviceToken,
                matching: grant.account, allowingUploads: allowsServerChanges && (grant.allowsUploads || allowingWritesForThisSession),
                allowingNewItems: allowsServerChanges && (grant.allowsNewItems || allowingWritesForThisSession),
                allowingLibraryCreation: allowsServerChanges && allowingWritesForThisSession,
                allowingLibraryRename: allowsServerChanges && allowingLibraryRenameForThisSession,
                savedNickname: saved.nickname, send: send)
            let initial = try await connected.list(.init(connectionID: connected.connectionID))
            try await vault.requireCurrent(saved)
            return (connected, initial)
        }
        client = connected
        page = initial
        return initial
    }

    @discardableResult public func rememberConnection(in vault: SeafileSavedConnection, nickname: String? = nil, addingConnection: Bool = false)
        async throws -> SeafileSavedConnection.SavedShortcut {
        guard let client else { throw SeafileFailure.changed }
        return try await run { try await vault.remember(client.savedGrant, nickname: nickname, addingConnection: addingConnection) }
    }

    private func connect(_ signIn: SignIn, code: String?) async throws -> SeafilePage {
        let started = slot.generation
        do {
            let (connected, initial) = try await run { [send] in
                let connected = try await SeafileClient.connect(to: signIn.server, username: signIn.username,
                    password: signIn.password, device: signIn.device, code: code, allowingUploads: signIn.allowsUploads,
                    allowingNewItems: signIn.allowsNewItems, allowingLibraryCreation: signIn.allowsLibraryCreation,
                    allowingLibraryRename: signIn.allowsLibraryRename, send: send)
                guard signIn.expected.map({ $0 == connected.reconnectIdentity }) != false else { throw SeafileFailure.reconnectAccountChanged }
                return (connected, try await connected.list(.init(connectionID: connected.connectionID)))
            }
            client = connected
            page = initial
            return initial
        } catch SeafileFailure.verificationRequired {
            try Task.checkCancellation()
            guard started == slot.generation else { throw SeafileFailure.changed }
            verification = signIn
            throw SeafileFailure.verificationRequired
        }
    }

    public func list(_ folder: SeafileLocation) async throws -> SeafilePage {
        try await loadFolder(folder, refreshingPath: false)
    }

    /// Explicit Refresh can observe a newer snapshot at the same named path.
    public func refreshFolder(_ folder: SeafileLocation, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> SeafilePage {
        try await loadFolder(folder, refreshingPath: true, confirming: current)
    }

    private func loadFolder(_ folder: SeafileLocation, refreshingPath: Bool,
                            confirming current: (@MainActor @Sendable () -> Bool)? = nil) async throws -> SeafilePage {
        guard let client, client.connectionID == folder.connectionID else { throw SeafileFailure.changed }
        let loaded = try await run {
            guard await current?() != false else { throw SeafileFailure.changed }
            let result: SeafilePage
            if let query = folder.nameSearch {
                let scope = SeafileLocation(connectionID: folder.connectionID, library: folder.library, directories: folder.directories)
                result = try await client.findNames(query, beneath: scope)
            } else if refreshingPath, let library = folder.library, !folder.directories.isEmpty {
                result = try await client.resolveFolder(library: library, directories: folder.directories.map(\.name))
            } else {
                result = try await client.list(folder)
            }
            guard await current?() != false else { throw SeafileFailure.changed }
            return result
        }
        page = loaded
        return loaded
    }

    public func openFolder(_ selected: SeafileItem, in expected: SeafilePage) async throws -> SeafilePage {
        guard let page, page.id == expected.id, page.folder.nameSearch == nil,
              let folder = page.items.first(where: { $0.id == selected.id })?.folder else { throw SeafileFailure.changed }
        return try await list(folder)
    }

    /// Bind a second tab to the checked library and directory snapshot while
    /// leaving the originating listing and its selection available.
    public func openFolderInNewTab(_ item: SeafileItem, in expected: SeafilePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> SeafileFolderTab {
        let client = try checkedPage(expected)
        guard let displayed = page, let selected = displayed.separateFolder(item) else { throw SeafileFailure.changed }
        let branch = client.separateBrowser()
        let opened = try await run {
            func checkParent() async throws {
                guard await current() else { throw SeafileFailure.changed }
                let observed = if let library = displayed.folder.library {
                    try await client.resolveFolder(library: library, directories: displayed.folder.directories.map(\.name))
                } else {
                    try await client.list(displayed.folder)
                }
                guard observed.folder == displayed.folder, observed.directoryVersion == displayed.directoryVersion,
                      observed.items.contains(where: { $0.folder == selected }) else { throw SeafileFailure.changed }
            }
            try await checkParent()
            guard let library = selected.library else { throw SeafileFailure.changed }
            let contents = try await branch.resolveFolder(library: library, directories: selected.directories.map(\.name))
            guard contents.folder.library == library, contents.folder.directories == selected.directories,
                  contents.directoryVersion != nil else { throw SeafileFailure.changed }
            try await checkParent()
            let settled = try await branch.list(contents.folder)
            guard settled.directoryVersion == contents.directoryVersion, await current() else { throw SeafileFailure.changed }
            return settled
        }
        _ = try checkedPage(expected)
        let fork = SeafileSession(client: branch, page: opened, allowingServerChanges: allowsServerChanges, send: send, receive: receive)
        return SeafileFolderTab(session: fork, page: opened, origin: displayed.id, selection: item.id)
    }

    public func openCurrentFolderInNewTab(from expected: SeafilePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileFolderTab {
        let client = try checkedPage(expected)
        guard let displayed = page, displayed.canOpenCurrentFolderInNewTab else { throw SeafileFailure.changed }
        let branch = client.separateBrowser()
        let opened = try await run {
            guard await current() else { throw SeafileFailure.changed }
            let folder = displayed.folder
            let contents = if let library = folder.library {
                try await branch.resolveFolder(library: library, directories: folder.directories.map(\.name))
            } else {
                try await branch.list(.init(connectionID: branch.connectionID))
            }
            guard await current() else { throw SeafileFailure.changed }
            return contents
        }
        _ = try checkedPage(expected)
        let fork = SeafileSession(client: branch, page: opened, allowingServerChanges: allowsServerChanges, send: send, receive: receive)
        let result = SeafileFolderTab(session: fork, page: opened, origin: displayed.id, selection: nil)
        guard result.matchesCurrentFolder(from: displayed) else { throw SeafileFailure.changed }
        return result
    }

    public func findNames(_ query: String, in expected: SeafilePage) async throws -> SeafilePage {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, let version = expected.directoryVersion else { throw SeafileFailure.changed }
        let result = try await run { try await client.findNames(query, beneath: expected.folder, expecting: version) }
        _ = try checkedPage(expected)
        page = result
        return result
    }

    public func openContainingFolder(_ result: SeafileItem, in expected: SeafilePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> (page: SeafilePage, selectedID: UUID) {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch != nil, let version = expected.directoryVersion,
              let selected = expected.items.first(where: { $0.id == result.id }), let match = selected.searchMatch,
              match.parent.connectionID == expected.folder.connectionID, match.parent.library == expected.folder.library,
              match.parent.directories.starts(with: expected.folder.directories) else { throw SeafileFailure.changed }
        let scope = SeafileLocation(connectionID: expected.folder.connectionID,
            library: expected.folder.library, directories: expected.folder.directories)
        let opened = try await run {
            guard await current() else { throw SeafileFailure.changed }
            let containing = try await client.list(match.parent)
            let checkedScope = if scope == match.parent { containing } else { try await client.list(scope) }
            guard checkedScope.directoryVersion == version,
                  let row = containing.items.first(where: { match.matches($0, result: selected) }),
                  await current() else { throw SeafileFailure.changed }
            return (page: containing, selectedID: row.id)
        }
        _ = try checkedPage(expected)
        page = opened.page
        return opened
    }

    public func checkStorage(in expected: SeafilePage) async throws -> SeafileStorageStatus {
        let client = try checkedPage(expected)
        let result = try await run { try await client.storage() }
        _ = try checkedPage(expected)
        return result
    }

    public func starredItems(in expected: SeafilePage) async throws -> SeafileStarredReport {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, let library = expected.folder.library else { throw SeafileFailure.changed }
        let result = try await run { try await client.starredItems(in: library, on: expected.id) }
        _ = try checkedPage(expected)
        return result
    }

    public func reviewStar(for item: SeafileItem, in expected: SeafilePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> SeafileStarReview {
        let client = try checkedPage(expected)
        guard allowsServerChanges, let displayed = page, displayed.canChangeStar(item),
              let row = displayed.items.first(where: { $0.id == item.id }) else { throw SeafileFailure.changed }
        let starred = try await run {
            guard await current() else { throw SeafileFailure.changed }
            return try await client.checkedStar(for: row, in: displayed)
        }
        guard await current() else { throw SeafileFailure.changed }
        _ = try checkedPage(expected)
        let review = SeafileStarReview(isStarred: starred, id: UUID(), page: displayed.id, item: row.id)
        starReview = review.id
        return review
    }

    public func changeStar(_ review: SeafileStarReview, in expected: SeafilePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> SeafileStarChange {
        let client = try checkedPage(expected)
        guard allowsServerChanges, starReview == review.id, let displayed = page, displayed.id == review.page,
              let row = displayed.items.first(where: { $0.id == review.item }), displayed.canChangeStar(row)
        else { throw SeafileFailure.changed }
        starReview = nil
        return try await run(deliveringSettlement: true) {
            guard await current(), try await client.checkedStar(for: row, in: displayed) == review.isStarred
            else { throw SeafileFailure.changed }
            return try await client.changeStar(for: row, in: displayed, isStarred: !review.isStarred, confirming: current)
        }
    }

    public func showStarredItem(_ id: UUID, in report: SeafileStarredReport, from expected: SeafilePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> (page: SeafilePage, selectedID: UUID) {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, report.page == expected.id, report.library == expected.folder.library,
              let selected = report.items.first(where: { $0.id == id }) else { throw SeafileFailure.changed }
        let opened = try await run {
            func requireStar() async throws {
                guard await current(), try await client.starredItems(in: report.library, on: expected.id)
                    .items.contains(where: { selected.matches($0) }) else { throw SeafileFailure.changed }
            }
            try await requireStar()
            let initial = try await client.resolveFolder(library: report.library, directories: selected.parent)
            guard !initial.isIncomplete, let row = initial.items.first(where: { selected.matches($0) }) else {
                throw SeafileFailure.changed
            }
            try await requireStar()
            let checked = try await client.list(initial.folder)
            guard !checked.isIncomplete, checked.directoryVersion == initial.directoryVersion,
                  let match = checked.items.first(where: { selected.matches($0) }),
                  match.folder == row.folder, match.storedFile == row.storedFile, await current() else { throw SeafileFailure.changed }
            return (page: checked, selectedID: match.id)
        }
        _ = try checkedPage(expected)
        page = opened.page
        return opened
    }

    public func libraryTrash(in expected: SeafilePage) async throws -> SeafileTrashReport {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, let library = expected.folder.library else { throw SeafileFailure.changed }
        let result = try await run { try await client.libraryTrash(library, page: expected.id) }
        _ = try checkedPage(expected)
        return result
    }

    public func libraryHistory(in expected: SeafilePage) async throws -> SeafileLibraryHistory {
        let client = try checkedPage(expected)
        guard expected.canReviewLibraryHistory, let library = expected.folder.library else { throw SeafileFailure.changed }
        let result = try await run { try await client.libraryHistory(library) }
        _ = try checkedPage(expected)
        return result
    }

    public func openFormerFolder(for id: UUID, from report: SeafileTrashReport, in expected: SeafilePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> SeafileFolderTab {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, let library = expected.folder.library,
              report.pageID == expected.id, report.libraryID == library.id,
              let item = report.items.first(where: { $0.id == id }), item.canOpenFormerFolder
        else { throw SeafileFailure.changed }
        let directories = item.originalFolder.split(separator: "/").map(String.init)
        let branch = client.separateBrowser()
        let opened = try await run {
            func checkRemoval() async throws {
                guard await current() else { throw SeafileFailure.changed }
                let fresh = try await client.libraryTrash(library, page: expected.id)
                guard fresh.items.count(where: item.matchesFormerFolder(of:)) == 1 else { throw SeafileFailure.changed }
            }
            try await checkRemoval()
            // The removed row names a historical path. The normal resolver
            // checks each currently visible folder edge in the same library.
            let folder = try await branch.resolveFolder(library: library, directories: directories)
            guard !folder.isIncomplete, let version = folder.directoryVersion else { throw SeafileFailure.changed }
            try await checkRemoval()
            let final = try await branch.list(folder.folder)
            guard final.directoryVersion == version, !final.isIncomplete, await current() else { throw SeafileFailure.changed }
            return final
        }
        _ = try checkedPage(expected)
        let fork = SeafileSession(client: branch, page: opened, allowingServerChanges: allowsServerChanges, send: send, receive: receive)
        return .init(session: fork, page: opened, origin: expected.id, selection: id)
    }

    public func prepareTrashDownload(_ id: UUID, from report: SeafileTrashReport, in expected: SeafilePage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, let library = expected.folder.library,
              report.pageID == expected.id, report.libraryID == library.id,
              let item = report.items.first(where: { $0.id == id }), let version = item.version else { throw SeafileFailure.changed }
        return try await prepareHistoricalDownload(in: expected, to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            retaining: access, confirming: current, validating: {
                let refreshed = try await client.libraryTrash(library, page: expected.id)
                let matches = refreshed.items.compactMap(\.version).filter { $0.path == version.path && $0.commit == version.commit }
                guard matches == [version] else { throw SeafileFailure.changed }
            }, reading: {
                try await client.readHistoricalFile(in: library.id, path: String(decoding: version.path, as: UTF8.self),
                    name: item.name, commit: version.commit, object: version.object, byteCount: version.byteCount)
            })
    }

    public func inspectTrashFolderDownload(_ id: UUID, from report: SeafileTrashReport, in expected: SeafilePage)
        async throws -> SeafileTrashFolderDownload {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, let library = expected.folder.library,
              report.pageID == expected.id, report.libraryID == library.id,
              let row = report.items.first(where: { $0.id == id }), let removal = row.folderVersion else {
            throw SeafileFailure.changed
        }
        let snapshot = try await run {
            try await client.captureTrashFolder(removal, named: row.name, in: library, page: expected.id)
        }
        _ = try checkedPage(expected)
        return .init(pageID: expected.id, libraryID: library.id, removal: removal, snapshot: snapshot, name: row.name)
    }

    public func compareTrashText(_ id: UUID, from report: SeafileTrashReport, in expected: SeafilePage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> TextComparisonDocuments {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, let library = expected.folder.library, !report.isIncomplete,
              report.pageID == expected.id, report.libraryID == library.id,
              let item = report.items.first(where: { $0.id == id && $0.canCompareText }), let deleted = item.version
        else { throw SeafileFailure.changed }
        let directories = item.originalFolder.split(separator: "/").map(String.init)
        let pair = try await run {
            func verifyDeleted() async throws {
                guard await current() else { throw SeafileFailure.changed }
                let fresh = try await client.libraryTrash(library, page: expected.id)
                guard !fresh.isIncomplete,
                      fresh.items.compactMap(\.version).filter({ $0.path == deleted.path && $0.commit == deleted.commit }) == [deleted],
                      await current() else { throw SeafileFailure.changed }
            }
            func file(at page: SeafilePage) -> SeafileItem? {
                page.items.first { !$0.isFolder && $0.name.utf8.elementsEqual(item.name.utf8) }
            }
            try await verifyDeleted()
            let observed = try await client.resolveFolder(library: library, directories: directories)
            guard !observed.isIncomplete, let version = observed.directoryVersion, await current() else {
                throw SeafileFailure.changed
            }
            guard let live = file(at: observed) else { throw SeafileFailure.missingFormerFile }
            guard live.canReadText else { throw SeafileFailure.unsupportedText }
            let removedBytes = try await client.readHistoricalFile(in: library.id,
                path: String(decoding: deleted.path, as: UTF8.self), name: item.name,
                commit: deleted.commit, object: deleted.object, byteCount: deleted.byteCount)
            guard await current() else { throw SeafileFailure.changed }
            let liveBytes = try await client.read(live, in: observed.folder, limit: Self.maximumTextBytes)
            try await verifyDeleted()
            let checked = try await client.resolveFolder(library: library, directories: directories)
            guard !checked.isIncomplete, checked.folder == observed.folder, checked.directoryVersion == version,
                  file(at: checked)?.storedFile == live.storedFile, await current() else { throw SeafileFailure.changed }
            do {
                return try TextComparisonDocuments(left: TextDocumentValue.original(removedBytes),
                    right: TextDocumentValue.original(liveBytes))
            } catch { throw SeafileFailure.unsupportedText }
        }
        _ = try checkedPage(expected)
        guard await current() else { throw SeafileFailure.changed }
        return pair
    }

    public func copyFileFromTrash(_ id: UUID, from report: SeafileTrashReport, named name: String, in expected: SeafilePage,
        history: SeafileUploadHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        guard allowsServerChanges, expected.canCopyEarlierVersions else { throw SeafileFailure.uploadUnavailable }
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, let library = expected.folder.library, !report.isIncomplete,
              report.pageID == expected.id, report.libraryID == library.id,
              let row = report.items.first(where: { $0.id == id && $0.canCopyToNewFile }), let removed = row.version
        else { throw SeafileFailure.changed }
        guard Self.acceptsUploadName(name) else { throw FileOperationFailure.invalidRequest }
        let baseline = try SeafileUploadRoot(expected)
        try baseline.requireVacant(name)
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw SeafileFailure.changed }
            return try await Self.upload(.remoteTrash(removed, name: row.name, library: library, page: expected.id, client: client),
                named: name, in: expected, client: client, strictRoot: baseline, history: history, confirming: current).outcome
        }
    }

    public func prepareTrashFolderDownload(_ download: SeafileTrashFolderDownload, in expected: SeafilePage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedDirectoryPlan {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, download.pageID == expected.id,
              let library = expected.folder.library, library.id == download.libraryID else { throw SeafileFailure.changed }
        return try await prepareFolderPublication(download.snapshot.manifest, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, retaining: access, observing: directorySelection, confirming: current) {
            let deadline = ContinuousClock.now + .seconds(60)
            func checkInventory() async throws {
                guard await current() else { throw FileOperationFailure.sourceChanged }
                let observed = try await client.captureTrashFolder(download.removal, named: download.name,
                    in: library, page: expected.id, deadline: deadline)
                guard observed == download.snapshot else { throw SeafileFailure.changed }
            }
            try await checkInventory()
            var contents: [CloudDownloadProducer] = []
            for (index, file) in download.snapshot.files.enumerated() {
                guard await current() else { throw FileOperationFailure.sourceChanged }
                guard ContinuousClock.now < deadline, let count = file.bytes else { throw SeafileFailure.unavailable }
                let path = String(decoding: file.path, as: UTF8.self)
                guard let leaf = path.split(separator: "/").last else { throw SeafileFailure.changed }
                let bytes = try await client.readHistoricalFile(in: library.id, path: path, name: String(leaf),
                    commit: download.removal.commit, object: file.object, byteCount: count)
                contents.append(.init(body: bytes, access: access))
                await progress?(index + 1)
            }
            try await checkInventory()
            return contents
        }
    }

    public func uploadNewFile(_ source: SeafileUploadSelection, named name: String, in expected: SeafilePage,
                              excluding roots: [URL], history: SeafileUploadHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        guard allowsServerChanges else { throw SeafileFailure.uploadUnavailable }
        let client = try checkedPage(expected)
        guard Self.acceptsUploadName(name) else { throw FileOperationFailure.invalidRequest }
        return try await run(deliveringSettlement: true) {
            try await Self.upload(.file(source, excluding: roots), named: name, in: expected, client: client,
                strictRoot: nil, history: history, confirming: current).outcome
        }
    }

    public func duplicateFile(_ original: SeafileItem, named name: String, in expected: SeafilePage,
                              history: SeafileUploadHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        guard allowsServerChanges else { throw SeafileFailure.uploadUnavailable }
        let (client, row) = try checkedFile(original, in: expected)
        guard row.canDuplicate else { throw SeafileFailure.unsupportedFile }
        guard Self.acceptsDraftName(name, differingFrom: row.name) else { throw FileOperationFailure.invalidRequest }
        let baseline = try SeafileUploadRoot(expected)
        try baseline.requireVacant(name)
        return try await run(deliveringSettlement: true) {
            try await Self.upload(.remoteFile(row, folder: expected.folder, client: client), named: name, in: expected,
                client: client, strictRoot: baseline, history: history, confirming: current).outcome
        }
    }

    public func copyEarlierVersion(_ id: UUID, from versions: SeafileRevisionHistory, named name: String,
        in expected: SeafilePage, history: SeafileUploadHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        guard allowsServerChanges, expected.canCopyEarlierVersions else { throw SeafileFailure.uploadUnavailable }
        let (client, row) = try checkedFile(versions.item, in: expected)
        guard versions.pageID == expected.id,
              let version = versions.versions.first(where: { $0.id == id && $0.canCopyToNewFile }) else {
            throw SeafileFailure.changed
        }
        guard Self.acceptsDraftName(name, differingFrom: row.name) else { throw FileOperationFailure.invalidRequest }
        let baseline = try SeafileUploadRoot(expected)
        try baseline.requireVacant(name)
        return try await run(deliveringSettlement: true) {
            try await Self.upload(.remoteVersion(row, version: version, folder: expected.folder, client: client),
                named: name, in: expected, client: client, strictRoot: baseline, history: history, confirming: current).outcome
        }
    }

    public func paneCopySource(_ item: SeafileItem, in expected: SeafilePage) throws -> SeafilePaneCopySource {
        let (_, row) = try checkedFile(item, in: expected)
        guard !expected.isIncomplete, expected.directoryVersion != nil, row.canDuplicate else { throw SeafileFailure.unsupportedFile }
        return .init(session: self, page: expected, file: row, revision: .current)
    }

    public func priorVersionPaneCopySource(_ id: UUID, from versions: SeafileRevisionHistory, in expected: SeafilePage,
        to destination: SeafilePage) throws -> SeafilePaneCopySource {
        let (_, row) = try checkedFile(versions.item, in: expected, allowingStaged: true)
        guard versions.pageID == expected.id, destination.canReceiveFileCopy(from: expected),
              let version = versions.versions.first(where: { $0.id == id && $0.canCopyToNewFile }) else {
            throw SeafileFailure.changed
        }
        return .init(session: self, page: expected, file: row, revision: .earlier(version, receivingPage: destination.id))
    }

    public func folderPaneCopySource(_ item: SeafileItem, in expected: SeafilePage, to destination: SeafilePage)
        async throws -> SeafileFolderPaneCopy {
        let client = try checkedPage(expected)
        guard destination.canReceiveFolderCopy(item, from: expected), let folder = expected.folderDownloadSource(item) else {
            throw SeafileFailure.changed
        }
        let snapshot = try await run { try await client.captureFolderDownload(folder, in: expected, flat: true) }
        _ = try checkedPage(expected)
        let files = snapshot.files.enumerated().compactMap { index, file -> CloudUploadGroup.File<Int>? in
            guard file.item.canDuplicate, let bytes = file.item.byteCount else { return nil }
            return .init(name: file.item.name, bytes: Int(bytes), source: index)
        }
        guard files.count == snapshot.files.count,
              CloudUploadGroup.valid(files, minimum: 0, acceptsName: Self.acceptsUploadName,
                matches: SeafileUploadRoot.namesMatch) else { throw SeafileFailure.folderPaneCopyUnavailable }
        return .init(session: self, page: expected, item: item, destination: destination.id, snapshot: snapshot, files: files)
    }

    private func checkFolderPaneCopy(_ source: SeafileFolderPaneCopy, member: Int?, before deadline: ContinuousClock.Instant,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        let client = try checkedPage(source.page)
        guard source.session === self, let folder = source.page.folderDownloadSource(source.item),
              folder == source.snapshot.folders.first, member.map(source.snapshot.files.indices.contains) != false
        else { throw SeafileFailure.changed }
        let body: Data? = try await run {
            func requireCurrent() async throws {
                try Task.checkCancellation()
                guard await current(), ContinuousClock.now < deadline else { throw SeafileFailure.changed }
            }
            func recheck() async throws {
                try await requireCurrent()
                let fresh = try await client.captureFolderDownload(folder, in: source.page, deadline: deadline, flat: true)
                guard source.snapshot.matches(fresh) else { throw SeafileFailure.changed }
                try await requireCurrent()
            }
            try await recheck()
            guard let member else { return nil }
            let file = source.snapshot.files[member]
            let data = try await client.read(file.item, in: file.parent, limit: SeafileUploadSelection.maximumBytes)
            try await recheck()
            return data
        }
        _ = try checkedPage(source.page)
        return body
    }

    public func copyFromConnectedFolder(_ source: SeafilePaneCopySource, named name: String, in expected: SeafilePage,
        history: SeafileUploadHistory, allowingDifferentAccount: Bool = false,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        guard allowsServerChanges else { throw SeafileFailure.uploadUnavailable }
        let client = try checkedPage(expected)
        let differentAccount = expected.reconnectIdentity != source.page.reconnectIdentity
        guard source.session !== self, expected.canReceiveFileCopy(from: source.page, allowingDifferentAccount: allowingDifferentAccount)
        else { throw SeafileFailure.changed }
        if case .earlier(_, let receivingPage) = source.revision, receivingPage != expected.id || differentAccount {
            throw SeafileFailure.changed
        }
        guard Self.acceptsUploadName(name) else { throw FileOperationFailure.invalidRequest }
        let baseline = try SeafileUploadRoot(expected)
        try baseline.requireVacant(name)
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw SeafileFailure.changed }
            return try await Self.upload(.connectedFile(source, recheckingAccount: differentAccount), named: name, in: expected, client: client,
                strictRoot: baseline, history: history, confirming: current).outcome
        }
    }

    private func usePaneCopySource<Value: Sendable>(_ source: SeafilePaneCopySource, recheckingAccount: Bool,
        _ work: @escaping @Sendable (SeafileClient, SeafileItem, SeafileLocation) async throws -> Value) async throws -> Value {
        let allowsStagedSource = source.earlierVersion != nil
        let (client, row) = try checkedFile(source.file, in: source.page, allowingStaged: allowsStagedSource)
        let value = try await run {
            if recheckingAccount { try await client.requireCurrentAccount() }
            return try await work(client, row, source.page.folder)
        }
        _ = try checkedFile(source.file, in: source.page, allowingStaged: allowsStagedSource)
        return value
    }

    public func publishTextCopy(_ contents: TextDocumentValue, named name: String, of original: SeafileItem,
                                in expected: SeafilePage, history: SeafileUploadHistory, earlier: SeafileEarlierDraft? = nil,
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        guard allowsServerChanges else { throw SeafileFailure.uploadUnavailable }
        let (client, row) = try checkedFile(original, in: expected)
        let bytes = contents.encoded
        guard row.canReadText, (1...Self.maximumTextBytes).contains(bytes.count), Self.acceptsDraftName(name, differingFrom: row.name)
        else { throw SeafileFailure.invalidDraft }
        if let earlier {
            guard earlier.folder.matchesNamedFolder(expected.folder), row.matchesDraftOriginal(earlier.item)
            else { throw SeafileFailure.changed }
        }
        let root = try SeafileUploadRoot(expected)
        try root.requireVacant(name)
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw SeafileFailure.changed }
            let source = UploadSource.draft(bytes, validating: {
                if let earlier { try await client.checkPriorVersion(earlier.version, of: row, in: expected.folder) }
            })
            try await source.validate()
            return try await Self.upload(source, named: name, in: expected, client: client,
                strictRoot: root, history: history, confirming: current).outcome
        }
    }

    public func publishCachedTextCopy(_ contents: TextDocumentValue, named name: String, from source: SeafileCachedDraftSource,
        in expected: SeafilePage, history: SeafileUploadHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        guard allowsServerChanges else { throw SeafileFailure.uploadUnavailable }
        let client = try checkedPage(expected)
        guard expected.canUploadNewFile else { throw SeafileFailure.uploadUnavailable }
        guard source.canPublish(to: expected), try client.uploadAccount() == source.account else { throw SeafileFailure.changed }
        let bytes = contents.encoded
        guard contents.format.encoding == .utf8, (1...Self.maximumTextBytes).contains(bytes.count),
              Self.acceptsDraftName(name, differingFrom: source.item.name) else { throw SeafileFailure.invalidDraft }
        let baseline = try SeafileUploadRoot(expected)
        try baseline.requireVacant(name)
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw SeafileFailure.changed }
            return try await Self.upload(.cachedDraft(bytes), named: name, in: expected, client: client,
                strictRoot: baseline, history: history, confirming: current).outcome
        }
    }

    public func uploadNewFiles(_ sources: [SeafileUploadSelection], excluding roots: [URL], in expected: SeafilePage,
                               history: SeafileUploadHistory,
                               confirming current: @escaping @MainActor @Sendable () -> Bool,
                               reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> CloudUploadGroupReport {
        guard allowsServerChanges else { throw SeafileFailure.uploadUnavailable }
        let client = try checkedPage(expected)
        let baseline = try SeafileUploadRoot(expected)
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: UploadSource.file($0, excluding: roots)) }
        guard CloudUploadGroup.valid(files, acceptsName: Self.acceptsUploadName, matches: SeafileUploadRoot.namesMatch)
        else { throw SeafileFailure.invalidUploadGroup }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw SeafileFailure.changed }
            let page = try await client.checkUploadRoot(expected.folder, version: baseline.version)
            guard try SeafileUploadRoot(page) == baseline else { throw SeafileFailure.changed }
            return await Self.uploadGroup(files, starting: page, baseline: baseline, client: client,
                history: history, confirming: current, reporting: progress)
        }
    }

    public func uploadLocalFolder(_ source: SeafileUploadFolder, named name: String, in expected: SeafilePage, excluding roots: [URL],
                                  history: SeafileUploadHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool,
                                  reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> SeafileFolderUploadReport {
        guard allowsServerChanges, expected.canCreateNewFolder else { throw SeafileFailure.uploadUnavailable }
        let client = try checkedPage(expected)
        let files = source.files.map { CloudUploadGroup.File(name: $0.name, bytes: $0.bytes,
            source: UploadSource.folderFile($0.source, in: source, excluding: roots)) }
        return try await run(deliveringSettlement: true) {
            try await Self.publishFolder(files, named: name, in: expected, client: client, history: history,
                confirming: current, reporting: progress, checkingSource: { try await source.validate(excluding: roots) })
        }
    }

    public func copyFolderBetweenLibraries(_ source: SeafileFolderPaneCopy, named name: String, in expected: SeafilePage,
        history: SeafileUploadHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> SeafileFolderUploadReport {
        let client = try checkedPage(expected)
        guard allowsServerChanges, source.session !== self, source.destination == expected.id,
              expected.canReceiveFolderCopy(source.item, from: source.page) else { throw SeafileFailure.changed }
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let files = source.files.map { file in
                CloudUploadGroup.File(name: file.name, bytes: file.bytes, source: UploadSource.connectedFolderMember(
                    source, file.source, deadline, current))
            }
            return try await Self.publishFolder(files, named: name, in: expected, client: client, history: history,
                confirming: current, reporting: progress, checkingSource: {
                    _ = try await source.session.checkFolderPaneCopy(source, member: nil, before: deadline, confirming: current)
                })
        }
    }

    private static func publishFolder(_ files: [CloudUploadGroup.File<UploadSource>], named name: String, in expected: SeafilePage,
        client: SeafileClient, history: SeafileUploadHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void,
        checkingSource: @escaping @Sendable () async throws -> Void) async throws -> SeafileFolderUploadReport {
        let created = try await createCheckedItem(.folder, named: name, in: expected, client: client,
            history: history, confirming: current, checkingSource: checkingSource)
        guard case .created(_, false) = created.outcome, let child = created.item?.folder, !files.isEmpty else {
            return .init(folder: created.outcome, files: nil)
        }
        let report: CloudUploadGroupReport
        do {
            guard await current() else { throw CancellationError() }
            let page = try await client.currentUploadFolder(child)
            guard page.folder == child, page.items.isEmpty else { throw SeafileFailure.changed }
            let root = try SeafileUploadRoot(page)
            report = await uploadGroup(files, starting: page, baseline: root, client: client,
                history: history, confirming: current, reporting: progress)
        } catch {
            let stop: CloudUploadGroupReport.Stop = if Task.isCancelled || error is CancellationError { .cancelled }
                else { .refused(name: name, reason: (error as? SeafileFailure ?? .unavailable).userMessage) }
            report = .init(verified: 0, total: files.count, stop: stop)
        }
        return .init(folder: created.outcome, files: report)
    }

    private static func uploadGroup(_ files: [CloudUploadGroup.File<UploadSource>], starting first: SeafilePage, baseline: SeafileUploadRoot,
                                    client: SeafileClient, history: SeafileUploadHistory,
                                    confirming current: @escaping @MainActor @Sendable () -> Bool,
                                    reporting progress: @MainActor @Sendable (Int, Int) -> Void) async -> CloudUploadGroupReport {
        var page = first, root = baseline
        return await CloudUploadGroup.perform(files, checkingSlot: { file in
            guard await current() else { throw SeafileFailure.changed }
            try baseline.requireVacant(file.name)
            try await file.source.validate()
        }, reporting: progress, writing: { file in
            let result = try await upload(file.source, named: file.name, in: page, client: client,
                strictRoot: root, history: history, confirming: current)
            switch result.outcome {
            case .created(_, let retained):
                guard let next = result.next else { return .unconfirmed }
                page = next.page
                root = next.root
                return retained ? .verifiedWithRecord : .verified
            case .needsReview: return .unconfirmed
            case .stoppedWithLocalRecord: return .stoppedWithRecord
            }
        }, message: { ($0 as? SeafileFailure ?? .unavailable).userMessage })
    }

    public func createNewItem(_ kind: SeafileNewItemKind, named name: String, in expected: SeafilePage,
                              history: SeafileUploadHistory,
                              confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        guard allowsServerChanges else { throw SeafileFailure.uploadUnavailable }
        let client = try checkedPage(expected)
        return try await run(deliveringSettlement: true) {
            try await Self.createCheckedItem(kind, named: name, in: expected, client: client, history: history, confirming: current).outcome
        }
    }

    private struct NewItemResult: Sendable {
        let outcome: SeafileUploadOutcome
        var item: SeafileItem?
    }

    private static func createCheckedItem(_ kind: SeafileNewItemKind, named name: String, in expected: SeafilePage,
        client: SeafileClient, history: SeafileUploadHistory, confirming current: @MainActor @Sendable () -> Bool,
        checkingSource: @Sendable () async throws -> Void = {}) async throws -> NewItemResult {
        guard expected.canCreateNewItem, (kind != .folder || expected.canCreateNewFolder), kind.acceptsName(name),
              let library = expected.folder.library
        else { throw SeafileFailure.uploadUnavailable }
        let baseline = try SeafileUploadRoot(expected)
        try baseline.requireVacant(name)
        let parent = expected.folder.directories.map(\.name)
        let intent = SeafileUploadIntent(version: parent.isEmpty ? 2 : 4, id: UUID(), account: try client.uploadAccount(), libraryID: library.id,
            libraryName: library.name, name: name, byteCount: 0, digest: Data(), newItem: kind, parent: parent.isEmpty ? nil : parent)
        guard await current() else { throw SeafileFailure.changed }
        let request = try client.newItemRequest(for: intent, in: expected.folder)
        let record = try await history.add(intent)
        var submitted = false
        do {
            try await checkingSource()
            let checked = try await client.checkUploadRoot(expected.folder, version: baseline.version)
            let currentRoot = try SeafileUploadRoot(checked)
            try currentRoot.requireVacant(name)
            guard currentRoot == baseline, await current() else { throw SeafileFailure.changed }
            try Task.checkCancellation()
            submitted = true
            let item = try await client.submitNewItem(request, for: intent, addingTo: baseline, in: expected.folder)
            try Task.checkCancellation()
            let retired = await retireUpload(record, from: history)
            return .init(outcome: .created(name: name, localRecordRetained: !retired), item: item)
        } catch {
            if submitted { return .init(outcome: .needsReview) }
            guard await retireUpload(record, from: history) else { return .init(outcome: .stoppedWithLocalRecord) }
            throw error
        }
    }

    private struct FileUploadResult: Sendable {
        let outcome: SeafileUploadOutcome
        var next: (page: SeafilePage, root: SeafileUploadRoot)?
    }

    private enum UploadSource: Sendable {
        case file(SeafileUploadSelection, excluding: [URL])
        case folderFile(ResidentLocalFileSource, in: SeafileUploadFolder, excluding: [URL])
        case remoteFile(SeafileItem, folder: SeafileLocation, client: SeafileClient)
        case remoteVersion(SeafileItem, version: SeafilePriorVersion, folder: SeafileLocation, client: SeafileClient)
        case remoteTrash(SeafileTrashReport.FileVersion, name: String, library: SeafileLocation.Library, page: UUID, client: SeafileClient)
        case connectedFile(SeafilePaneCopySource, recheckingAccount: Bool)
        case connectedFolderMember(SeafileFolderPaneCopy, Int, ContinuousClock.Instant, @MainActor @Sendable () -> Bool)
        case draft(Data, validating: @Sendable () async throws -> Void)
        case cachedDraft(Data)

        var rechecksReceivingAccount: Bool {
            switch self {
            case .cachedDraft: true
            case .connectedFile(_, let recheckingAccount): recheckingAccount
            default: false
            }
        }

        func read() async throws -> Data {
            switch self {
            case .draft(let bytes, _), .cachedDraft(let bytes): return bytes
            case .remoteFile(let item, let folder, let client):
                return try await client.read(item, in: folder, limit: SeafileUploadSelection.maximumBytes)
            case .remoteVersion(let item, let version, let folder, let client):
                try await client.checkPriorVersion(version, of: item, in: folder)
                return try await client.readPriorVersion(version, of: item, in: folder, upTo: SeafileUploadSelection.maximumBytes)
            case .remoteTrash(let removed, let name, let library, _, let client):
                func readRemoval() async throws -> Data {
                    try await validate()
                    return try await client.readHistoricalFile(in: library.id, path: String(decoding: removed.path, as: UTF8.self),
                        name: name, commit: removed.commit, object: removed.object, byteCount: removed.byteCount)
                }
                let original = try await readRemoval()
                guard try await readRemoval() == original else { throw SeafileFailure.changed }
                return original
            case .connectedFile(let source, let recheckingAccount):
                return try await source.session.usePaneCopySource(source, recheckingAccount: recheckingAccount) { client, row, folder in
                    if let version = source.earlierVersion {
                        try await client.checkPriorVersion(version, of: row, in: folder)
                        return try await client.readPriorVersion(version, of: row, in: folder, upTo: SeafileUploadSelection.maximumBytes)
                    }
                    return try await client.read(row, in: folder, limit: SeafileUploadSelection.maximumBytes)
                }
            case .connectedFolderMember(let source, let index, let deadline, let current):
                guard let bytes = try await source.session.checkFolderPaneCopy(source, member: index, before: deadline, confirming: current)
                else { throw SeafileFailure.changed }
                return bytes
            case .folderFile(let file, let folder, let roots):
                return try await folder.read(file, excluding: roots)
            case .file(let source, let roots):
                let bytes = try await source.read(excluding: roots)
                guard bytes.count == source.byteCount else { throw SeafileFailure.localUploadChanged }
                return bytes
            }
        }

        func validate() async throws {
            switch self {
            case .file(let source, let roots): try await source.validate(excluding: roots)
            case .folderFile(_, let folder, let roots): try await folder.validate(excluding: roots)
            case .remoteFile(let item, let folder, let client): try await client.checkSelectedFile(item, in: folder)
            case .remoteVersion(let item, let version, let folder, let client):
                try await client.checkPriorVersion(version, of: item, in: folder)
            case .remoteTrash(let removed, _, let library, let page, let client):
                let fresh = try await client.libraryTrash(library, page: page)
                let matches = fresh.items.compactMap(\.version).filter { $0.path == removed.path && $0.commit == removed.commit }
                guard !fresh.isIncomplete, matches == [removed] else { throw SeafileFailure.changed }
            case .connectedFile(let source, let recheckingAccount):
                try await source.session.usePaneCopySource(source, recheckingAccount: recheckingAccount) { client, row, folder in
                    if let version = source.earlierVersion {
                        try await client.checkPriorVersion(version, of: row, in: folder)
                    } else {
                        try await client.checkSelectedFile(row, in: folder)
                    }
                }
            case .connectedFolderMember(let source, _, let deadline, let current):
                _ = try await source.session.checkFolderPaneCopy(source, member: nil, before: deadline, confirming: current)
            case .draft(_, let validate): try await validate()
            case .cachedDraft: break
            }
        }
    }

    private static func upload(_ source: UploadSource, named name: String, in page: SeafilePage,
                               client: SeafileClient, strictRoot: SeafileUploadRoot?,
                               history: SeafileUploadHistory, confirming current: @MainActor @Sendable () -> Bool)
        async throws -> FileUploadResult {
        guard page.canUploadNewFile, let library = page.folder.library, let version = page.directoryVersion
        else { throw SeafileFailure.uploadUnavailable }
        let account = try client.uploadAccount(), folder = page.folder
        func checkDestination() async throws {
            let observed = try await client.checkUploadRoot(folder, version: version)
            if let strictRoot {
                let fresh = try SeafileUploadRoot(observed)
                try fresh.requireVacant(name)
                guard fresh == strictRoot else { throw SeafileFailure.changed }
            }
            guard await current() else { throw SeafileFailure.changed }
        }
        if source.rechecksReceivingAccount { try await client.requireCurrentAccount() }
        try await checkDestination()
        let bytes = try await source.read()
        let parent = folder.directories.map(\.name)
        let intent = SeafileUploadIntent(version: parent.isEmpty ? 1 : 3, id: UUID(), account: account, libraryID: library.id,
            libraryName: library.name, name: name, byteCount: bytes.count, digest: Data(SHA256.hash(data: bytes)),
            parent: parent.isEmpty ? nil : parent)
        let receipt = try await history.add(intent)
        var submitted = false
        do {
            try await checkDestination()
            let request = try await client.uploadRequest(for: intent, bytes: bytes, in: folder)
            try await source.validate()
            try await checkDestination()
            if case .connectedFile(let pane, _) = source, pane.earlierVersion != nil {
                _ = try await pane.session.checkedFile(pane.file, in: pane.page, allowingStaged: true)
                guard await current() else { throw SeafileFailure.changed }
            }
            if source.rechecksReceivingAccount { try await client.requireCurrentAccount() }
            try await history.revalidate(receipt)
            guard await current() else { throw SeafileFailure.changed }
            try Task.checkCancellation()
            submitted = true
            let acknowledgement = try await client.submitUpload(request, for: intent)
            // Preserve a valid server reply even if Stop arrives before readback.
            try await Task.detached(priority: .utility) { try await history.acknowledge(acknowledgement, for: receipt) }.value
            try Task.checkCancellation()
            let item = try await client.verifyUpload(acknowledgement, bytes: bytes, in: folder)
            let next: (SeafilePage, SeafileUploadRoot)?
            if let strictRoot {
                guard item.name.utf8.elementsEqual(name.utf8) else { throw SeafileFailure.changed }
                let reloaded = try await client.currentUploadFolder(folder)
                next = (reloaded, try strictRoot.checkAdding(item, in: reloaded))
            } else { next = nil }
            // An accepted write still needs its readback and account check
            // when the initiating editor or pane loses focus.
            if source.rechecksReceivingAccount { try await client.requireCurrentAccount() }
            try Task.checkCancellation()
            let retired = await retireUpload(receipt, from: history)
            return .init(outcome: .created(name: item.name, localRecordRetained: !retired), next: next)
        } catch {
            if submitted { return .init(outcome: .needsReview) }
            guard await retireUpload(receipt, from: history) else { return .init(outcome: .stoppedWithLocalRecord) }
            throw error
        }
    }

    public func pendingUploads(in expected: SeafilePage, history: SeafileUploadHistory) async throws -> [SeafileUploadReview] {
        let account = try checkedPage(expected).uploadAccount()
        let records = try await history.pending(account: account)
        _ = try checkedPage(expected)
        return records
    }

    public static func acceptsLibraryName(_ name: String) -> Bool { SeafileUploadIntent.acceptsName(name) }

    public func createLibrary(named name: String, in expected: SeafilePage, history: SeafileUploadHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        let client = try checkedPage(expected)
        guard allowsServerChanges, expected.folder.isRoot, expected.canCreateLibrary else { throw SeafileFailure.uploadUnavailable }
        guard Self.acceptsLibraryName(name) else { throw FileOperationFailure.invalidRequest }
        guard !expected.items.contains(where: { SeafileUploadRoot.namesMatch($0.name, name) }) else { throw SeafileFailure.nameInUse }
        let intent = SeafileLibraryIntent(id: UUID(), account: try client.uploadAccount(), name: name)
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw SeafileFailure.changed }
            _ = try await client.requireVacantLibraryName(name, in: expected.folder)
            guard await current() else { throw SeafileFailure.changed }
            let record = try await history.addLibrary(intent)
            var submitted = false
            do {
                let before = try await client.requireVacantLibraryName(name, in: expected.folder)
                let request = try client.libraryCreationRequest(intent)
                guard await current() else { throw SeafileFailure.changed }
                try Task.checkCancellation()
                submitted = true
                let created = try await client.submitLibraryCreation(request, exactName: name)
                guard !before.items.contains(where: { $0.folder?.library?.id == created }),
                      try await client.checkLibraryCreation(intent, matching: created) == .matchingEmptyLibrary
                else { return .needsReview }
                try Task.checkCancellation()
                let retired = await Self.retireLibraryRecord(record, from: history)
                return .created(name: name, localRecordRetained: !retired)
            } catch {
                if submitted { return .needsReview }
                guard await Self.retireLibraryRecord(record, from: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func pendingLibraryCreations(in expected: SeafilePage, history: SeafileUploadHistory) async throws -> [SeafileLibraryCreationReview] {
        try await pendingLibraryChanges(in: expected, history: history).compactMap {
            if case .creation(let creation) = $0 { return creation }
            return nil
        }
    }

    public func pendingLibraryChanges(in expected: SeafilePage, history: SeafileUploadHistory) async throws -> [SeafileLibraryReview] {
        guard allowsServerChanges else { throw SeafileFailure.uploadUnavailable }
        let account = try checkedPage(expected).uploadAccount()
        let records = try await history.pendingLibraries(account: account)
        _ = try checkedPage(expected)
        return records
    }

    public func checkLibraryCreation(_ review: SeafileLibraryCreationReview, in expected: SeafilePage, history: SeafileUploadHistory)
        async throws -> SeafileLibraryCreationState {
        let client = try checkedPage(expected)
        guard allowsServerChanges, try client.uploadAccount() == review.intent.account else { throw SeafileFailure.changed }
        return try await run {
            let record = try await history.reserveLibrary(review.intent)
            defer { withExtendedLifetime(record) {} }
            return try await client.checkLibraryCreation(review.intent, matching: nil)
        }
    }

    public func clearLibraryCreation(_ review: SeafileLibraryCreationReview, in expected: SeafilePage,
                                     history: SeafileUploadHistory) async throws {
        let client = try checkedPage(expected)
        guard allowsServerChanges, try client.uploadAccount() == review.intent.account else { throw SeafileFailure.changed }
        try await run { try await history.retireLibrary(history.reserveLibrary(review.intent)) }
    }

    public func renameLibrary(_ item: SeafileItem, to name: String, in expected: SeafilePage, history: SeafileUploadHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> SeafileUploadOutcome {
        let client = try checkedPage(expected)
        guard allowsServerChanges, let displayed = page, displayed.canRenameLibrary(item),
              let library = displayed.items.first(where: { $0.id == item.id })?.folder?.library else {
            throw SeafileFailure.libraryRenameUnavailable
        }
        guard Self.acceptsLibraryName(name), !SeafileUploadRoot.namesMatch(name, library.name) else {
            throw FileOperationFailure.invalidRequest
        }
        guard !displayed.items.contains(where: { SeafileUploadRoot.namesMatch($0.name, name) }) else { throw SeafileFailure.nameInUse }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw SeafileFailure.changed }
            let before = try await client.observeLibraryRename(library, to: name, in: expected.folder)
            guard await current() else { throw SeafileFailure.changed }
            let intent = SeafileLibraryIntent(id: UUID(), account: try client.uploadAccount(), name: name, rename: before)
            let record = try await history.addLibrary(intent)
            var submitted = false
            do {
                let request = try client.libraryRenameRequest(intent)
                guard try await client.observeLibraryRename(library, to: name, in: expected.folder) == before,
                      await current() else { throw SeafileFailure.changed }
                try Task.checkCancellation()
                submitted = true
                try await client.submitLibraryRename(request)
                guard try await client.checkLibraryRename(intent) == .newNameVisible else { return .needsReview }
                try Task.checkCancellation()
                let retired = await Self.retireLibraryRecord(record, from: history)
                return .created(name: name, localRecordRetained: !retired)
            } catch {
                if submitted { return .needsReview }
                guard await Self.retireLibraryRecord(record, from: history) else { return .stoppedWithLocalRecord }
                throw error
            }
        }
    }

    public func checkLibraryRename(_ review: SeafileLibraryRenameReview, in expected: SeafilePage, history: SeafileUploadHistory)
        async throws -> SeafileLibraryRenameState {
        let client = try checkedPage(expected)
        guard allowsServerChanges, try client.uploadAccount() == review.intent.account else { throw SeafileFailure.changed }
        return try await run {
            let record = try await history.reserveLibrary(review.intent)
            defer { withExtendedLifetime(record) {} }
            return try await client.checkLibraryRename(review.intent)
        }
    }

    public func clearLibraryRename(_ review: SeafileLibraryRenameReview, in expected: SeafilePage,
                                   history: SeafileUploadHistory) async throws {
        let client = try checkedPage(expected)
        guard allowsServerChanges, try client.uploadAccount() == review.intent.account else { throw SeafileFailure.changed }
        try await run { try await history.retireLibrary(history.reserveLibrary(review.intent)) }
    }

    private static func retireLibraryRecord(_ record: SeafileUploadHistory.LibraryReservation, from history: SeafileUploadHistory)
        async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retireLibrary(record); return true }
            catch { return false }
        }.value
    }

    public func checkUpload(_ review: SeafileUploadReview, in expected: SeafilePage, history: SeafileUploadHistory)
        async throws -> SeafileUploadState {
        let client = try checkedPage(expected)
        guard try client.uploadAccount() == review.intent.account else { throw SeafileFailure.changed }
        let result = try await run {
            let receipt = try await history.reserve(review)
            defer { withExtendedLifetime(receipt) {} }
            let acknowledgement = try await history.acknowledgement(for: receipt)
            return try await client.checkUpload(review.intent, acknowledgement: acknowledgement, connectionID: expected.folder.connectionID)
        }
        _ = try checkedPage(expected)
        return result
    }

    public func clearUpload(_ review: SeafileUploadReview, in expected: SeafilePage, history: SeafileUploadHistory) async throws {
        guard allowsServerChanges else { throw SeafileFailure.uploadUnavailable }
        let account = try checkedPage(expected).uploadAccount()
        guard account == review.intent.account else { throw SeafileFailure.changed }
        try await run {
            let receipt = try await history.reserve(review)
            try await history.retire(receipt)
        }
    }

    private static func retireUpload(_ record: SeafileUploadHistory.Reservation, from history: SeafileUploadHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(record); return true }
            catch { return false }
        }.value
    }

    public func readText(_ item: SeafileItem, in expected: SeafilePage) async throws -> TextDocumentValue {
        try await readCheckedText(item, in: expected).contents
    }

    public func readTextForLocalDraft(_ item: SeafileItem, in expected: SeafilePage)
        async throws -> (contents: TextDocumentValue, source: SeafileCachedDraftSource) {
        let (contents, row, client) = try await readCheckedText(item, in: expected)
        return (contents, .init(account: try client.uploadAccount(), identity: client.reconnectIdentity,
                                folder: expected.folder, item: row))
    }

    private func readCheckedText(_ item: SeafileItem, in expected: SeafilePage)
        async throws -> (contents: TextDocumentValue, row: SeafileItem, client: SeafileClient) {
        let (client, row) = try checkedFile(item, in: expected)
        guard row.canReadText else { throw SeafileFailure.unsupportedText }
        let bytes = try await run { try await client.read(row, in: expected.folder, limit: Self.maximumTextBytes) }
        _ = try checkedFile(item, in: expected)
        do { return (try TextDocumentValue.original(bytes), row, client) }
        catch { throw SeafileFailure.unsupportedText }
    }

    public func validateTextSelection(_ item: SeafileItem, in expected: SeafilePage) async throws {
        let (client, row) = try checkedFile(item, in: expected)
        guard row.canReadText else { throw SeafileFailure.unsupportedText }
        try await run { try await client.checkSelectedFile(row, in: expected.folder) }
        _ = try checkedFile(item, in: expected)
    }

    public func readImage(_ item: SeafileItem, in expected: SeafilePage) async throws -> CloudRasterSnapshot {
        let (client, row) = try checkedFile(item, in: expected)
        guard row.canPreviewImage else { throw ArchiveImagePreviewFailure.invalidImage }
        let snapshot = try await run {
            let bytes = try await client.read(row, in: expected.folder, limit: CloudRasterSnapshot.maximumBytes)
            return try await CloudRasterSnapshot.decode(bytes, named: row.name)
        }
        _ = try checkedFile(item, in: expected)
        return snapshot
    }

    public func readPreviewBytes(_ item: SeafileItem, in expected: SeafilePage, limit: Int = 25 * 1024 * 1024) async throws -> Data {
        let (client, row) = try checkedFile(item, in: expected)
        let bytes = try await run { try await client.read(row, in: expected.folder, limit: limit) }
        _ = try checkedFile(item, in: expected)
        return bytes
    }

    public func versionHistory(for item: SeafileItem, in expected: SeafilePage) async throws -> SeafileRevisionHistory {
        let (client, row) = try checkedFile(item, in: expected, allowingStaged: true)
        let result = try await run { try await client.priorVersions(of: row, in: expected.folder) }
        _ = try checkedFile(item, in: expected, allowingStaged: true)
        return .init(pageID: expected.id, item: row, versions: result.versions, isIncomplete: result.isIncomplete)
    }

    public func selectedBrowserAddress(for item: SeafileItem, in expected: SeafilePage) async throws -> URL {
        let client = try checkedPage(expected)
        guard let row = page?.items.first(where: { $0.id == item.id }), row.canOpenInBrowser else { throw SeafileFailure.changed }
        let address = try await run { try await client.browserAddress(for: row, in: expected.folder) }
        _ = try checkedPage(expected)
        return address
    }

    public func libraryProperties(for item: SeafileItem, in expected: SeafilePage) async throws -> SeafileLibraryProperties {
        let client = try checkedPage(expected)
        guard expected.folder.isRoot,
              let library = page?.items.first(where: { $0.id == item.id })?.folder?.library
        else { throw SeafileFailure.changed }
        let properties = try await run { try await client.libraryProperties(library) }
        _ = try checkedPage(expected)
        return properties
    }

    public func readTextVersion(_ id: UUID, from history: SeafileRevisionHistory, in expected: SeafilePage)
        async throws -> TextDocumentValue {
        try await readVersions(id, from: history, in: expected, includingCurrent: false).saved
    }

    public func readVersionForLocalDraft(_ id: UUID, from history: SeafileRevisionHistory, in expected: SeafilePage)
        async throws -> (contents: TextDocumentValue, source: SeafileEarlierDraft) {
        guard history.canCompare, expected.folder.nameSearch == nil else { throw SeafileFailure.changed }
        let result = try await readVersions(id, from: history, in: expected, includingCurrent: false)
        return (result.saved, result.source)
    }

    public func compareTextVersion(_ id: UUID, from history: SeafileRevisionHistory, in expected: SeafilePage)
        async throws -> TextComparisonDocuments {
        let pair = try await readVersions(id, from: history, in: expected, includingCurrent: true)
        guard let current = pair.current else { throw SeafileFailure.unsupportedText }
        return .init(left: pair.saved, right: current)
    }

    public func prepareVersionDownload(_ id: UUID, from history: SeafileRevisionHistory, in expected: SeafilePage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        let (client, file) = try checkedFile(history.item, in: expected, allowingStaged: true)
        guard history.pageID == expected.id, let version = history.versions.first(where: { $0.id == id && $0.canDownload })
        else { throw SeafileFailure.changed }
        if version.requiresDownloadStaging {
            return try await prepareSelectedDownload(file, earlier: version, client: client, in: expected, to: destination,
                using: operations, chosenCloudRoots: chosenCloudRoots, retaining: access, observing: nil,
                stagingIn: stateDirectory, receivedBytes: receivedBytes, confirming: current)
        }
        return try await prepareHistoricalDownload(in: expected, to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            retaining: access, confirming: current, validating: {
                try await client.checkPriorVersion(version, of: file, in: expected.folder)
            }, reading: {
                try await client.readPriorVersion(version, of: file, in: expected.folder, upTo: CloudDownloadProducer.maximumBufferedBytes)
            })
    }

    private func prepareHistoricalDownload(in expected: SeafilePage, to destination: URL, using operations: RecoverableFileOperations,
        chosenCloudRoots: [URL], retaining access: any Sendable, confirming current: @escaping @MainActor @Sendable () -> Bool,
        validating validate: @escaping @Sendable () async throws -> Void, reading read: @escaping @Sendable () async throws -> Data)
        async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (target, bytes) = try await run {
            try await CloudDownloadProducer.readEarlierVersion(to: destination, using: operations,
                chosenCloudRoots: chosenCloudRoots, confirming: current, validating: validate, reading: read)
        }
        _ = try checkedPage(expected)
        let plan = try await operations.prepareLocalDownload(target, name: destination.lastPathComponent) { check in
            try check()
            return CloudDownloadProducer(body: bytes, access: access)
        }
        do {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            _ = try checkedPage(expected)
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    private struct ReadVersions: Sendable {
        let saved: TextDocumentValue
        let current: TextDocumentValue?
        let source: SeafileEarlierDraft
    }

    private func readVersions(_ id: UUID, from history: SeafileRevisionHistory, in expected: SeafilePage,
                              includingCurrent: Bool) async throws -> ReadVersions {
        let (client, file) = try checkedFile(history.item, in: expected, allowingStaged: true)
        guard history.pageID == expected.id, let version = history.versions.first(where: { $0.id == id }),
              version.canReadText, !includingCurrent || file.canReadText
        else { throw SeafileFailure.changed }
        let result = try await run {
            try await client.checkPriorVersion(version, of: file, in: expected.folder)
            let saved = try await client.readPriorVersion(version, of: file, in: expected.folder)
            let current = if includingCurrent { try await client.read(file, in: expected.folder, limit: Self.maximumTextBytes) }
                else { nil as Data? }
            try await client.checkPriorVersion(version, of: file, in: expected.folder)
            do {
                return try ReadVersions(saved: TextDocumentValue.original(saved), current: current.map(TextDocumentValue.original),
                    source: .init(item: file, folder: expected.folder, version: version))
            } catch { throw SeafileFailure.unsupportedText }
        }
        _ = try checkedFile(history.item, in: expected, allowingStaged: true)
        return result
    }

    public func prepareDownload(_ item: SeafileItem, in expected: SeafilePage, to destination: URL,
                                using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                retaining access: any Sendable, observing directorySelection: FileOperationSelection? = nil,
                                stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (client, row) = try checkedFile(item, in: expected, allowingStaged: true)
        return try await prepareSelectedDownload(row, earlier: nil, client: client, in: expected, to: destination,
            using: operations, chosenCloudRoots: chosenCloudRoots, retaining: access, observing: directorySelection,
            stagingIn: stateDirectory, receivedBytes: receivedBytes, confirming: current)
    }

    private func prepareSelectedDownload(_ row: SeafileItem, earlier: SeafilePriorVersion?, client: SeafileClient,
        in expected: SeafilePage, to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
        retaining access: any Sendable, observing directorySelection: FileOperationSelection?, stagingIn stateDirectory: URL?,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?, confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let needsStaging = earlier != nil || row.requiresDownloadStaging
        guard !needsStaging || stateDirectory != nil else { throw SeafileFailure.downloadStagingUnavailable }
        let name = destination.lastPathComponent
        let parent = destination.deletingLastPathComponent()
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) { [receive] in
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: directorySelection)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            if needsStaging {
                guard let stateDirectory, let size = earlier?.byteCount ?? row.storedFile?.bytes else {
                    throw SeafileFailure.downloadStagingUnavailable
                }
                let spool = try await ProviderTransferSpool.openSeafileDownload(in: stateDirectory, expectedBytes: Int(size))
                do {
                    if let earlier {
                        try await client.receivePriorVersion(earlier, of: row, in: expected.folder, into: spool,
                            receiving: receive, confirming: current, progress: receivedBytes)
                    } else {
                        try await client.receiveFile(row, in: expected.folder, into: spool, receiving: receive,
                            confirming: current, progress: receivedBytes)
                    }
                    return (target, .init(staged: try await spool.seal(expectedSHA256: nil), access: access))
                } catch {
                    await spool.closeAndDrain()
                    throw error
                }
            }
            let bytes = try await client.read(row, in: expected.folder, limit: CloudDownloadProducer.maximumBufferedBytes)
            return (target, .init(body: bytes, access: access))
        }
        func validate() async throws {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            _ = try checkedFile(row, in: expected, allowingStaged: true)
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

    public func inspectFolderDownload(_ item: SeafileItem, in expected: SeafilePage) async throws -> SeafileFolderDownload {
        let client = try checkedPage(expected)
        guard let shown = page, let folder = shown.folderDownloadSource(item) else { throw SeafileFailure.folderDownloadUnavailable }
        let snapshot = try await run { try await client.captureFolderDownload(folder, in: shown) }
        _ = try checkedPage(expected)
        return .init(pageID: shown.id, itemID: item.id, snapshot: snapshot)
    }

    public func prepareFolderDownload(_ download: SeafileFolderDownload, in expected: SeafilePage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedDirectoryPlan {
        let client = try checkedPage(expected)
        guard let shown = page, download.pageID == shown.id, let item = shown.items.first(where: { $0.id == download.itemID }),
              let source = shown.folderDownloadSource(item), source == download.snapshot.folders.first else { throw SeafileFailure.changed }
        return try await prepareFolderPublication(download.snapshot.manifest, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, retaining: access, observing: directorySelection, confirming: current) {
            let deadline = ContinuousClock.now + .seconds(60)
            func checkInventory() async throws {
                guard await current() else { throw FileOperationFailure.sourceChanged }
                let observed = try await client.captureFolderDownload(source, in: shown, deadline: deadline)
                guard download.snapshot.matches(observed) else { throw SeafileFailure.changed }
            }
            try await checkInventory()
            var contents: [CloudDownloadProducer] = []
            for (index, file) in download.snapshot.files.enumerated() {
                guard await current() else { throw FileOperationFailure.sourceChanged }
                guard ContinuousClock.now < deadline else { throw SeafileFailure.unavailable }
                let body = try await client.read(file.item, in: file.parent, limit: CloudDownloadProducer.maximumBufferedBytes)
                contents.append(.init(body: body, access: access))
                await progress?(index + 1)
            }
            try await checkInventory()
            return contents
        }
    }

    private func prepareFolderPublication(_ manifest: DownloadTreeManifest, in expected: SeafilePage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection?, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reading: @escaping @Sendable () async throws -> [CloudDownloadProducer]) async throws -> ReceivedDirectoryPlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let name = destination.lastPathComponent
        let (target, producer): (LocalFilePublicationDirectory, CloudFolderDownloadProducer) = try await run {
            let directory = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalFolderDownload(directory, name: name,
                longestPathBytes: manifest.longestPathBytes, observing: directorySelection)
            let contents = try await reading()
            return (directory, .init(manifest: manifest, contents: contents, access: access))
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

    private func checkedPage(_ expected: SeafilePage) throws -> SeafileClient {
        try Task.checkCancellation()
        guard let client, client.connectionID == expected.folder.connectionID, page?.id == expected.id else {
            throw SeafileFailure.changed
        }
        return client
    }

    private func checkedFile(_ item: SeafileItem, in expected: SeafilePage,
                             allowingStaged: Bool = false) throws -> (SeafileClient, SeafileItem) {
        let client = try checkedPage(expected)
        guard expected.folder.nameSearch == nil, let row = page?.items.first(where: { $0.id == item.id }), !row.isFolder
        else { throw SeafileFailure.changed }
        guard row.canDownload || allowingStaged && row.requiresDownloadStaging else { throw SeafileFailure.unsupportedFile }
        return (client, row)
    }

    public func disconnect() async {
        let stopping = slot.invalidate()
        client = nil
        page = nil
        verification = nil
        starReview = nil
        await stopping?.drain()
        slot.finishDrain(stopping)
    }

    private func run<Value: Sendable>(deliveringSettlement: Bool = false,
        discarding discard: (@Sendable (Value) async -> Void)? = nil,
        _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        let lease = try slot.start(busyError: SeafileFailure.busy, work)
        defer { slot.finish(id: lease.id) }
        let value = try await ProviderSessionSlot.awaitTask(lease.task, deliveringSettlement: deliveringSettlement)
        do {
            guard lease.expectedGeneration == slot.generation else { throw SeafileFailure.changed }
            return value
        } catch {
            await discard?(value)
            throw error
        }
    }
}

private struct SeafileClient: Sendable {
    typealias Transport = @Sendable (URLRequest, Int) async throws -> BoundedProviderHTTPS.Reply
    typealias Stream = @Sendable (URLRequest, Int, @Sendable (BoundedProviderHTTPS.Reply) throws -> Void,
                                 @Sendable (Data, Int) async throws -> Void) async throws -> Void

    private struct Login: Encodable {
        let username: String
        let password: String
        let platform = "mac"
        let device_id: String
        let device_name = "Traverse"
    }

    private struct Authorization: Decodable { let token: String }
    private struct Account: Decodable {
        let email: String
        let usage: Int64?
        let total: Int64?
    }
    private struct LibraryWire: Decodable {
        let id: String?
        let name: String?
        let type: String?
        let owner: String?
        let encrypted: Bool?
        let virtual: Bool?
        let permission: String?
        let mtime: Int64?
    }
    private struct LibraryDetails: Decodable {
        let id: String
        let name: String
        let type: String
        let owner: String
        let encrypted: Bool
        let permission: String
        let root: String
        let headCommitID: String
        let size: Int64?
        let fileCount: Int64?
        let mtime: Int64?

        private enum CodingKeys: String, CodingKey {
            case id, name, type, owner, encrypted, permission, root, size, mtime
            case headCommitID = "head_commit_id"
            case fileCount = "file_count"
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(String.self, forKey: .id)
            name = try values.decode(String.self, forKey: .name)
            type = try values.decode(String.self, forKey: .type)
            owner = try values.decode(String.self, forKey: .owner)
            encrypted = try values.decode(Bool.self, forKey: .encrypted)
            permission = try values.decode(String.self, forKey: .permission)
            root = try values.decode(String.self, forKey: .root)
            headCommitID = try values.decode(String.self, forKey: .headCommitID)
            size = try? values.decode(Int64.self, forKey: .size)
            fileCount = try? values.decode(Int64.self, forKey: .fileCount)
            mtime = try? values.decode(Int64.self, forKey: .mtime)
        }
    }
    private struct ItemWire: Decodable {
        let id: String?
        let name: String?
        let type: String?
        let size: Int64?
        let mtime: Int64?
        let permission: String?
    }
    private struct UploadedFile: Decodable {
        let id: String
        let name: String
        let size: Int
    }

    private struct StarredItemsReply: Decodable {
        struct Entry: Decodable {
            let library: String
            let path: String?
            let name: String?
            let directory: Bool?
            let deleted: Bool?
            let encrypted: Bool?
            let modified: String?

            enum CodingKeys: String, CodingKey {
                case library = "repo_id", path, name = "obj_name", directory = "is_dir", deleted
                case encrypted = "repo_encrypted", modified = "mtime"
            }

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                library = try values.decode(String.self, forKey: .library)
                path = try? values.decode(String.self, forKey: .path)
                name = try? values.decode(String.self, forKey: .name)
                directory = try? values.decode(Bool.self, forKey: .directory)
                deleted = try? values.decode(Bool.self, forKey: .deleted)
                encrypted = try? values.decode(Bool.self, forKey: .encrypted)
                modified = try? values.decode(String.self, forKey: .modified)
            }

            func matchesFile(_ file: SeafileItem, in library: SeafileLocation.Library, at expected: String) -> Bool {
                self.library == library.id && path?.utf8.elementsEqual(expected.utf8) == true
                    && directory == false && deleted == false && encrypted == false
                    && name?.utf8.elementsEqual(file.name.utf8) == true
                    && modified.flatMap { try? Date.ISO8601FormatStyle().parse($0) } == file.modifiedAt
            }
        }

        let rows: [Entry]
        enum CodingKeys: String, CodingKey { case rows = "starred_item_list" }
    }

    let connectionID: UUID
    private let server: SeafileServer
    private let account: String
    private let token: String
    private let allowsUploads: Bool
    private let allowsNewItems: Bool
    private let allowsLibraryCreation: Bool
    private let allowsLibraryRename: Bool
    let reconnectIdentity: SeafileReconnectIdentity
    let savedNickname: String?
    private let send: Transport
    var savedGrant: SeafileSavedGrant {
        .init(server: server, account: account, deviceToken: token, allowsUploads: allowsUploads, allowsNewItems: allowsNewItems)
    }

    func separateBrowser() -> Self {
        .init(connectionID: UUID(), server: server, account: account, token: token, allowsUploads: allowsUploads,
            allowsNewItems: allowsNewItems, allowsLibraryCreation: allowsLibraryCreation, allowsLibraryRename: allowsLibraryRename,
            reconnectIdentity: reconnectIdentity,
            savedNickname: savedNickname, send: send)
    }

    static func connect(to server: SeafileServer, username: String, password: String, device: UUID, code: String?,
                        allowingUploads: Bool, allowingNewItems: Bool, allowingLibraryCreation: Bool, allowingLibraryRename: Bool,
                        send: @escaping Transport) async throws -> Self {
        guard WebDAVServer.validCredential(username, limit: 1_024), WebDAVServer.validCredential(password, limit: 4_096)
        else { throw SeafileFailure.invalidCredentials }
        let login = Login(username: username, password: password, device_id: device.uuidString.lowercased())
        var request = URLRequest(url: try server.endpoint(["api2", "auth-token"]))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let code { request.setValue(code, forHTTPHeaderField: "X-Seafile-OTP") }
        request.httpBody = try JSONEncoder().encode(login)
        try Task.checkCancellation()
        let reply = try await send(request, 16 << 10)
        try Task.checkCancellation()
        if reply.status == 400 && reply.headers["X-Seafile-OTP"]?.lowercased() == "required" { throw SeafileFailure.verificationRequired }
        guard reply.status == 200 else {
            throw [400, 401].contains(reply.status) ? SeafileFailure.invalidCredentials : .status(reply.status)
        }
        guard reply.body.count <= 16 << 10, let authorization = try? JSONDecoder().decode(Authorization.self, from: reply.body),
              SeafileSavedGrant.validDeviceToken(authorization.token) else { throw SeafileFailure.unexpectedReply }
        return try await authorize(on: server, token: authorization.token, matching: nil, allowingUploads: allowingUploads,
            allowingNewItems: allowingNewItems, allowingLibraryCreation: allowingLibraryCreation,
            allowingLibraryRename: allowingLibraryRename, send: send)
    }

    static func authorize(on server: SeafileServer, token: String, matching expectedAccount: String?,
                          allowingUploads: Bool, allowingNewItems: Bool, allowingLibraryCreation: Bool, allowingLibraryRename: Bool,
                          savedNickname: String? = nil,
                          send: @escaping Transport) async throws -> Self {
        guard SeafileSavedGrant.validDeviceToken(token) else { throw SeafileFailure.invalidCredentials }
        let profile = try await get(["api2", "account", "info"], on: server, token: token, send: send, limit: 32 << 10)
        guard let account = try? JSONDecoder().decode(Account.self, from: profile.body),
              WebDAVServer.validCredential(account.email, limit: 1_024) else { throw SeafileFailure.unexpectedReply }
        guard expectedAccount.map({ account.email.utf8.elementsEqual($0.utf8) }) ?? true else {
            throw SeafileFailure.savedAccountChanged
        }
        return .init(connectionID: UUID(), server: server, account: account.email, token: token, allowsUploads: allowingUploads,
            allowsNewItems: allowingUploads && allowingNewItems, allowsLibraryCreation: allowingUploads && allowingNewItems && allowingLibraryCreation,
            allowsLibraryRename: allowingLibraryRename,
            reconnectIdentity: try .init(server: server, account: account.email), savedNickname: savedNickname, send: send)
    }

    func list(_ folder: SeafileLocation) async throws -> SeafilePage {
        guard folder.nameSearch == nil, folder.connectionID == connectionID, folder.directories.count <= SeafileLocation.maximumDirectoryDepth
        else { throw SeafileFailure.changed }
        let libraryRows = try await libraries()
        let root = SeafileLocation(connectionID: connectionID)
        guard let library = folder.library else {
            return .init(id: UUID(), serverName: server.displayName, path: [root], items: libraryRows.items,
                isIncomplete: libraryRows.partial, allowsNewCopies: allowsUploads, canUploadNewFile: false, canCreateNewItem: false,
                canCreateLibrary: allowsLibraryCreation && !libraryRows.partial, canRenameLibraries: allowsLibraryRename && !libraryRows.partial,
                reconnectIdentity: reconnectIdentity,
                directoryVersion: nil, savedNickname: savedNickname)
        }
        guard libraryRows.items.contains(where: { $0.folder?.library == library }) else { throw SeafileFailure.changed }
        let path = "/" + folder.directories.map(\.name).joined(separator: "/")
        guard path.utf8.count <= 4_096, folder.directories.allSatisfy({ Self.validEntryName($0.name) && Self.validObjectID($0.version) })
        else { throw SeafileFailure.responseLimit }
        let response = try await Self.get(["api2", "repos", library.id, "dir"], on: server,
            query: [.init(name: "p", value: path), .init(name: "recursive", value: "0")],
            token: token, send: send, limit: 4 << 20)
        guard let version = response.headers["oid"], Self.validObjectID(version),
              let permissions = response.headers["dir_perm"], ["r", "rw"].contains(permissions),
              folder.directories.last.map({ $0.version == version }) ?? true else { throw SeafileFailure.changed }
        guard let reply = try? JSONDecoder().decode([ItemWire].self, from: response.body) else { throw SeafileFailure.unexpectedReply }
        guard reply.count <= 2_000 else { throw SeafileFailure.responseLimit }
        var items: [SeafileItem] = [], names: Set<Data> = []
        for row in reply {
            try Task.checkCancellation()
            guard let name = row.name, Self.validEntryName(name), let id = row.id, Self.validObjectID(id),
                  let kind = row.type, ["dir", "file"].contains(kind), row.size.map({ $0 >= 0 }) ?? true else { continue }
            guard names.insert(Data(name.utf8)).inserted else { throw SeafileFailure.unexpectedReply }
            let child = kind == "dir" && folder.directories.count < SeafileLocation.maximumDirectoryDepth
                ? SeafileLocation(connectionID: connectionID, library: library, directories: folder.directories + [.init(name: name, version: id)])
                : nil
            if kind == "dir", child == nil { continue }
            let storedFile: SeafileItem.StoredFile?
            if kind == "file", let size = row.size, let modified = row.mtime, Self.date(modified) != nil {
                storedFile = .init(objectID: id, bytes: size, modified: modified)
            } else { storedFile = nil }
            items.append(.init(id: UUID(), name: name, folder: child, byteCount: kind == "file" ? row.size : nil,
                modifiedAt: row.mtime.flatMap(Self.date), storedFile: storedFile))
        }
        let ancestors = (0...folder.directories.count).map {
            SeafileLocation(connectionID: connectionID, library: library, directories: Array(folder.directories.prefix($0)))
        }
        let writable = allowsUploads && permissions == "rw" && items.count == reply.count
            && (folder.directories.isEmpty || SeafileUploadIntent.validParent(folder.directories.map(\.name)))
        return .init(id: UUID(), serverName: server.displayName, path: [root] + ancestors, items: items,
            isIncomplete: items.count != reply.count, allowsNewCopies: allowsUploads,
            canUploadNewFile: writable, canCreateNewItem: writable && allowsNewItems,
            reconnectIdentity: reconnectIdentity, directoryVersion: version, savedNickname: savedNickname)
    }

    func resolveFolder(library: SeafileLocation.Library, directories: [String]) async throws -> SeafilePage {
        guard directories.count <= SeafileLocation.maximumDirectoryDepth, directories.allSatisfy(Self.validEntryName),
              directories.joined(separator: "/").utf8.count < 4_096 else { throw SeafileFailure.changed }
        let root = SeafileLocation(connectionID: connectionID, library: library)
        let start = try await list(root)
        guard !directories.isEmpty else { return start }
        var page = start
        for name in directories {
            guard !page.isIncomplete, let child = page.items.first(where: { $0.name.utf8.elementsEqual(name.utf8) })?.folder
            else { throw SeafileFailure.changed }
            page = try await list(child)
        }
        // The root object identifies a directory tree. Recheck at handoff.
        let checked = try await list(root)
        guard let version = start.directoryVersion, checked.directoryVersion == version, !checked.isIncomplete else {
            throw SeafileFailure.changed
        }
        return page
    }

    func captureFolderDownload(_ source: SeafileLocation, in displayed: SeafilePage,
                               deadline: ContinuousClock.Instant = .now + .seconds(60),
                               flat: Bool = false) async throws -> SeafileFolderDownloadSnapshot {
        guard let library = displayed.folder.library, let version = displayed.directoryVersion else { throw SeafileFailure.changed }
        func checkTime() throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw SeafileFailure.unavailable }
        }
        func checkParent() async throws {
            try checkTime()
            let observed = try await resolveFolder(library: library, directories: displayed.folder.directories.map(\.name))
            guard !observed.isIncomplete, observed.folder == displayed.folder, observed.directoryVersion == version,
                  observed.items.contains(where: { $0.folder == source }) else { throw SeafileFailure.changed }
        }
        try await checkParent()
        var nodes: [DownloadTreeManifest.Node] = []
        var folders: [SeafileLocation] = []
        var files: [SeafileFolderDownloadSnapshot.File] = []
        var remainingBytes = Int64(CloudDownloadProducer.maximumBufferedBytes)
        func capture(_ folder: SeafileLocation, at relative: [Data]) async throws {
            try checkTime()
            let producer = CloudFolderDownloadProducer.self
            guard relative.count <= producer.maximumDepth, folders.count <= producer.maximumFolders
            else { throw SeafileFailure.folderDownloadUnavailable }
            let listing = try await list(folder)
            guard !listing.isIncomplete, listing.items.count <= producer.maximumFiles + producer.maximumFolders,
                  relative.count < producer.maximumDepth || listing.items.isEmpty else { throw SeafileFailure.folderDownloadUnavailable }
            folders.append(folder)
            nodes.append(.init(components: relative, size: nil))
            for row in listing.items.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
                let name = Data(row.name.utf8)
                guard DownloadTreeManifest.localName(name) != nil else { throw SeafileFailure.folderDownloadUnavailable }
                let components = relative + [name]
                if let child = row.folder {
                    guard !flat else { throw SeafileFailure.folderPaneCopyUnavailable }
                    try await capture(child, at: components)
                } else {
                    guard files.count < producer.maximumFiles, let size = row.storedFile?.bytes, (0...remainingBytes).contains(size)
                    else { throw SeafileFailure.folderDownloadUnavailable }
                    remainingBytes -= size
                    nodes.append(.init(components: components, size: UInt64(size)))
                    files.append(.init(item: row, parent: folder))
                }
            }
        }
        try await capture(source, at: [])
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw SeafileFailure.folderDownloadUnavailable }
        try await checkParent()
        try checkTime()
        return .init(manifest: manifest, folders: folders, files: files)
    }

    static func filenameQuery(_ text: String) -> String? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !query.isEmpty && WebDAVServer.validCredential(query, limit: 128) ? query : nil
    }

    /// Walk versioned listings instead of asking the installation to search
    /// account content. The query is used only in this worker.
    func findNames(_ text: String, beneath scope: SeafileLocation, expecting expectedVersion: String? = nil) async throws -> SeafilePage {
        guard let query = Self.filenameQuery(text), let library = scope.library, scope.nameSearch == nil
        else { throw SeafileFailure.changed }
        let deadline = ContinuousClock.now + .seconds(12)
        let first = try await list(scope)
        guard let version = first.directoryVersion, expectedVersion.map({ $0 == version }) != false
        else { throw SeafileFailure.changed }
        let maximumFolders = 12, maximumMatches = 100
        let maximumDepth = min(scope.directories.count + 3, SeafileLocation.maximumDirectoryDepth)
        let locale = Locale(identifier: "en_US_POSIX")
        var folders = [scope], matches: [SeafileItem] = []
        var cursor = 0, incomplete = false
        while cursor < folders.count {
            try Task.checkCancellation()
            let folder = folders[cursor]
            cursor += 1
            let observed: SeafilePage
            if folder == scope { observed = first }
            else {
                guard ContinuousClock.now < deadline else { incomplete = true; break }
                do { observed = try await list(folder) }
                catch let failure as SeafileFailure
                    where [.changed, .accessDenied, .responseLimit].contains(failure) {
                    incomplete = true
                    continue
                }
            }
            incomplete = incomplete || observed.isIncomplete
            for row in observed.items {
                try Task.checkCancellation()
                if let child = row.folder {
                    if folders.count < maximumFolders, child.directories.count <= maximumDepth { folders.append(child) }
                    else { incomplete = true }
                }
                guard row.name.range(of: query, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil else { continue }
                guard matches.count < maximumMatches, row.isFolder || row.storedFile != nil else { incomplete = true; continue }
                matches.append(.init(id: UUID(), name: row.name, folder: nil, byteCount: row.byteCount, modifiedAt: row.modifiedAt,
                    storedFile: nil, searchMatch: .init(parent: folder, file: row.storedFile, folder: row.folder)))
            }
        }
        guard try await list(scope).directoryVersion == version else { throw SeafileFailure.changed }
        let collection = SeafileLocation(connectionID: connectionID, library: library, directories: scope.directories, nameSearch: query)
        return .init(id: UUID(), serverName: server.displayName, path: first.path + [collection], items: matches.sorted {
            ($0.name, $0.containingPath ?? "") < ($1.name, $1.containingPath ?? "")
        }, isIncomplete: incomplete, allowsNewCopies: allowsUploads, canUploadNewFile: false, canCreateNewItem: false,
            reconnectIdentity: reconnectIdentity, directoryVersion: version, savedNickname: savedNickname)
    }

    func storage() async throws -> SeafileStorageStatus {
        let reply = try await Self.get(["api2", "account", "info"], on: server, token: token, send: send, limit: 32 << 10)
        guard let profile = try? JSONDecoder().decode(Account.self, from: reply.body),
              profile.email.utf8.elementsEqual(account.utf8) else { throw SeafileFailure.changed }
        return .init(used: profile.usage.flatMap { $0 >= 0 ? $0 : nil }, total: profile.total.flatMap { $0 > 0 ? $0 : nil })
    }

    func starredItems(in library: SeafileLocation.Library, on page: UUID) async throws -> SeafileStarredReport {
        guard try await libraries().items.contains(where: { $0.folder?.library == library }) else { throw SeafileFailure.changed }
        let stars = try await readStarredRows()
        var items: [SeafileStarredReport.Item] = [], incomplete = false, paths = Set<Data>()
        for row in stars where row.library == library.id && row.path != "/" {
            try Task.checkCancellation()
            guard let path = row.path, path.hasPrefix("/"), (2...4_096).contains(path.utf8.count),
                  let directory = row.directory, row.deleted == false, row.encrypted == false,
                  let modified = row.modified, (1...64).contains(modified.utf8.count),
                  let date = try? Date.ISO8601FormatStyle().parse(modified) else { incomplete = true; continue }
            let pathBody = directory && path.hasSuffix("/") ? path.dropFirst().dropLast() : path.dropFirst()
            let components = pathBody.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            let maximumDepth = SeafileLocation.maximumDirectoryDepth + (directory ? 0 : 1)
            guard let name = components.last, row.name?.utf8.elementsEqual(name.utf8) == true,
                  components.count <= maximumDepth, components.allSatisfy(Self.validEntryName) else {
                incomplete = true
                continue
            }
            let binding = Data(components.joined(separator: "/").utf8)
            guard paths.insert(binding).inserted else { throw SeafileFailure.unexpectedReply }
            let parent = Array(components.dropLast())
            items.append(.init(id: UUID(), name: name, containingFolder: ([library.name] + parent).joined(separator: " / "),
                               isFolder: directory, parent: parent, path: binding, modified: date))
        }
        items.sort {
            if $0.isFolder != $1.isFolder { return $0.isFolder }
            return ($0.name, $0.containingFolder) < ($1.name, $1.containingFolder)
        }
        return .init(items: items, isIncomplete: incomplete, page: page, library: library)
    }

    private func readStarredRows() async throws -> [StarredItemsReply.Entry] {
        let reply = try await Self.get(["api", "v2.1", "starred-items"], on: server, token: token, send: send, limit: 1 << 20)
        guard let stars = try? JSONDecoder().decode(StarredItemsReply.self, from: reply.body) else { throw SeafileFailure.unexpectedReply }
        guard stars.rows.count <= 2_000 else { throw SeafileFailure.responseLimit }
        return stars.rows
    }

    private func starLocation(for file: SeafileItem, in expected: SeafilePage) throws -> (SeafileLocation.Library, String) {
        guard expected.canChangeStar(file), let library = expected.folder.library, Self.validEntryName(file.name)
        else { throw SeafileFailure.changed }
        let path = "/" + (expected.folder.directories.map(\.name) + [file.name]).joined(separator: "/")
        guard path.utf8.count <= 4_096 else { throw SeafileFailure.responseLimit }
        return (library, path)
    }

    func checkedStar(for file: SeafileItem, in expected: SeafilePage) async throws -> Bool {
        let (library, path) = try starLocation(for: file, in: expected)
        let stars = try await readStarredRows()
        guard !stars.contains(where: { $0.library == library.id && $0.path == nil }) else { throw SeafileFailure.unexpectedReply }
        let matching = stars.filter { $0.library == library.id && $0.path?.utf8.elementsEqual(path.utf8) == true }
        guard matching.count <= 1, matching.first.map({ $0.matchesFile(file, in: library, at: path) }) != false
        else { throw SeafileFailure.changed }
        let listing = try await list(expected.folder)
        guard listing.canCreateNewItem, !listing.isIncomplete, listing.directoryVersion == expected.directoryVersion,
              listing.items.contains(where: { !$0.isFolder && $0.name.utf8.elementsEqual(file.name.utf8) && $0.storedFile == file.storedFile })
        else { throw SeafileFailure.changed }
        return !matching.isEmpty
    }

    func changeStar(for file: SeafileItem, in expected: SeafilePage, isStarred: Bool,
        confirming current: @MainActor @Sendable () -> Bool) async throws -> SeafileStarChange {
        let (library, path) = try starLocation(for: file, in: expected)
        let fields: [URLQueryItem] = [.init(name: "repo_id", value: library.id), .init(name: "path", value: path)]
        var request = URLRequest(url: try server.endpoint(["api", "v2.1", "starred-items"], query: isStarred ? [] : fields))
        request.httpMethod = isStarred ? "POST" : "DELETE"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if isStarred {
            guard let body = NativeOAuthPKCE.formBody(fields) else { throw SeafileFailure.changed }
            request.httpBody = body
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        guard await current() else { throw SeafileFailure.changed }
        try Task.checkCancellation()
        let reply: BoundedProviderHTTPS.Reply
        do { reply = try await send(request, 16 << 10) }
        catch { return .needsReview }
        if [400, 401, 403, 404].contains(reply.status) { throw SeafileFailure.status(reply.status) }
        guard reply.status == 200, reply.body.count <= 16 << 10, !Task.isCancelled else { return .needsReview }
        struct Removed: Decodable { let success: Bool }
        let decoder = JSONDecoder()
        let accepted = if isStarred {
            (try? decoder.decode(StarredItemsReply.Entry.self, from: reply.body))?.matchesFile(file, in: library, at: path) == true
        } else {
            (try? decoder.decode(Removed.self, from: reply.body))?.success == true
        }
        guard accepted, (try? await checkedStar(for: file, in: expected)) == isStarred else { return .needsReview }
        return .verified(isStarred: isStarred)
    }

    func libraryTrash(_ library: SeafileLocation.Library, page: UUID) async throws -> SeafileTrashReport {
        func requireLibrary() async throws {
            guard try await libraries().items.contains(where: { $0.folder?.library == library }) else {
                throw SeafileFailure.changed
            }
        }
        try await requireLibrary()
        var items: [SeafileTrashReport.Item] = []
        var cursor: String?
        var visited = Set<String>()
        var omittedRows = false
        var reachedEnd = false
        for _ in 0..<2 {
            var query = [URLQueryItem(name: "path", value: "/"),
                         URLQueryItem(name: "show_days", value: String(SeafileTrashReport.maximumDays))]
            if let cursor { query.append(.init(name: "scan_stat", value: cursor)) }
            let reply = try await Self.get(["api", "v2.1", "repos", library.id, "trash"], on: server,
                query: query, token: token, send: send, limit: 256 << 10)
            guard let listing = try? JSONDecoder().decode(SeafileTrashReply.self, from: reply.body) else {
                throw SeafileFailure.unexpectedReply
            }
            guard listing.data.count <= 100 else { throw SeafileFailure.responseLimit }
            let rows = listing.data.compactMap { $0.item(validatingObjectID: Self.validObjectID) }
            items.append(contentsOf: rows)
            omittedRows = omittedRows || rows.count != listing.data.count
            if !listing.more {
                reachedEnd = listing.scanState == nil
                break
            }
            guard let next = listing.scanState, (1...4_096).contains(next.utf8.count),
                  next.utf8.allSatisfy({ (32...126).contains($0) }), visited.insert(next).inserted else { break }
            cursor = next
        }
        try await requireLibrary()
        return .init(libraryName: library.name, items: items.sorted { $0.deletedAt > $1.deletedAt },
            isIncomplete: omittedRows || !reachedEnd, pageID: page, libraryID: library.id)
    }

    func captureTrashFolder(_ removal: SeafileTrashReport.FolderVersion, named name: String, in library: SeafileLocation.Library,
                            page: UUID, deadline: ContinuousClock.Instant = .now + .seconds(60)) async throws -> SeafileTrashFolderSnapshot {
        let producer = CloudFolderDownloadProducer.self
        let root = String(decoding: removal.path, as: UTF8.self)
        guard root.hasPrefix("/"), let slash = root.lastIndex(of: "/"), root.suffix(from: root.index(after: slash)).utf8.elementsEqual(name.utf8),
              Self.validObjectID(removal.commit) else { throw SeafileFailure.changed }
        func checkTime() throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw SeafileFailure.unavailable }
        }
        func checkRemoval() async throws {
            try checkTime()
            let report = try await libraryTrash(library, page: page)
            let selected = report.items.compactMap(\.folderVersion).filter {
                $0.path == removal.path && $0.commit == removal.commit
            }
            guard selected == [removal] else { throw SeafileFailure.changed }
        }
        func entries(at directory: String, maximum: Int) async throws -> [SeafileCommitDirectoryReply.Row] {
            try checkTime()
            guard directory.utf8.count <= 4_096 else { throw SeafileFailure.folderDownloadUnavailable }
            let reply = try await Self.get(["api", "v2.1", "repos", library.id, "commits", removal.commit, "dir"],
                on: server, query: [.init(name: "path", value: directory)], token: token, send: send, limit: 256 << 10)
            guard let decoded = try? JSONDecoder().decode(SeafileCommitDirectoryReply.self, from: reply.body),
                  decoded.entries.count <= maximum else { throw SeafileFailure.folderDownloadUnavailable }
            var names = Set<Data>()
            guard decoded.entries.allSatisfy({ row in
                row.parent.utf8.elementsEqual(directory.utf8) && Self.validEntryName(row.name)
                    && Self.validObjectID(row.object) && names.insert(Data(row.name.utf8)).inserted
                    && (row.type == .directory ? row.size == nil : row.size.map({ $0 >= 0 }) == true)
            }) else { throw SeafileFailure.changed }
            return decoded.entries.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
        }

        try await checkRemoval()
        let parent = String(root[...slash])
        let identified = try await entries(at: parent, maximum: 1_024).first { $0.name.utf8.elementsEqual(name.utf8) }
        guard let identified, identified.type == .directory else { throw SeafileFailure.changed }
        var nodes: [DownloadTreeManifest.Node] = []
        var folders: [SeafileTrashFolderSnapshot.Entry] = [], files: [SeafileTrashFolderSnapshot.Entry] = []
        var available = Int64(CloudDownloadProducer.maximumBufferedBytes)

        func walk(_ path: String, object: String, relative: [Data]) async throws {
            guard relative.count <= producer.maximumDepth, folders.count <= producer.maximumFolders else {
                throw SeafileFailure.folderDownloadUnavailable
            }
            let rows = try await entries(at: path + "/", maximum: producer.maximumFiles + producer.maximumFolders)
            guard relative.count < producer.maximumDepth || rows.isEmpty else { throw SeafileFailure.folderDownloadUnavailable }
            folders.append(.init(path: Data(path.utf8), object: object, bytes: nil))
            nodes.append(.init(components: relative, size: nil))
            for row in rows {
                let name = Data(row.name.utf8)
                guard DownloadTreeManifest.localName(name) != nil else { throw SeafileFailure.folderDownloadUnavailable }
                let child = path + "/" + row.name, components = relative + [name]
                if row.type == .directory {
                    try await walk(child, object: row.object, relative: components)
                } else {
                    guard files.count < producer.maximumFiles, child.utf8.count <= 4_096,
                          let length = row.size, (0...available).contains(length) else { throw SeafileFailure.folderDownloadUnavailable }
                    available -= length
                    files.append(.init(path: Data(child.utf8), object: row.object, bytes: length))
                    nodes.append(.init(components: components, size: UInt64(length)))
                }
            }
        }
        try await walk(root, object: identified.object, relative: [])
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw SeafileFailure.folderDownloadUnavailable }
        try await checkRemoval()
        return .init(manifest: manifest, folders: folders, files: files)
    }

    func uploadAccount() throws -> Data {
        let address = try server.savedAddress()
        return Data(SHA256.hash(data: Data("Traverse Seafile Upload v1\n\(address)\n\(account)".utf8)))
    }

    func requireCurrentAccount() async throws {
        let response = try await Self.get(["api2", "account", "info"], on: server, token: token, send: send, limit: 32 << 10)
        guard let current = try? JSONDecoder().decode(Account.self, from: response.body), current.email.utf8.elementsEqual(account.utf8)
        else { throw SeafileFailure.changed }
    }

    func requireVacantLibraryName(_ name: String, in folder: SeafileLocation) async throws -> SeafilePage {
        guard allowsLibraryCreation, folder.isRoot else { throw SeafileFailure.uploadUnavailable }
        try await requireCurrentAccount()
        let observed = try await list(folder)
        guard !observed.isIncomplete else { throw SeafileFailure.changed }
        guard !observed.items.contains(where: { SeafileUploadRoot.namesMatch($0.name, name) }) else { throw SeafileFailure.nameInUse }
        return observed
    }

    func libraryCreationRequest(_ intent: SeafileLibraryIntent) throws -> URLRequest {
        guard allowsLibraryCreation, intent.rename == nil, try uploadAccount() == intent.account else { throw SeafileFailure.changed }
        try intent.validate()
        // On supported Seahub versions this suppresses generating an unused sync token.
        var request = URLRequest(url: try server.endpoint(["api2", "repos"], query: [.init(name: "from", value: "web")]))
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONEncoder().encode(["name": intent.name])
        return request
    }

    func submitLibraryCreation(_ request: URLRequest, exactName: String) async throws -> String {
        struct CreationReply: Decodable {
            let repo_id: String
            let repo_name: String
            let repo_size: Int64
            let email: String
            let permission: String
            let encrypted: String
        }
        let limit = 32 << 10
        try Task.checkCancellation()
        let response = try await send(request, limit)
        guard response.status == 200 || response.status == 201 else { throw SeafileFailure.status(response.status) }
        guard response.body.count <= limit, let reply = try? JSONDecoder().decode(CreationReply.self, from: response.body),
              UUID(uuidString: reply.repo_id)?.uuidString.lowercased() == reply.repo_id,
              reply.repo_name.utf8.elementsEqual(exactName.utf8), reply.email.utf8.elementsEqual(account.utf8),
              reply.repo_size == 0, reply.permission == "rw", reply.encrypted.isEmpty else { throw SeafileFailure.changed }
        return reply.repo_id
    }

    func checkLibraryCreation(_ intent: SeafileLibraryIntent, matching expectedID: String?) async throws -> SeafileLibraryCreationState {
        guard intent.rename == nil, try uploadAccount() == intent.account else { throw SeafileFailure.changed }
        try await requireCurrentAccount()
        let catalog = try await list(.init(connectionID: connectionID))
        guard !catalog.isIncomplete else { return .cannotIdentifyLibrary }
        let matches = catalog.items.filter { SeafileUploadRoot.namesMatch($0.name, intent.name) }
        if matches.isEmpty { return .nameVacant }
        guard matches.count == 1, let item = matches.first, item.name.utf8.elementsEqual(intent.name.utf8),
              let folder = item.folder, let library = folder.library, expectedID.map({ $0 == library.id }) != false
        else { return .cannotIdentifyLibrary }
        let contents = try await list(folder)
        try await requireCurrentAccount()
        guard contents.items.isEmpty, !contents.isIncomplete else { return .cannotIdentifyLibrary }
        if expectedID != nil, !contents.canCreateNewItem { return .cannotIdentifyLibrary }
        return .matchingEmptyLibrary
    }

    func observeLibraryRename(_ library: SeafileLocation.Library, to name: String, in folder: SeafileLocation) async throws
        -> SeafileLibraryIntent.Rename {
        guard allowsLibraryRename, folder.isRoot else { throw SeafileFailure.libraryRenameUnavailable }
        try await requireCurrentAccount()
        let catalog = try await list(folder)
        guard !catalog.isIncomplete, catalog.items.contains(where: {
            $0.folder?.library == library && $0.name.utf8.elementsEqual(library.name.utf8) && $0.libraryAllowsChanges
        }) else { throw SeafileFailure.changed }
        guard !catalog.items.contains(where: { SeafileUploadRoot.namesMatch($0.name, name) }) else { throw SeafileFailure.nameInUse }
        let details = try await libraryDetails(library)
        guard details.permission == "rw" else { throw SeafileFailure.changed }
        return .init(libraryID: details.id, originalName: details.name, root: details.root, head: details.headCommitID)
    }

    private func libraryDetails(_ library: SeafileLocation.Library) async throws -> LibraryDetails {
        let reply = try await Self.get(["api2", "repos", library.id], on: server, token: token, send: send, limit: 32 << 10)
        guard let details = try? JSONDecoder().decode(LibraryDetails.self, from: reply.body), details.id == library.id,
              details.name.utf8.elementsEqual(library.name.utf8), details.type == "repo", details.owner == "self",
              !details.encrypted, ["r", "rw"].contains(details.permission), Self.validObjectID(details.root),
              Self.validObjectID(details.headCommitID)
        else { throw SeafileFailure.changed }
        return details
    }

    func libraryProperties(_ library: SeafileLocation.Library) async throws -> SeafileLibraryProperties {
        try await requireCurrentAccount()
        let details = try await libraryDetails(library)
        try await requireCurrentAccount()
        return .init(byteCount: details.size.flatMap { $0 >= 0 ? $0 : nil },
            fileCount: details.fileCount.flatMap { $0 >= 0 ? $0 : nil }, modifiedAt: details.mtime.flatMap(Self.date),
            serverAllowsChanges: details.permission == "rw")
    }

    func libraryHistory(_ library: SeafileLocation.Library) async throws -> SeafileLibraryHistory {
        try await requireCurrentAccount()
        let before = try await libraryDetails(library)
        let reply = try await Self.get(["api", "v2.1", "repos", library.id, "history"], on: server,
            query: [.init(name: "page", value: "1"), .init(name: "per_page", value: String(SeafileLibraryHistory.pageSize))],
            token: token, send: send, limit: 128 << 10)
        let history = try SeafileLibraryHistory.read(reply.body, libraryName: library.name, validID: Self.validObjectID)
        let after = try await libraryDetails(library)
        guard before.root == after.root, before.headCommitID == after.headCommitID, before.permission == after.permission
        else { throw SeafileFailure.changed }
        try await requireCurrentAccount()
        return history
    }

    func libraryRenameRequest(_ intent: SeafileLibraryIntent) throws -> URLRequest {
        guard allowsLibraryRename, let rename = intent.rename, try uploadAccount() == intent.account,
              let body = NativeOAuthPKCE.formBody([.init(name: "repo_name", value: intent.name)]) else { throw SeafileFailure.changed }
        try intent.validate()
        var request = URLRequest(url: try server.endpoint(["api2", "repos", rename.libraryID], query: [.init(name: "op", value: "rename")]))
        request.httpMethod = "POST"
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = body
        return request
    }

    func submitLibraryRename(_ request: URLRequest) async throws {
        let limit = 4 << 10
        try Task.checkCancellation()
        let response = try await send(request, limit)
        guard response.status == 200 else { throw SeafileFailure.status(response.status) }
        guard response.body.count <= limit, (try? JSONDecoder().decode(String.self, from: response.body)) == "success"
        else { throw SeafileFailure.unexpectedReply }
    }

    func checkLibraryRename(_ intent: SeafileLibraryIntent) async throws -> SeafileLibraryRenameState {
        guard let before = intent.rename, try uploadAccount() == intent.account else { throw SeafileFailure.changed }
        try await requireCurrentAccount()
        let catalog = try await list(.init(connectionID: connectionID))
        guard !catalog.isIncomplete, let item = catalog.items.first(where: { $0.folder?.library?.id == before.libraryID }),
              let library = item.folder?.library, item.libraryAllowsChanges else { return .cannotIdentifyLibrary }
        let newName = item.name.utf8.elementsEqual(intent.name.utf8)
        let oldName = item.name.utf8.elementsEqual(before.originalName.utf8)
        guard oldName || newName,
              catalog.items.filter({ SeafileUploadRoot.namesMatch($0.name, item.name) }).count == 1
        else { return .cannotIdentifyLibrary }
        let current = try await libraryDetails(library)
        try await requireCurrentAccount()
        guard current.permission == "rw" else { throw SeafileFailure.changed }
        guard current.root == before.root else { return .cannotIdentifyLibrary }
        if newName && current.headCommitID != before.head { return .newNameVisible }
        if oldName && current.headCommitID == before.head { return .originalNameVisible }
        return .cannotIdentifyLibrary
    }

    func checkUploadRoot(_ folder: SeafileLocation, version: String) async throws -> SeafilePage {
        let observed = try await currentUploadFolder(folder)
        guard observed.canUploadNewFile, observed.folder == folder, observed.directoryVersion == version else { throw SeafileFailure.changed }
        return observed
    }

    func currentUploadFolder(_ folder: SeafileLocation) async throws -> SeafilePage {
        if folder.directories.isEmpty { return try await list(folder) }
        guard folder.connectionID == connectionID, folder.nameSearch == nil, let library = folder.library else { throw SeafileFailure.changed }
        return try await resolveFolder(library: library, directories: folder.directories.map(\.name))
    }

    func newItemRequest(for intent: SeafileUploadIntent, in folder: SeafileLocation) throws -> URLRequest {
        guard allowsNewItems, intent.matchesFolder(folder, connectionID: connectionID), let kind = intent.newItem,
              try uploadAccount() == intent.account else { throw SeafileFailure.changed }
        try intent.validate()
        let address = try server.endpoint(["api2", "repos", intent.libraryID, kind.endpoint],
            query: [.init(name: "p", value: intent.itemPath)])
        var fields: [URLQueryItem] = [.init(name: "operation", value: kind.operation)]
        if kind == .folder { fields.append(.init(name: "create_parents", value: "false")) }
        guard let body = NativeOAuthPKCE.formBody(fields) else { throw SeafileFailure.changed }
        var request = URLRequest(url: address)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    func submitNewItem(_ request: URLRequest, for intent: SeafileUploadIntent, addingTo baseline: SeafileUploadRoot,
                       in folder: SeafileLocation) async throws -> SeafileItem {
        try Task.checkCancellation()
        let reply = try await send(request, 4 << 10)
        guard reply.status == 201, reply.body.count <= 4 << 10,
              (try? JSONDecoder().decode(String.self, from: reply.body)) == "success",
              let kind = intent.newItem, let location = reply.headers["Location"],
              let requested = request.url, Self.matchesCreatedLocation(location, requested: requested, intent: intent, kind: kind)
        else { throw SeafileFailure.changed }
        let listed = try await currentUploadFolder(folder)
        guard let item = try await emptyItem(kind, named: intent.name, in: listed) else { throw SeafileFailure.changed }
        let after = try await currentUploadFolder(folder)
        guard after.folder == listed.folder, after.directoryVersion == listed.directoryVersion else { throw SeafileFailure.changed }
        _ = try baseline.checkAdding(item, in: after)
        return item
    }

    private static func matchesCreatedLocation(_ location: String, requested: URL, intent: SeafileUploadIntent,
                                               kind: SeafileNewItemKind) -> Bool {
        guard (1...8_192).contains(location.utf8.count),
              let observed = URLComponents(string: location, encodingInvalidCharacters: false),
              let expected = URLComponents(url: requested, resolvingAgainstBaseURL: false),
              observed.scheme?.lowercased() == "https", observed.host?.lowercased() == expected.host?.lowercased(),
              (observed.port ?? 443) == (expected.port ?? 443), observed.user == nil, observed.password == nil,
              observed.fragment == nil, observed.percentEncodedPath == expected.percentEncodedPath,
              let query = observed.queryItems, query.count == 1, query[0].name == "p", let path = query[0].value
        else { return false }
        // Stock Seahub appends a slash to the root before returning mkdir's Location.
        let exact = intent.itemPath
        return path.utf8.elementsEqual(exact.utf8)
            || (kind == .folder && intent.directories.isEmpty && path.utf8.elementsEqual(("/" + exact).utf8))
    }

    private func emptyItem(_ kind: SeafileNewItemKind, named name: String, in listing: SeafilePage) async throws -> SeafileItem? {
        guard !listing.isIncomplete else { throw SeafileFailure.changed }
        let candidates = listing.items.filter { SeafileUploadRoot.namesMatch($0.name, name) }
        guard !candidates.isEmpty else { return nil }
        guard candidates.count == 1, let item = candidates.first, item.name.utf8.elementsEqual(name.utf8)
        else { throw SeafileFailure.changed }
        if kind == .folder {
            guard let child = item.folder else { throw SeafileFailure.changed }
            let contents = try await list(child)
            guard !contents.isIncomplete, contents.items.isEmpty else { throw SeafileFailure.changed }
        } else {
            guard item.storedFile?.bytes == 0, try await read(item, in: listing.folder, limit: 0).isEmpty
            else { throw SeafileFailure.changed }
        }
        return item
    }

    func uploadRequest(for intent: SeafileUploadIntent, bytes: Data, in folder: SeafileLocation) async throws -> URLRequest {
        guard allowsUploads, try uploadAccount() == intent.account, intent.matchesFolder(folder, connectionID: connectionID),
              SeafileUploadIntent.acceptsName(intent.name), intent.byteCount == bytes.count else { throw SeafileFailure.changed }
        let offer = try await Self.get(["api2", "repos", intent.libraryID, "upload-link"], on: server,
            query: [.init(name: "p", value: intent.path), .init(name: "from", value: "api"), .init(name: "replace", value: "0")],
            token: token, send: send, limit: 16 << 10)
        guard let address = try? JSONDecoder().decode(String.self, from: offer.body) else { throw SeafileFailure.unexpectedUploadLink }
        let boundary = "Traverse-" + UUID().uuidString
        guard bytes.range(of: Data(boundary.utf8)) == nil else { throw SeafileFailure.unexpectedReply }
        func field(_ name: String, _ value: String) -> Data {
            Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        var multipart = field("parent_dir", intent.path) + field("replace", "0")
        multipart.append(Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(intent.name)\"\r\n"
            + "Content-Type: application/octet-stream\r\n\r\n").utf8))
        multipart.append(bytes)
        multipart.append(Data("\r\n--\(boundary)--\r\n".utf8))
        var request = URLRequest(url: try server.uploadURL(address))
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=" + boundary, forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = multipart
        return request
    }

    func submitUpload(_ request: URLRequest, for intent: SeafileUploadIntent) async throws -> SeafileUploadAcknowledgement {
        try Task.checkCancellation()
        let response = try await send(request, 16 << 10)
        guard response.status == 200 else { throw SeafileFailure.status(response.status) }
        guard response.body.count <= 16 << 10, let answer = try? JSONDecoder().decode([UploadedFile].self, from: response.body),
              answer.count == 1, let accepted = answer.first else { throw SeafileFailure.changed }
        let result = SeafileUploadAcknowledgement(id: intent.id, account: intent.account,
            name: accepted.name, objectID: accepted.id, byteCount: accepted.size)
        try result.validate(for: intent)
        return result
    }

    func verifyUpload(_ result: SeafileUploadAcknowledgement, bytes: Data, in folder: SeafileLocation) async throws -> SeafileItem {
        let observed = try await currentUploadFolder(folder)
        guard let item = observed.items.first(where: result.matches),
              try await read(item, in: observed.folder, limit: result.byteCount) == bytes else { throw SeafileFailure.changed }
        return item
    }

    func checkUpload(_ intent: SeafileUploadIntent, acknowledgement: SeafileUploadAcknowledgement?, connectionID: UUID) async throws -> SeafileUploadState {
        guard self.connectionID == connectionID, try uploadAccount() == intent.account else { throw SeafileFailure.changed }
        if acknowledgement != nil { try await requireCurrentAccount() }
        let listing = try await resolveFolder(library: .init(id: intent.libraryID, name: intent.libraryName), directories: intent.directories)
        let folder = listing.folder
        if let acknowledgement {
            let unverified = SeafileUploadState.unverifiedAcknowledgedCopy(name: acknowledgement.name)
            guard !listing.isIncomplete, intent.matchesFolder(folder, connectionID: connectionID),
                  let item = listing.items.first(where: acknowledgement.matches) else { return unverified }
            let body = try await read(item, in: folder, limit: intent.byteCount)
            guard Data(SHA256.hash(data: body)) == intent.digest else { return unverified }
            let checked = try await currentUploadFolder(folder)
            guard checked.folder == folder, checked.directoryVersion == listing.directoryVersion, !checked.isIncomplete,
                  checked.items.contains(where: { acknowledgement.matches($0) && $0.storedFile == item.storedFile })
            else { return unverified }
            try await requireCurrentAccount()
            return .acknowledgedCopy(name: item.name)
        }
        guard !listing.isIncomplete else { return .cannotIdentifyCopy }
        if let kind = intent.newItem {
            do {
                guard let item = try await emptyItem(kind, named: intent.name, in: listing) else { return .noMatchingCopy }
                let checked = try await currentUploadFolder(folder)
                guard checked.folder == folder, checked.directoryVersion == listing.directoryVersion, !checked.isIncomplete,
                      checked.items.contains(where: { $0.name.utf8.elementsEqual(item.name.utf8)
                          && $0.folder == item.folder && $0.storedFile == item.storedFile })
                else { return .cannotIdentifyCopy }
                return .matchingCopy(name: item.name)
            } catch SeafileFailure.changed { return .cannotIdentifyCopy }
        }
        let candidates = listing.items.filter { intent.acceptsResultName($0.name) && $0.byteCount == Int64(intent.byteCount) }
        guard candidates.count <= 3, candidates.allSatisfy({ $0.storedFile != nil }) else { return .cannotIdentifyCopy }
        var matched: String?
        for file in candidates {
            let body = try await read(file, in: folder, limit: intent.byteCount)
            if Data(SHA256.hash(data: body)) == intent.digest {
                guard matched == nil else { return .cannotIdentifyCopy }
                matched = file.name
            }
        }
        return matched.map { .matchingCopy(name: $0) } ?? .noMatchingCopy
    }

    private struct FileSelection {
        let file: SeafileItem.StoredFile
        let library: SeafileLocation.Library
        let name: String
        let path: String

        var route: [String] { ["api2", "repos", library.id, "file"] }
        var pathQuery: URLQueryItem { .init(name: "p", value: path) }
    }

    private func checkedPath(for item: SeafileItem, in folder: SeafileLocation) throws -> FileSelection {
        guard folder.connectionID == connectionID, let library = folder.library,
              let file = item.storedFile, Self.validEntryName(item.name)
        else { throw SeafileFailure.unsupportedFile }
        let path = "/" + (folder.directories.map(\.name) + [item.name]).joined(separator: "/")
        guard path.utf8.count <= 4_096 else { throw SeafileFailure.responseLimit }
        return .init(file: file, library: library, name: item.name, path: path)
    }

    private func validateFile(_ selection: FileSelection) async throws {
        guard try await libraries().items.contains(where: { $0.folder?.library == selection.library }) else {
            throw SeafileFailure.changed
        }
        let metadata = try await Self.get(selection.route + ["detail"], on: server,
            query: [selection.pathQuery], token: token, send: send, limit: 64 << 10)
        guard let current = try? JSONDecoder().decode(ItemWire.self, from: metadata.body),
              current.type == "file", current.name?.utf8.elementsEqual(selection.name.utf8) == true,
              current.id == selection.file.objectID, current.size == selection.file.bytes,
              current.mtime == selection.file.modified, current.permission == "r" || current.permission == "rw"
        else { throw SeafileFailure.changed }
    }

    private struct FileHistory: Decodable {
        enum CodingKeys: String, CodingKey { case data, next = "next_start_commit" }
        let data: [SeafileRevision]
        let hasMore: Bool

        init(from decoder: any Decoder) throws {
            let wire = try decoder.container(keyedBy: CodingKeys.self)
            data = try wire.decode([SeafileRevision].self, forKey: .data)
            if let cursor = try? wire.decode(String.self, forKey: .next), SeafileClient.validObjectID(cursor) { hasMore = true }
            else if (try? wire.decode(Bool.self, forKey: .next)) == false { hasMore = false }
            else { throw SeafileFailure.unexpectedReply }
        }
    }

    func priorVersions(of item: SeafileItem, in folder: SeafileLocation)
        async throws -> (versions: [SeafilePriorVersion], isIncomplete: Bool) {
        let selection = try checkedPath(for: item, in: folder)
        try await validateFile(selection)
        let reply = try await Self.get(["api", "v2.1", "repos", selection.library.id, "file", "history"], on: server,
            query: [.init(name: "path", value: selection.path), .init(name: "limit", value: "20")],
            token: token, send: send, limit: 256 << 10)
        guard let catalog = try? JSONDecoder().decode(FileHistory.self, from: reply.body),
              catalog.data.count <= 20 else { throw SeafileFailure.unexpectedReply }
        var seen = Set<String>()
        var earlier: [SeafilePriorVersion] = []
        var incomplete = catalog.hasMore
        for (index, revision) in catalog.data.enumerated() {
            guard Self.validObjectID(revision.commit), seen.insert(revision.commit).inserted,
                  Self.validObjectID(revision.object), revision.size >= 0,
                  revision.path.utf8.elementsEqual(selection.path.utf8), let timestamp = revision.timestamp
            else { throw SeafileFailure.changed }
            if index == 0 {
                guard revision.object == selection.file.objectID, revision.size == selection.file.bytes
                else { throw SeafileFailure.changed }
            } else {
                earlier.append(.init(timestamp: timestamp, revision: revision))
            }
            if revision.renamedFrom?.isEmpty == false {
                incomplete = incomplete || index + 1 < catalog.data.count
                break
            }
        }
        try await validateFile(selection)
        return (earlier, incomplete)
    }

    func checkPriorVersion(_ version: SeafilePriorVersion, of item: SeafileItem, in folder: SeafileLocation) async throws {
        let refreshed = try await priorVersions(of: item, in: folder)
        guard refreshed.versions.contains(where: { $0.revision == version.revision }) else { throw SeafileFailure.changed }
    }

    func readPriorVersion(_ version: SeafilePriorVersion, of item: SeafileItem, in folder: SeafileLocation,
                          upTo limit: Int = SeafileSession.maximumTextBytes) async throws -> Data {
        guard (0...Int64(limit)).contains(version.byteCount) else { throw SeafileFailure.changed }
        let selection = try checkedPath(for: version, of: item, in: folder)
        return try await readHistoricalFile(in: selection.library.id, path: selection.path, name: selection.name,
            commit: version.revision.commit, object: version.revision.object, byteCount: version.byteCount)
    }

    func readHistoricalFile(in library: String, path: String, name: String, commit: String, object: String, byteCount: Int64) async throws -> Data {
        let ticket = try await historicalTicket(library: library, path: path, commit: commit)
        return try await readMedia(ticket, name: name, object: object, bytes: byteCount)
    }

    private func checkedPath(for version: SeafilePriorVersion, of item: SeafileItem, in folder: SeafileLocation) throws -> FileSelection {
        let selection = try checkedPath(for: item, in: folder)
        guard Self.validObjectID(version.revision.commit), Self.validObjectID(version.revision.object),
              version.revision.path.utf8.elementsEqual(selection.path.utf8) else { throw SeafileFailure.changed }
        return selection
    }

    private func historicalTicket(library: String, path: String, commit: String) async throws -> BoundedProviderHTTPS.Reply {
        try await Self.get(["api2", "repos", library, "file", "revision"], on: server,
            query: [.init(name: "p", value: path), .init(name: "commit_id", value: commit)],
            token: token, send: send, limit: 16 << 10)
    }

    func read(_ item: SeafileItem, in folder: SeafileLocation, limit: Int) async throws -> Data {
        let selection = try checkedPath(for: item, in: folder)
        guard (0...Int64(limit)).contains(selection.file.bytes) else { throw SeafileFailure.unsupportedFile }
        try await validateFile(selection)
        let ticket = try await downloadTicket(for: selection)
        let body = try await readMedia(ticket, name: selection.name, object: selection.file.objectID, bytes: selection.file.bytes)
        try await validateFile(selection)
        return body
    }

    func receiveFile(_ item: SeafileItem, in folder: SeafileLocation, into spool: ProviderTransferSpool, receiving receive: Stream,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?) async throws {
        let selection = try checkedPath(for: item, in: folder)
        let length = Int(selection.file.bytes)
        guard SeafileSession.stagedDownloadSizes.contains(length), await current() else { throw SeafileFailure.changed }
        try await validateFile(selection)
        guard await current() else { throw SeafileFailure.changed }
        let ticket = try await downloadTicket(for: selection)
        let request = try mediaRequest(ticket, name: selection.name, object: selection.file.objectID)
        try await streamMedia(request, length: length, into: spool, receiving: receive, confirming: current, progress: progress)
        try await validateFile(selection)
        guard await current() else { throw SeafileFailure.changed }
    }

    func receivePriorVersion(_ version: SeafilePriorVersion, of item: SeafileItem, in folder: SeafileLocation,
        into spool: ProviderTransferSpool, receiving receive: Stream, confirming current: @escaping @MainActor @Sendable () -> Bool,
        progress: (@Sendable (Int, Int) async -> Void)?) async throws {
        let selection = try checkedPath(for: version, of: item, in: folder)
        guard version.requiresDownloadStaging, await current() else { throw SeafileFailure.changed }
        try await checkPriorVersion(version, of: item, in: folder)
        guard await current() else { throw SeafileFailure.changed }
        let ticket = try await historicalTicket(library: selection.library.id, path: selection.path, commit: version.revision.commit)
        let request = try mediaRequest(ticket, name: selection.name, object: version.revision.object)
        try await streamMedia(request, length: Int(version.byteCount), into: spool, receiving: receive, confirming: current, progress: progress)
        try await checkPriorVersion(version, of: item, in: folder)
        guard await current() else { throw SeafileFailure.changed }
    }

    private func streamMedia(_ request: URLRequest, length: Int, into spool: ProviderTransferSpool, receiving receive: Stream,
        confirming current: @escaping @MainActor @Sendable () -> Bool, progress: (@Sendable (Int, Int) async -> Void)?) async throws {
        guard await current() else { throw SeafileFailure.changed }
        try await receive(request, length, { reply in
            guard reply.status == 200 else { throw SeafileFailure.status(reply.status) }
            guard reply.headers["Content-Range"] == nil,
                  reply.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) != false,
                  reply.headers["Content-Length"].map({ $0 == String(length) }) != false else { throw SeafileFailure.unexpectedReply }
        }, { chunk, offset in
            try await spool.append(chunk, offset: offset)
            let received = offset + chunk.count
            if received == length || received >> 20 != offset >> 20 {
                guard await current() else { throw SeafileFailure.changed }
                await progress?(received, length)
            }
        })
        guard await current() else { throw SeafileFailure.changed }
    }

    private func downloadTicket(for selection: FileSelection) async throws -> BoundedProviderHTTPS.Reply {
        try await Self.get(selection.route, on: server, query: [selection.pathQuery,
            .init(name: "op", value: "download"), .init(name: "reuse", value: "0")
        ], token: token, send: send, limit: 16 << 10)
    }

    func checkSelectedFile(_ item: SeafileItem, in folder: SeafileLocation) async throws {
        try await validateFile(checkedPath(for: item, in: folder))
    }

    func browserAddress(for item: SeafileItem, in folder: SeafileLocation) async throws -> URL {
        let selection = try checkedPath(for: item, in: folder)
        try await validateFile(selection)
        return try server.browserFileURL(library: selection.library.id, path: folder.directories.map(\.name) + [selection.name])
    }

    private func mediaRequest(_ ticket: BoundedProviderHTTPS.Reply, name: String, object: String) throws -> URLRequest {
        guard ticket.headers["oid"] == object, let address = try? JSONDecoder().decode(String.self, from: ticket.body)
        else { throw SeafileFailure.changed }
        var request = URLRequest(url: try server.mediaURL(address, filename: name))
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    private func readMedia(_ ticket: BoundedProviderHTTPS.Reply, name: String, object: String, bytes: Int64) async throws -> Data {
        let request = try mediaRequest(ticket, name: name, object: object)
        try Task.checkCancellation()
        let reply = try await send(request, Int(bytes))
        guard reply.status == 200 else { throw SeafileFailure.status(reply.status) }
        guard reply.body.count == bytes, reply.headers["Content-Range"] == nil,
              reply.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) ?? true else {
            throw SeafileFailure.unexpectedReply
        }
        try Task.checkCancellation()
        return reply.body
    }

    private func libraries() async throws -> (items: [SeafileItem], partial: Bool) {
        let response = try await Self.get(["api2", "repos"], on: server, query: [.init(name: "type", value: "mine")],
            token: token, send: send, limit: 2 << 20)
        guard let reply = try? JSONDecoder().decode([LibraryWire].self, from: response.body) else { throw SeafileFailure.unexpectedReply }
        guard reply.count <= 512 else { throw SeafileFailure.responseLimit }
        var items: [SeafileItem] = [], identifiers: Set<String> = []
        for row in reply {
            try Task.checkCancellation()
            guard row.type == "repo", row.owner?.utf8.elementsEqual(account.utf8) == true, row.encrypted == false,
                  row.virtual == false, let permission = row.permission, ["r", "rw"].contains(permission),
                  let id = row.id, let library = UUID(uuidString: id), id == library.uuidString.lowercased(),
                  let name = row.name, WebDAVServer.validCredential(name, limit: 512) else { continue }
            guard identifiers.insert(id).inserted else { throw SeafileFailure.unexpectedReply }
            let folder = SeafileLocation(connectionID: connectionID, library: .init(id: id, name: name))
            items.append(.init(id: UUID(), name: name, folder: folder, byteCount: nil,
                modifiedAt: row.mtime.flatMap(Self.date), storedFile: nil, libraryAllowsChanges: permission == "rw"))
        }
        return (items, items.count != reply.count)
    }

    private static func get(_ route: [String], on server: SeafileServer, query: [URLQueryItem] = [], token: String,
                            send: Transport, limit: Int) async throws -> BoundedProviderHTTPS.Reply {
        try Task.checkCancellation()
        var request = URLRequest(url: try server.endpoint(route, query: query))
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let response = try await send(request, limit)
        guard response.status == 200 else { throw SeafileFailure.status(response.status) }
        guard response.body.count <= limit else { throw SeafileFailure.responseLimit }
        try Task.checkCancellation()
        return response
    }

    private static func validEntryName(_ name: String) -> Bool { WebDAVServer.wireSegment(name) != nil }
    private static func validObjectID(_ id: String) -> Bool {
        id.utf8.count == 40 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
    private static func date(_ seconds: Int64) -> Date? {
        (0...253_402_300_799).contains(seconds) ? Date(timeIntervalSince1970: TimeInterval(seconds)) : nil
    }
}
