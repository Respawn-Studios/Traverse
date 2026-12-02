import CryptoKit
import ExplorerCore
import FileOperations
import Foundation

/// The same signed route may reopen in its original tab. The key secret and
/// session token are deliberately absent from this in-memory witness.
@_spi(ApplicationOwnership)
public struct S3ReconnectIdentity: Equatable, Sendable, CustomReflectable {
    public let target: S3BucketTarget
    public let permitsNewObjects: Bool
    private let keyHash: Data

    fileprivate init(target: S3BucketTarget, key: S3AccessKey, permitsNewObjects: Bool) {
        self.target = target
        self.permitsNewObjects = permitsNewObjects
        keyHash = Data(SHA256.hash(data: Data(key.id.utf8)))
    }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3BucketItem: Identifiable, Sendable, CustomReflectable {
    fileprivate struct SearchMatch: Sendable {
        let parent: S3BucketLocation
        let key: Data
        let tag: WebDAVETag
        let modified: Date
        let isArchived: Bool

        func matches(_ item: S3BucketItem, byteCount: Int64?) -> Bool {
            item.key.map { Data($0.utf8) } == key && item.byteCount == byteCount
                && item.tag == tag && item.modifiedAt == modified && item.isArchived == isArchived
        }
    }

    public let id: UUID
    public let name: String
    public let folder: S3BucketLocation?
    public let byteCount: Int64?
    public let modifiedAt: Date?
    fileprivate let key: String?
    fileprivate let tag: WebDAVETag?
    fileprivate let isArchived: Bool
    public fileprivate(set) var containingPath: String? = nil
    fileprivate var searchMatch: SearchMatch? = nil
    fileprivate var isAmazonObject = false
    public var canShowInFolder: Bool { searchMatch != nil }
    public var folderToOpenInNewTab: S3BucketLocation? { folder ?? searchMatch?.parent }
    public var isFolder: Bool { folder != nil }
    public var requiresDownloadStaging: Bool { canDownload && (byteCount ?? 0) > CloudDownloadProducer.maximumBufferedBytes }
    public var canDownload: Bool {
        let maximum = isAmazonObject ? S3BucketSession.maximumAmazonDownloadBytes : CloudDownloadProducer.maximumBufferedBytes
        return key != nil && !isArchived && tag?.isStrong == true
            && byteCount.map { (0...Int64(maximum)).contains($0) } == true
    }
    public var canCheckArchiveAvailability: Bool {
        isAmazonObject && isArchived && key != nil && tag?.isStrong == true && byteCount != nil
    }
    public var canReadText: Bool { canDownload && byteCount.map { $0 <= S3BucketSession.maximumTextBytes } == true }
    public var canPreviewImage: Bool { canDownload && CloudRasterSnapshot.supports(name, byteCount: byteCount) }
    public var canDuplicate: Bool {
        canDownload && byteCount.map { (1...Int64(S3UploadSource.maximumBytes)).contains($0) } == true
    }
    public var canDuplicateWithServerChecksum: Bool {
        isAmazonObject && containingPath == nil && !isArchived && key != nil && tag?.isStrong == true
            && byteCount.map { (Int64(S3UploadSource.maximumBytes) + 1...Int64(S3UploadIntent.maximumChecksumCopyBytes)).contains($0) } == true
    }
    public var canCopyWithinBucket: Bool { canDuplicate || canDuplicateWithServerChecksum }
    public var canCopyToNextcloud: Bool {
        isAmazonObject && canDownload && byteCount.map { (1...Int64(NextcloudUploadSource.maximumSingleFileBytes)).contains($0) } == true
    }
    public var nextcloudCopyRequiresStaging: Bool { canCopyToNextcloud && (byteCount ?? 0) > NextcloudUploadSource.maximumBytes }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// A checked metadata result for one displayed Amazon S3 archive object.
@_spi(ApplicationOwnership)
public struct S3ArchiveReview: Sendable, CustomReflectable {
    public enum Availability: Equatable, Sendable {
        case archived, restoring, restored(until: Date), expired, unreported

        fileprivate init(restore: String?, now: Date) {
            guard let restore else { self = .archived; return }
            if restore == #"ongoing-request="true""# { self = .restoring; return }
            let prefix = #"ongoing-request="false", expiry-date=""#
            guard restore.hasPrefix(prefix), restore.hasSuffix("\""), restore.utf8.count == prefix.utf8.count + 30 else {
                self = .unreported
                return
            }
            guard let expiry = S3HTTPDate.parse(restore.dropFirst(prefix.count).dropLast()) else {
                self = .unreported
                return
            }
            self = expiry > now ? .restored(until: expiry) : .expired
        }

        fileprivate var isAvailable: Bool {
            if case .restored(let until) = self { return until > .now }
            return false
        }
    }

    public let availability: Availability
    fileprivate let page: UUID
    fileprivate let item: UUID
    fileprivate let version: S3BucketClient.ObjectVersion
    fileprivate let storageClass: String

    public var canDownload: Bool {
        availability.isAvailable && (0...Int64(S3BucketSession.maximumAmazonDownloadBytes)).contains(version.size)
    }
    public var canRequestRestore: Bool {
        (availability == .archived || availability == .expired) && version.hasStableVersion
            && (0...Int64(S3BucketSession.maximumAmazonDownloadBytes)).contains(version.size)
    }
    public var requiresDownloadStaging: Bool { version.size > CloudDownloadProducer.maximumBufferedBytes }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    public func matches(_ selected: S3BucketItem, in expected: S3BucketPage) -> Bool {
        page == expected.id && item == selected.id
    }
}

@_spi(ApplicationOwnership)
public struct S3TextComparisonSnapshot: Sendable, CustomReflectable {
    public let contents: TextDocumentValue
    fileprivate let page: UUID
    fileprivate let item: UUID
    fileprivate let version: S3BucketClient.ObjectVersion
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3EditorDraft: Sendable, CustomReflectable {
    public let contents: TextDocumentValue
    public var name: String { item.name }
    fileprivate let item: S3BucketItem
    fileprivate let version: S3BucketClient.ObjectVersion
    fileprivate let folder: S3BucketLocation
    fileprivate let account: S3ReconnectIdentity
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3NextcloudCopySource: Sendable, CustomReflectable {
    fileprivate let session: S3BucketSession
    fileprivate let page: S3BucketPage
    fileprivate let item: S3BucketItem
    fileprivate let version: S3BucketClient.ObjectVersion
    var byteCount: Int { Int(version.size) }
    public var requiresStaging: Bool { item.nextcloudCopyRequiresStaging }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    func read() async throws -> Data { try await session.readNextcloudCopy(self) }
    func revalidate() async throws { try await session.validateNextcloudCopy(self) }
    func stage(into spool: ProviderTransferSpool, confirming current: @escaping @MainActor @Sendable () -> Bool,
               receiving progress: @escaping @Sendable (Int, Int) async -> Void) async throws -> ProviderStagedTransferBody {
        try await session.stageNextcloudCopy(self, into: spool, confirming: current, receivedBytes: progress)
    }
}

@_spi(ApplicationOwnership)
public struct S3BucketCopySource: Sendable, CustomReflectable {
    fileprivate let session: S3BucketSession
    fileprivate let page: S3BucketPage
    fileprivate let item: S3BucketItem

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum S3VersionStorageClass: String, Sendable {
    case standard = "STANDARD"
    case reducedRedundancy = "REDUCED_REDUNDANCY"
    case standardInfrequentAccess = "STANDARD_IA"
    case oneZoneInfrequentAccess = "ONEZONE_IA"
    case intelligentTiering = "INTELLIGENT_TIERING"
    case glacierInstantRetrieval = "GLACIER_IR"
    case glacierFlexibleRetrieval = "GLACIER"
    case glacierDeepArchive = "DEEP_ARCHIVE"
    case outposts = "OUTPOSTS"
    case expressOneZone = "EXPRESS_ONEZONE"

    var isGlacierArchive: Bool { self == .glacierFlexibleRetrieval || self == .glacierDeepArchive }
}

@_spi(ApplicationOwnership)
public struct S3VersionHistory: Sendable, CustomReflectable {
    public struct Entry: Identifiable, Sendable, CustomReflectable {
        public let id: UUID
        public let timestamp: Date
        public let byteCount: Int64?
        public let storageClass: S3VersionStorageClass?
        fileprivate let version: S3BucketClient.ObjectVersion?
        public var canDownload: Bool { version != nil }
        public var canCopyToNewObject: Bool { version.map { (1...Int64(S3UploadSource.maximumBytes)).contains($0.size) } == true }
        public var requiresDownloadStaging: Bool { version.map { $0.size > CloudDownloadProducer.maximumBufferedBytes } == true }
        public var canReadText: Bool { version.map { $0.size <= S3BucketSession.maximumTextBytes } == true }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let entries: [Entry]
    public let isIncomplete: Bool
    public var glacierArchiveCount: Int { entries.count { $0.storageClass?.isGlacierArchive == true } }
    fileprivate let page: UUID
    fileprivate let item: S3BucketItem
    fileprivate let current: S3BucketClient.ObjectVersion
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3DeletedObjects: Sendable, CustomReflectable {
    public struct Item: Identifiable, Sendable, CustomReflectable {
        public let id: UUID
        public let name: String
        public let deletedAt: Date
        public let previousByteCount: Int64?
        fileprivate let key: String
        fileprivate let deleteMarker: String
        fileprivate let previous: S3BucketClient.ObjectVersion?
        public var canDownloadCopy: Bool { previous != nil }
        public var canSaveNewCopy: Bool { previous.map { (1...Int64(S3UploadSource.maximumBytes)).contains($0.size) } == true }
        public var requiresDownloadStaging: Bool { previous.map { $0.size > CloudDownloadProducer.maximumBufferedBytes } == true }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let items: [Item]
    public let isIncomplete: Bool
    fileprivate let page: UUID
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3BucketPage: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let serverName: String
    public let service: S3ObjectStorageService
    public let reconnectIdentity: S3ReconnectIdentity
    public let path: [S3BucketLocation]
    public let items: [S3BucketItem]
    public let isIncomplete: Bool
    public let prefix: String
    public let canReviewUploads: Bool
    public let allowsArchiveRestoreRequests: Bool
    fileprivate let hasObjectsInPrefix: Bool
    public var canUpload: Bool { canReviewUploads && !isIncomplete }
    public func canCreate(_ item: S3EmptyItemKind) -> Bool {
        canUpload && (service == .amazon || (service == .cloudflare && item == .textFile))
    }
    public func canDuplicate(_ item: S3BucketItem) -> Bool {
        canUpload && canProvidePaneCopy(item)
    }
    public func canProvidePaneCopy(_ item: S3BucketItem) -> Bool {
        guard folder.nameSearch == nil, let listed = items.first(where: { $0.id == item.id }) else { return false }
        switch service {
        case .amazon: return listed.canCopyWithinBucket
        case .cloudflare:
            return listed.canDownload && listed.byteCount.map { (1...Int64(S3BucketSession.maximumCloudflareUploadBytes)).contains($0) } == true
        default: return false
        }
    }
    public var folder: S3BucketLocation { path[path.count - 1] }
    public var canOpenCurrentFolderInNewTab: Bool {
        folder.nameSearch == nil && !isIncomplete && (folder.isRoot || hasObjectsInPrefix)
    }
    public var canReviewDeletedObjects: Bool { service == .amazon && folder.nameSearch == nil }
    public var canCheckBucketSettings: Bool {
        service == .amazon && prefix.isEmpty && folder.nameSearch == nil && !folder.bucketName.hasSuffix("--x-s3")
    }
    public func canReadObjectTags(_ item: S3BucketItem) -> Bool {
        canCheckObjectVersionMetadata(item)
    }
    public func canCheckObjectVersionMetadata(_ item: S3BucketItem) -> Bool {
        guard service == .amazon, folder.nameSearch == nil, !folder.bucketName.hasSuffix("--x-s3"),
              let listed = items.first(where: { $0.id == item.id }), listed.key != nil,
              listed.tag?.isStrong == true, listed.byteCount != nil else { return false }
        return true
    }
    public var folderAddress: String? {
        guard folder.nameSearch == nil else { return nil }
        return storageAddress(prefix)
    }
    public func objectAddress(for item: S3BucketItem) -> String? {
        guard let listed = items.first(where: { $0.id == item.id }), !listed.isFolder,
              let key = listed.key ?? listed.searchMatch.map({ String(decoding: $0.key, as: UTF8.self) }),
              key.utf8.starts(with: prefix.utf8), key.utf8.count > prefix.utf8.count else { return nil }
        return storageAddress(key)
    }
    private func storageAddress(_ key: String) -> String {
        "s3://\(folder.bucketName)/" + S3SignatureV4.encode(key, keepingSlashes: true)
    }
    public func representsFolder(_ location: S3BucketLocation) -> Bool {
        let displayed = folder
        return displayed.nameSearch == nil && location.nameSearch == nil && displayed.bucketName == location.bucketName
            && displayed.components.map({ Data($0.utf8) }) == location.components.map({ Data($0.utf8) })
    }
    public func canDownloadFolder(_ item: S3BucketItem) -> Bool { folderDownloadTarget(item.id) != nil }

    fileprivate func folderDownloadTarget(_ id: UUID) -> S3BucketLocation? {
        guard folder.nameSearch == nil, !isIncomplete, let row = items.first(where: { $0.id == id }), let child = row.folder,
              child.connectionID == folder.connectionID, child.bucketName == folder.bucketName,
              child.components.count == folder.components.count + 1,
              child.components.dropLast().map({ Data($0.utf8) }) == folder.components.map({ Data($0.utf8) }),
              DownloadTreeManifest.localName(Data(row.name.utf8)) != nil else { return nil }
        return child
    }

    public func permitsFolderTab(_ opened: Self, for item: S3BucketItem?, selecting selection: UUID?) -> Bool {
        guard opened.folder.connectionID != folder.connectionID, opened.reconnectIdentity == reconnectIdentity else { return false }
        guard let item else {
            return canOpenCurrentFolderInNewTab && opened.canOpenCurrentFolderInNewTab && opened.representsFolder(folder)
                && selection == nil && opened.canReviewUploads == canReviewUploads
                && opened.allowsArchiveRestoreRequests == allowsArchiveRestoreRequests
        }
        guard let row = items.first(where: { $0.id == item.id }), let target = row.folderToOpenInNewTab,
              target.connectionID == folder.connectionID, opened.representsFolder(target) else { return false }
        if let match = row.searchMatch {
            return folder.nameSearch != nil && opened.canReviewUploads == reconnectIdentity.permitsNewObjects
                && opened.items.contains { $0.id == selection && match.matches($0, byteCount: row.byteCount) }
        }
        return folder.nameSearch == nil && selection == nil && opened.canReviewUploads == canReviewUploads
    }
    public func canReceiveCopy(from source: S3BucketPage) -> Bool {
        (service == .amazon || service == .cloudflare) && canUpload && source.service == service && source.folder.nameSearch == nil
            && reconnectIdentity == source.reconnectIdentity
            && reconnectIdentity.target.firstPrefix.utf8.elementsEqual(source.reconnectIdentity.target.firstPrefix.utf8)
            && !representsFolder(source.folder)
    }
    public func showsOriginal(for draft: S3EditorDraft) -> Bool { original(for: draft) != nil }
    fileprivate func original(for draft: S3EditorDraft) -> S3BucketItem? {
        guard folder == draft.folder, reconnectIdentity == draft.account, let key = draft.item.key else { return nil }
        return items.first {
            $0.canReadText && $0.key.map { $0.utf8.elementsEqual(key.utf8) } == true
                && $0.tag == draft.item.tag && $0.byteCount == draft.item.byteCount
        }
    }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3FolderDownload: Sendable, CustomReflectable {
    fileprivate let page: UUID
    fileprivate let item: UUID
    fileprivate let folder: S3BucketLocation
    fileprivate let inventory: S3DownloadTreeSnapshot
    fileprivate let versions: [S3BucketClient.ObjectVersion]
    public var name: String { folder.name }
    public var fileCount: Int { inventory.manifest.files }
    public var folderCount: Int { inventory.manifest.folders }
    public var logicalBytes: Int64 { Int64(inventory.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

fileprivate struct S3DownloadTreeSnapshot: Equatable, Sendable {
    struct Record: Equatable, Sendable {
        let key: Data
        let tag: WebDAVETag
        let bytes: Int64
        let modified: Date?
    }
    struct File: Equatable, Sendable {
        let record: Record
        let components: [Data]
        var item: S3BucketItem {
            .init(id: UUID(), name: String(decoding: components.last ?? Data(), as: UTF8.self), folder: nil,
                byteCount: record.bytes, modifiedAt: record.modified, key: String(decoding: record.key, as: UTF8.self),
                tag: record.tag, isArchived: false)
        }
    }
    let objects: [Record]
    let files: [File]
    let manifest: DownloadTreeManifest
}

@_spi(ApplicationOwnership)
public actor S3BucketSession {
    public nonisolated let allowsServerChanges: Bool
    public nonisolated let allowsCloudflareNewFiles: Bool
    public nonisolated let allowsArchiveRestores: Bool
    public static let maximumTextBytes = 64 << 10
    public static let maximumAmazonDownloadBytes = 64 << 20
    public static let maximumCloudflareUploadBytes = 4 << 20
    public static func acceptsUploadName(_ name: String) -> Bool { S3UploadIntent.acceptsName(name) }
    public static func acceptsDraftName(_ name: String, differingFrom original: String) -> Bool {
        acceptsUploadName(name) && !S3UploadIntent.namesMatch(name, original)
    }

    public static func acceptsNameSearch(_ name: String) -> Bool { filenameQuery(name) != nil }

    fileprivate static func filenameQuery(_ input: String) -> String? {
        guard input.utf8.count <= 256, !input.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || trimmed.contains("/") ? nil : trimmed
    }

    private struct Request {
        let id: UUID
        let cancel: @Sendable () -> Void
        let drain: @Sendable () async -> Void
    }

    private let send: S3BucketClient.Transport
    private let receive: S3BucketClient.Stream
    private var client: S3BucketClient?
    private var page: S3BucketPage?
    private var request: Request?
    private var generation = UUID()

    private init(client: S3BucketClient, page: S3BucketPage, allowingServerChanges: Bool, allowingCloudflareNewFiles: Bool,
        allowingArchiveRestores: Bool) {
        allowsServerChanges = allowingServerChanges
        allowsCloudflareNewFiles = allowingCloudflareNewFiles
        allowsArchiveRestores = allowingArchiveRestores
        send = client.send
        receive = client.receive
        self.client = client
        self.page = page
    }

    public init(allowingServerChanges: Bool = true, allowingCloudflareNewFiles: Bool = false, allowingArchiveRestores: Bool = false) {
        allowsServerChanges = allowingServerChanges
        allowsCloudflareNewFiles = allowingServerChanges && allowingCloudflareNewFiles
        allowsArchiveRestores = allowingServerChanges && allowingArchiveRestores
        let transport = BoundedProviderHTTPS()
        send = { request, limit, staged in
            do {
                let reading: Set<Int>
                if request.httpMethod == "HEAD" { reading = [] }
                else if request.httpMethod == "POST", let url = request.url,
                    URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "restore" }) == true {
                    reading = [200, 202]
                } else { reading = [200] }
                let connection = staged == nil ? transport : BoundedProviderHTTPS(resourceTimeout: 120)
                return try await connection.send(request, reading: reading, limit: limit,
                    headers: S3BucketClient.replyHeaders, delegate: staged)
            } catch let failure as BoundedProviderHTTPS.Failure {
                throw Self.transportFailure(failure)
            }
        }
        receive = { request, length, verify, consume in
            let streaming = BoundedProviderHTTPS(resourceTimeout: 120)
            do {
                try await streaming.receive(request, exactly: length, chunkBytes: ProviderTransferSpool.chunkBytes,
                    headers: S3BucketClient.replyHeaders, verify: verify, consume: consume)
            } catch let failure as BoundedProviderHTTPS.Failure { throw Self.transportFailure(failure) }
        }
    }

    #if DEBUG
    @_spi(Qualification)
    public init(allowingServerChanges: Bool = true, allowingCloudflareNewFiles: Bool = false,
                allowingArchiveRestores: Bool = false,
                generatedRequest: @escaping @Sendable (URLRequest, Int) async throws -> (Int, Data, [String: String])) {
        allowsServerChanges = allowingServerChanges
        allowsCloudflareNewFiles = allowingServerChanges && allowingCloudflareNewFiles
        allowsArchiveRestores = allowingServerChanges && allowingArchiveRestores
        send = { request, limit, _ in
            let (status, body, headers) = try await generatedRequest(request, limit)
            guard body.count <= limit else { throw S3Failure.responseLimit }
            return .init(status: status, headers: headers, body: body)
        }
        receive = { request, length, verify, consume in
            let (status, body, headers) = try await generatedRequest(request, length)
            try verify(.init(status: status, headers: headers))
            guard body.count == length else { throw S3Failure.changed }
            for offset in stride(from: 0, to: length, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                try await consume(body.subdata(in: offset..<min(length, offset + ProviderTransferSpool.chunkBytes)), offset)
            }
        }
    }
    #endif

    public func discoverAmazonBuckets(region text: String, using access: S3AccessKey) async throws -> S3BucketCatalog {
        guard client == nil, page == nil else { throw S3Failure.busy }
        let region = try S3BucketTarget.signingRegion(text, for: .amazon)
        let host = S3BucketTarget.amazonHost(in: region)
        var route = URLComponents()
        route.scheme = "https"
        route.host = host
        route.path = "/"
        route.queryItems = [.init(name: "bucket-region", value: region),
                            .init(name: "max-buckets", value: String(S3BucketCatalog.maximumRows))]
        guard let url = route.url else { throw S3Failure.invalidEndpoint }
        return try await run { [send] in
            let request = try S3SignatureV4.sign("GET", url: url, host: host, region: region, access: access,
                                                      headers: ["accept-encoding": "identity"], now: Date())
            let reply = try await send(request, S3BucketCatalog.maximumBytes, nil)
            guard reply.status == 200 else { throw S3Failure.status(reply.status) }
            return try S3BucketCatalog.decode(reply.body, in: region)
        }
    }

    private static func transportFailure(_ failure: BoundedProviderHTTPS.Failure) -> S3Failure {
        switch failure {
        case .invalidAddress: .invalidEndpoint
        case .unexpectedReply: .unexpectedReply
        case .responseLimit: .responseLimit
        case .unavailable: .unavailable
        }
    }

    public func connect(to target: S3BucketTarget, using access: S3AccessKey, matching expected: S3ReconnectIdentity? = nil,
                        permittingNewObjects: Bool = true,
                        permittingArchiveRestoreRequests: Bool = false)
        async throws -> S3BucketPage {
        guard client == nil else { throw S3Failure.changed }
        let permitsNewObjects = permittingNewObjects && (target.expectedBucketOwner != nil || target.allowsCloudflareNewFiles)
        guard allowsServerChanges || !permitsNewObjects,
              allowsCloudflareNewFiles || !target.allowsCloudflareNewFiles else { throw S3Failure.uploadUnavailable }
        guard !permittingArchiveRestoreRequests || permitsNewObjects && allowsArchiveRestores
                && target.service == .amazon && target.expectedBucketOwner != nil
        else { throw S3Failure.archiveRestoreUnavailable }
        let connected = S3BucketClient(target: target, access: access, permitsNewObjects: permitsNewObjects,
            allowsArchiveRestoreRequests: permittingArchiveRestoreRequests, send: send, receive: receive)
        if let expected {
            guard target == expected.target, permitsNewObjects == expected.permitsNewObjects else { throw S3Failure.changed }
            guard connected.reconnectIdentity == expected else { throw S3Failure.reconnectKeyChanged }
        }
        let first = try await run { try await connected.list(connected.root) }
        client = connected
        page = first
        return first
    }

    public func rememberReadOnlyConnection(_ page: S3BucketPage, in vault: S3SavedConnection, nickname: String?)
        async throws -> S3SavedConnection.SavedShortcut {
        guard let client, !client.permitsNewObjects else { throw S3Failure.changed }
        return try await rememberConnection(page, in: vault, nickname: nickname, addingConnection: false)
    }

    public func rememberConnection(_ page: S3BucketPage, in vault: S3SavedConnection, nickname: String?, addingConnection: Bool = true)
        async throws -> S3SavedConnection.SavedShortcut {
        guard let client, self.page?.id == page.id, page.folder.isRoot else { throw S3Failure.changed }
        return try await run(deliveringSettlement: true) {
            try await vault.remember(.init(target: client.target, key: client.access, permitsNewObjects: client.permitsNewObjects),
                                     nickname: nickname, addingConnection: addingConnection)
        }
    }

    public func connectSaved(_ shortcut: S3SavedConnection.SavedShortcut, from vault: S3SavedConnection) async throws -> S3BucketPage {
        guard client == nil, page == nil else { throw S3Failure.changed }
        let (connected, first) = try await run { [send, receive, allowsServerChanges, allowsCloudflareNewFiles] in
            let grant = try await vault.load(matching: shortcut)
            guard allowsServerChanges || !grant.permitsNewObjects,
                  allowsCloudflareNewFiles || !grant.target.allowsCloudflareNewFiles else { throw S3Failure.uploadUnavailable }
            let client = S3BucketClient(target: grant.target, access: grant.key, permitsNewObjects: grant.permitsNewObjects,
                allowsArchiveRestoreRequests: false, send: send, receive: receive)
            let listing = try await client.list(client.root)
            guard try await vault.matches(shortcut) else { throw S3Failure.savedConnectionMissing }
            return (client, listing)
        }
        client = connected
        page = first
        return first
    }

    /// Inquires on one configured bucket prefix without opening a session.
    public func testConnection(to target: S3BucketTarget, using access: S3AccessKey) async throws {
        guard client == nil, page == nil else { throw S3Failure.changed }
        guard allowsCloudflareNewFiles || !target.allowsCloudflareNewFiles else { throw S3Failure.uploadUnavailable }
        let probe = S3BucketClient(target: target, access: access, permitsNewObjects: false,
            allowsArchiveRestoreRequests: false, send: send, receive: receive)
        try await run { try await probe.checkListAccess() }
    }

    public func list(_ folder: S3BucketLocation) async throws -> S3BucketPage {
        guard let client, client.root.connectionID == folder.connectionID else { throw S3Failure.changed }
        let result = try await run {
            if let query = folder.nameSearch {
                let scope = S3BucketLocation(connectionID: folder.connectionID, bucketName: folder.bucketName,
                    service: folder.service, components: folder.components)
                return try await client.findNames(query, under: scope)
            }
            return try await client.list(folder)
        }
        page = result
        return result
    }

    public func findNames(_ query: String, in expected: S3BucketPage,
                          confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> S3BucketPage {
        guard let client, let displayed = page, displayed.id == expected.id, displayed.folder.nameSearch == nil
        else { throw S3Failure.changed }
        let results = try await run {
            guard await current() else { throw S3Failure.changed }
            let results = try await client.findNames(query, under: displayed.folder)
            guard await current() else { throw S3Failure.changed }
            return results
        }
        guard page?.id == expected.id else { throw S3Failure.changed }
        page = results
        return results
    }

    public func openContainingFolder(_ item: S3BucketItem, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> (page: S3BucketPage, selectedID: UUID) {
        guard let client, let displayed = page, displayed.id == expected.id, displayed.folder.nameSearch != nil,
              let selected = displayed.items.first(where: { $0.id == item.id }), let match = selected.searchMatch
        else { throw S3Failure.changed }
        let opened = try await run {
            guard await current() else { throw S3Failure.changed }
            let parent = try await client.list(match.parent)
            guard let exact = parent.items.first(where: { match.matches($0, byteCount: selected.byteCount) }),
                  await current() else { throw S3Failure.changed }
            return (page: parent, selectedID: exact.id)
        }
        guard page?.id == expected.id else { throw S3Failure.changed }
        page = opened.page
        return opened
    }

    public func open(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> S3BucketPage {
        guard page?.id == expected.id, let folder = page?.items.first(where: { $0.id == item.id })?.folder else {
            throw S3Failure.changed
        }
        return try await list(folder)
    }

    public func openFolderInNewTab(_ item: S3BucketItem?, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> (session: S3BucketSession, page: S3BucketPage, selectedID: UUID?) {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        let listed: S3BucketItem?, folder: S3BucketLocation
        if let item {
            guard let row = page.items.first(where: { $0.id == item.id }), let target = row.folderToOpenInNewTab,
                  (page.folder.nameSearch != nil) == (row.searchMatch != nil),
                  target.connectionID == page.folder.connectionID else { throw S3Failure.changed }
            listed = row; folder = target
        } else {
            guard page.canOpenCurrentFolderInNewTab else { throw S3Failure.changed }
            listed = nil; folder = page.folder
        }
        let branch = S3BucketClient(target: client.target, access: client.access,
            permitsNewObjects: client.permitsNewObjects, allowsArchiveRestoreRequests: client.allowsArchiveRestoreRequests,
            send: client.send, receive: client.receive)
        let location = S3BucketLocation(connectionID: branch.root.connectionID, bucketName: branch.root.bucketName,
                                        service: branch.root.service, components: folder.components)
        let (opened, selectedID): (S3BucketPage, UUID?) = try await run {
            guard await current() else { throw S3Failure.changed }
            let listing = try await branch.list(location)
            guard (listed == nil ? listing.canOpenCurrentFolderInNewTab : listing.hasObjectsInPrefix),
                  await current() else { throw S3Failure.changed }
            guard let listed, let match = listed.searchMatch else { return (listing, nil) }
            guard let exact = listing.items.first(where: { match.matches($0, byteCount: listed.byteCount) })
            else { throw S3Failure.changed }
            return (listing, exact.id)
        }
        try Task.checkCancellation()
        guard self.page?.id == page.id, page.permitsFolderTab(opened, for: item, selecting: selectedID) else { throw S3Failure.changed }
        return (.init(client: branch, page: opened, allowingServerChanges: allowsServerChanges,
            allowingCloudflareNewFiles: allowsCloudflareNewFiles, allowingArchiveRestores: allowsArchiveRestores), opened, selectedID)
    }

    public func readText(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> TextDocumentValue {
        let (client, selected) = try checkedObject(item, in: expected)
        let bytes = try await run { try await client.read(selected, within: Self.maximumTextBytes) }
        _ = try checkedObject(item, in: expected)
        do { return try TextDocumentValue.original(bytes) }
        catch { throw S3Failure.unsupportedText }
    }

    public func readTextForComparison(_ item: S3BucketItem, in expected: S3BucketPage,
                                      matching previous: S3TextComparisonSnapshot? = nil) async throws -> S3TextComparisonSnapshot {
        let (client, selected) = try checkedObject(item, in: expected)
        if let previous {
            guard previous.page == expected.id, previous.item == selected.id else { throw S3Failure.changed }
        }
        let (bytes, version) = try await run {
            try await client.readWithVersion(selected, within: Self.maximumTextBytes, requiring: previous?.version)
        }
        _ = try checkedObject(item, in: expected)
        do { return try .init(contents: TextDocumentValue.original(bytes), page: expected.id, item: selected.id, version: version) }
        catch { throw S3Failure.unsupportedText }
    }

    public func validateTextComparison(_ snapshot: S3TextComparisonSnapshot, item: S3BucketItem, in expected: S3BucketPage) async throws {
        let (client, selected) = try checkedObject(item, in: expected)
        guard snapshot.page == expected.id, snapshot.item == selected.id else { throw S3Failure.changed }
        try await run {
            guard try await client.observeVersion(selected, within: Self.maximumTextBytes).version == snapshot.version
            else { throw S3Failure.changed }
        }
        _ = try checkedObject(item, in: expected)
    }

    public func readEditorDraft(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> S3EditorDraft {
        let snapshot = try await readTextForComparison(item, in: expected)
        let (_, selected) = try checkedObject(item, in: expected)
        return .init(contents: snapshot.contents, item: selected, version: snapshot.version,
            folder: expected.folder, account: expected.reconnectIdentity)
    }

    public func readDraftOriginal(_ original: S3EditorDraft, in expected: S3BucketPage) async throws -> TextDocumentValue {
        let (client, selected) = try checkedDraft(original, in: expected)
        let bytes = try await run {
            try await client.readWithVersion(selected, within: Self.maximumTextBytes, requiring: original.version).bytes
        }
        _ = try checkedDraft(original, in: expected)
        guard bytes == original.contents.encoded else { throw S3Failure.changed }
        return original.contents
    }

    public func versionHistory(for item: S3BucketItem, in expected: S3BucketPage) async throws -> S3VersionHistory {
        let (client, selected) = try checkedObject(item, in: expected)
        let result = try await run { try await client.versionHistory(for: selected, page: expected.id) }
        _ = try checkedObject(item, in: expected)
        return result
    }

    public func deletedObjects(in expected: S3BucketPage) async throws -> S3DeletedObjects {
        let (client, page) = try checkedDeletedObjectsPage(expected)
        let result = try await run { try await client.deletedObjects(prefix: page.prefix, page: page.id) }
        _ = try checkedDeletedObjectsPage(expected)
        return result
    }

    public func bucketVersioning(in expected: S3BucketPage) async throws -> S3BucketVersioning {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canCheckBucketSettings, client.target.root.isEmpty else { throw S3Failure.bucketVersioningUnavailable }
        let result = try await run { try await client.bucketVersioning() }
        guard self.page?.id == expected.id else { throw S3Failure.changed }
        return result
    }

    public func bucketPublicAccess(in expected: S3BucketPage) async throws -> S3BucketPublicAccess {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canCheckBucketSettings, client.target.root.isEmpty else { throw S3Failure.bucketPublicAccessUnavailable }
        let result = try await run { try await client.bucketPublicAccess() }
        guard self.page?.id == expected.id else { throw S3Failure.changed }
        return result
    }

    public func bucketEncryption(in expected: S3BucketPage) async throws -> S3BucketEncryption {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canCheckBucketSettings, client.target.root.isEmpty else { throw S3Failure.bucketEncryptionUnavailable }
        let result = try await run { try await client.bucketEncryption() }
        guard self.page?.id == expected.id else { throw S3Failure.changed }
        return result
    }

    public func bucketLifecycle(in expected: S3BucketPage) async throws -> S3BucketLifecycle {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canCheckBucketSettings, client.target.root.isEmpty else { throw S3Failure.bucketLifecycleUnavailable }
        let result = try await run { try await client.bucketLifecycle() }
        guard self.page?.id == expected.id else { throw S3Failure.changed }
        return result
    }

    public func bucketObjectLock(in expected: S3BucketPage) async throws -> S3BucketObjectLock {
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canCheckBucketSettings, client.target.root.isEmpty else { throw S3Failure.bucketObjectLockUnavailable }
        let result = try await run { try await client.bucketObjectLock() }
        guard self.page?.id == expected.id else { throw S3Failure.changed }
        return result
    }

    public func objectTags(for item: S3BucketItem, in expected: S3BucketPage,
                           confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> S3ObjectTags {
        let (client, selected) = try displayedObject(item, in: expected)
        guard page?.canReadObjectTags(selected) == true else { throw S3Failure.objectTagsRequireVersion }
        let report = try await run { try await client.objectTags(for: selected, confirming: current) }
        _ = try displayedObject(item, in: expected)
        return report
    }

    public func objectLockStatus(for item: S3BucketItem, in expected: S3BucketPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> S3ObjectLockStatus {
        let (client, selected) = try displayedObject(item, in: expected)
        guard page?.canCheckObjectVersionMetadata(selected) == true else { throw S3Failure.objectLockRequiresVersion }
        let result = try await run { try await client.objectLockStatus(for: selected, confirming: current) }
        _ = try displayedObject(item, in: expected)
        return result
    }

    public func readTextVersion(_ id: UUID, from history: S3VersionHistory,
                                in expected: S3BucketPage) async throws -> TextDocumentValue {
        let (client, version) = try checkedVersion(id, from: history, in: expected)
        let bytes = try await run { try await client.readEarlier(version, from: history, within: Self.maximumTextBytes) }
        _ = try checkedVersion(id, from: history, in: expected)
        return try Self.versionText(bytes)
    }

    public func compareTextVersion(_ id: UUID, from history: S3VersionHistory,
                                   in expected: S3BucketPage) async throws -> TextComparisonDocuments {
        let (client, version) = try checkedVersion(id, from: history, in: expected)
        let pair = try await run {
            let current = try await client.readWithVersion(history.item, within: Self.maximumTextBytes, requiring: history.current)
            let saved = try await client.readEarlier(version, from: history, within: Self.maximumTextBytes)
            return try TextComparisonDocuments(left: Self.versionText(saved), right: Self.versionText(current.bytes))
        }
        _ = try checkedVersion(id, from: history, in: expected)
        return pair
    }

    private static func versionText(_ bytes: Data) throws -> TextDocumentValue {
        do { return try TextDocumentValue.original(bytes) }
        catch { throw S3Failure.unsupportedText }
    }

    public func readImage(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> CloudRasterSnapshot {
        let (client, selected) = try checkedObject(item, in: expected)
        guard selected.canPreviewImage else { throw ArchiveImagePreviewFailure.invalidImage }
        let snapshot = try await run {
            let bytes = try await client.read(selected, within: CloudRasterSnapshot.maximumBytes)
            return try await CloudRasterSnapshot.decode(bytes, named: selected.name)
        }
        _ = try checkedObject(item, in: expected)
        return snapshot
    }

    public func nextcloudCopySource(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> S3NextcloudCopySource {
        let (client, selected) = try checkedObject(item, in: expected)
        guard selected.canCopyToNextcloud, client.target.service == .amazon else { throw S3Failure.unsupportedObject }
        let version = try await run {
            try await client.observeVersion(selected, within: NextcloudUploadSource.maximumSingleFileBytes).version
        }
        _ = try checkedObject(item, in: expected)
        return .init(session: self, page: expected, item: selected, version: version)
    }

    fileprivate func readNextcloudCopy(_ source: S3NextcloudCopySource) async throws -> Data {
        let (client, item) = try checkedObject(source.item, in: source.page)
        let result = try await run {
            try await client.readWithVersion(item, within: NextcloudUploadSource.maximumBytes, requiring: source.version)
        }
        _ = try checkedObject(item, in: source.page)
        return result.bytes
    }

    fileprivate func validateNextcloudCopy(_ source: S3NextcloudCopySource) async throws {
        let (client, item) = try checkedObject(source.item, in: source.page)
        try await run {
            guard try await client.observeVersion(item, within: source.byteCount).version == source.version
            else { throw S3Failure.changed }
        }
        _ = try checkedObject(item, in: source.page)
    }

    fileprivate func stageNextcloudCopy(_ source: S3NextcloudCopySource, into spool: ProviderTransferSpool,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        receivedBytes: @escaping @Sendable (Int, Int) async -> Void) async throws -> ProviderStagedTransferBody {
        let (client, item) = try checkedObject(source.item, in: source.page)
        guard source.requiresStaging else { throw S3Failure.changed }
        let staged = try await run {
            try await client.receiveCurrent(item, into: spool, requiring: source.version,
                confirming: current, receivedBytes: receivedBytes)
            return try await spool.seal(expectedSHA256: nil)
        }
        _ = try checkedObject(item, in: source.page)
        return staged
    }

    public func inspectFolderDownload(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> S3FolderDownload {
        let (client, folder) = try checkedFolderDownload(item.id, in: expected)
        let (snapshot, versions) = try await run {
            let deadline = ContinuousClock.now + .seconds(45)
            let snapshot = try await client.captureDownloadTree(folder, deadline: deadline)
            var versions: [S3BucketClient.ObjectVersion] = []
            for file in snapshot.files {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw S3Failure.unavailable }
                let observed = try await client.observeVersion(file.item, within: CloudDownloadProducer.maximumBufferedBytes)
                versions.append(observed.version)
            }
            guard try await client.captureDownloadTree(folder, deadline: deadline) == snapshot else { throw S3Failure.changed }
            return (snapshot, versions)
        }
        _ = try checkedFolderDownload(item.id, in: expected)
        return .init(page: expected.id, item: item.id, folder: folder, inventory: snapshot, versions: versions)
    }

    public func prepareFolderDownload(_ download: S3FolderDownload, in expected: S3BucketPage, to destination: URL,
        using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedDirectoryPlan {
        let (client, folder) = try checkedFolderDownload(download.item, in: expected)
        guard expected.id == download.page, folder == download.folder, destination.isFileURL else { throw S3Failure.changed }
        let name = destination.lastPathComponent
        let (target, producer) = try await run {
            guard await current() else { throw S3Failure.changed }
            let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(),
                chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalFolderDownload(target, name: name,
                longestPathBytes: download.inventory.manifest.longestPathBytes, observing: directorySelection)
            let deadline = ContinuousClock.now + .seconds(45)
            func validateFolder() async throws {
                guard await current(), try await client.captureDownloadTree(folder, deadline: deadline) == download.inventory
                else { throw S3Failure.changed }
            }
            try await validateFolder()
            var members: [CloudDownloadProducer] = []
            for (file, version) in zip(download.inventory.files, download.versions) {
                guard await current() else { throw S3Failure.changed }
                guard ContinuousClock.now < deadline else { throw S3Failure.unavailable }
                let verified = try await client.readWithVersion(file.item, within: CloudDownloadProducer.maximumBufferedBytes,
                    requiring: version)
                members.append(.init(body: verified.bytes, access: access))
                await progress?(members.count)
            }
            try await validateFolder()
            return (target, CloudFolderDownloadProducer(manifest: download.inventory.manifest, contents: members, access: access))
        }
        _ = try checkedFolderDownload(download.item, in: expected)
        let plan = try await operations.prepareLocalFolderDownload(target, name: name) { check in
            try check()
            return producer
        }
        do {
            guard await current() else { throw S3Failure.changed }
            _ = try checkedFolderDownload(download.item, in: expected)
            return plan
        } catch {
            await operations.discardUnusedReceivedDirectory(plan)
            throw error
        }
    }

    private func checkedFolderDownload(_ id: UUID, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketLocation) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id, page.folder.connectionID == client.root.connectionID,
              let folder = page.folderDownloadTarget(id) else { throw S3Failure.changed }
        return (client, folder)
    }

    public func prepareDownload(_ item: S3BucketItem, in expected: S3BucketPage, to destination: URL,
                                using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                retaining access: any Sendable, observing directorySelection: FileOperationSelection? = nil,
                                stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        let (client, selected) = try checkedObject(item, in: expected)
        return try await prepareObjectDownload(selected, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, observing: directorySelection, confirming: current) {
                if selected.requiresDownloadStaging, let size = selected.byteCount {
                    return try await Self.stageDownload(size: Int(size), in: stateDirectory, retaining: access) { spool in
                        try await client.receiveCurrent(selected, into: spool, confirming: current, receivedBytes: receivedBytes)
                    }
                }
                return .init(body: try await client.read(selected, within: CloudDownloadProducer.maximumBufferedBytes), access: access)
            }
    }

    public func checkArchiveAvailability(_ item: S3BucketItem, in expected: S3BucketPage) async throws -> S3ArchiveReview {
        let (client, selected) = try checkedArchive(item, in: expected)
        let result = try await run { try await client.observeArchive(selected, on: expected.id) }
        _ = try checkedArchive(item, in: expected)
        return result
    }

    /// One Standard retrieval request for a single immutable, reviewed S3 version.
    public func requestArchiveRestore(_ review: S3ArchiveReview, for item: S3BucketItem, in expected: S3BucketPage,
        history: S3ArchiveRestoreHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> S3ArchiveRestoreOutcome {
        let (client, page, account) = try checkedArchiveRestorePage(expected)
        let (_, selected) = try checkedArchive(item, in: expected)
        guard client.allowsArchiveRestoreRequests, page.canUpload, review.matches(selected, in: page), review.canRequestRestore,
              let version = review.version.version else { throw S3Failure.archiveRestoreUnavailable }
        let intent = S3ArchiveRestoreIntent(formatVersion: 1, id: UUID(), account: account,
            parentComponents: (client.target.root + page.folder.components).map { Data($0.utf8) }, objectName: Data(selected.name.utf8),
            objectVersion: version, etag: review.version.tag.value, size: review.version.size, storageClass: review.storageClass)
        let key = try client.archiveKey(intent)
        guard selected.key?.utf8.elementsEqual(key.utf8) == true else { throw S3Failure.changed }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw S3Failure.changed }
            try await client.requireRestorableArchive(selected, matching: review)
            guard await current() else { throw S3Failure.changed }
            let record = try await history.add(intent)
            defer { withExtendedLifetime(record) {} }
            var submitted = false
            do {
                try await client.requireRestorableArchive(selected, matching: review)
                guard await current() else { throw S3Failure.changed }
                let request = try client.archiveRestoreRequest(intent, at: key)
                try Task.checkCancellation()
                submitted = true
                return try await client.submitArchiveRestore(request)
            } catch {
                if submitted { return .needsReview }
                let retired = await Task.detached(priority: .utility) {
                    do { try await history.retire(record); return true }
                    catch { return false }
                }.value
                if !retired { return .notSubmittedWithLocalRecord }
                throw error
            }
        }
    }

    public func pendingArchiveRestores(in expected: S3BucketPage, history: S3ArchiveRestoreHistory) async throws -> [S3ArchiveRestoreRecord] {
        let (client, page, account) = try checkedArchiveRestorePage(expected)
        let records = try await history.pending(account: account)
        _ = try checkedArchiveRestorePage(expected)
        return records.filter { $0.intent.isVisible(under: client.target.root + page.folder.components) }
    }

    public func checkArchiveRestore(_ record: S3ArchiveRestoreRecord, in expected: S3BucketPage, history: S3ArchiveRestoreHistory)
        async throws -> S3ArchiveReview.Availability {
        let (client, page, account) = try checkedArchiveRestorePage(expected)
        guard record.intent.account == account, record.intent.isVisible(under: client.target.root + page.folder.components)
        else { throw S3Failure.changed }
        return try await run {
            let held = try await history.reserve(record)
            defer { withExtendedLifetime(held) {} }
            return try await client.checkArchiveRestore(held.intent)
        }
    }

    public func clearArchiveRestore(_ record: S3ArchiveRestoreRecord, in expected: S3BucketPage, history: S3ArchiveRestoreHistory)
        async throws {
        let (client, page, account) = try checkedArchiveRestorePage(expected)
        guard record.intent.account == account, record.intent.isVisible(under: client.target.root + page.folder.components)
        else { throw S3Failure.changed }
        try await run {
            let held = try await history.reserve(record)
            try Task.checkCancellation()
            try await history.retire(held)
        }
    }

    public func prepareRestoredArchiveDownload(_ review: S3ArchiveReview, for item: S3BucketItem, in expected: S3BucketPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard review.matches(item, in: expected), review.canDownload else { throw S3Failure.archiveDownloadUnavailable }
        let (client, selected) = try checkedArchive(item, in: expected)
        return try await prepareObjectDownload(selected, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, observing: nil, readingRestoredArchive: true, confirming: current) {
                if review.requiresDownloadStaging {
                    return try await Self.stageDownload(size: Int(review.version.size), in: stateDirectory, retaining: access) { spool in
                        let key = try await client.checkedRestoredArchive(selected, matching: review)
                        try await client.receiveObject(key, version: review.version, into: spool, confirming: current, receivedBytes: receivedBytes)
                    }
                }
                let key = try await client.checkedRestoredArchive(selected, matching: review)
                guard await current() else { throw S3Failure.changed }
                return .init(body: try await client.readCheckedBytes(at: key, version: review.version), access: access)
            }
    }

    public func prepareVersionDownload(_ id: UUID, from history: S3VersionHistory, in expected: S3BucketPage,
                                       to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                       retaining access: any Sendable,
                                       stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                       confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        let (client, version) = try checkedVersion(id, from: history, in: expected)
        return try await prepareObjectDownload(history.item, in: expected, to: destination, using: operations,
            chosenCloudRoots: chosenCloudRoots, observing: nil, confirming: current) {
                if version.size > CloudDownloadProducer.maximumBufferedBytes {
                    return try await Self.stageDownload(size: Int(version.size), in: stateDirectory, retaining: access) { spool in
                        try await client.receiveEarlier(version, from: history, into: spool, confirming: current, receivedBytes: receivedBytes)
                    }
                }
                return .init(body: try await client.readEarlier(version, from: history, within: CloudDownloadProducer.maximumBufferedBytes),
                    access: access)
            }
    }

    private func prepareObjectDownload(_ item: S3BucketItem, in expected: S3BucketPage, to destination: URL,
                                       using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
                                       observing directorySelection: FileOperationSelection?,
                                       readingRestoredArchive: Bool = false,
                                       confirming current: @escaping @MainActor @Sendable () -> Bool,
                                       loading read: @escaping @Sendable () async throws -> CloudDownloadProducer) async throws -> ReceivedFilePlan {
        try await prepareCheckedDownload(to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            observing: directorySelection, confirming: current, checkingPage: {
                if readingRestoredArchive { _ = try checkedArchive(item, in: expected) }
                else { _ = try checkedObject(item, in: expected) }
            }, loading: read)
    }

    public func prepareDeletedObjectDownload(_ id: UUID, from report: S3DeletedObjects, in expected: S3BucketPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        let (client, page) = try checkedDeletedObjectsPage(expected)
        guard report.page == page.id, let item = report.items.first(where: { $0.id == id }), let previous = item.previous else {
            throw S3Failure.changed
        }
        return try await prepareCheckedDownload(to: destination, using: operations, chosenCloudRoots: chosenCloudRoots,
            observing: nil, confirming: current, checkingPage: { _ = try checkedDeletedObjectsPage(expected) }) {
                if item.requiresDownloadStaging {
                    return try await Self.stageDownload(size: Int(previous.size), in: stateDirectory, retaining: access) { spool in
                        try await client.receiveDeletedObject(item, previous: previous, into: spool,
                            confirming: current, receivedBytes: receivedBytes)
                    }
                }
                return .init(body: try await client.readDeletedObject(item, previous: previous, confirming: current), access: access)
            }
    }

    private func prepareCheckedDownload(to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL],
        observing directorySelection: FileOperationSelection?, confirming current: @escaping @MainActor @Sendable () -> Bool,
        checkingPage: () throws -> Void, loading read: @escaping @Sendable () async throws -> CloudDownloadProducer) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let name = destination.lastPathComponent
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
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

    private static func stageDownload(size: Int, in stateDirectory: URL?, retaining access: any Sendable,
        receive: (ProviderTransferSpool) async throws -> Void) async throws -> CloudDownloadProducer {
        guard let stateDirectory else { throw S3Failure.downloadStagingUnavailable }
        let spool = try await ProviderTransferSpool.openS3Download(in: stateDirectory, expectedBytes: size)
        do {
            try await receive(spool)
            let staged = try await spool.seal(expectedSHA256: nil)
            return .init(staged: staged, access: access)
        } catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    public func upload(_ source: S3UploadSource, named name: String, in expected: S3BucketPage,
                       excluding roots: [URL], history: S3UploadHistory,
                       reporting progress: (@MainActor @Sendable (S3StagedUploadProgress) -> Void)? = nil,
                       confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        if expected.service == .cloudflare, !(1...Self.maximumCloudflareUploadBytes).contains(source.byteCount) {
            throw S3Failure.cloudflareUploadSize
        }
        if S3UploadSource.stagedSizes.contains(source.byteCount) {
            let (client, page, binding) = try checkedUploadPage(expected)
            guard page.service == .amazon, page.canUpload else { throw S3Failure.uploadUnavailable }
            return try await run(deliveringSettlement: true) {
                try client.requireVacant(name, in: page)
                guard await current() else { throw S3Failure.changed }
                let spool = try await history.stage(bytes: source.byteCount)
                let outcome: S3UploadOutcome
                do {
                    let staged = try await source.stage(excluding: roots, into: spool)
                    outcome = try await Self.publishCheckedNewObject(named: name, in: page, client: client,
                        binding: binding, history: history, confirming: current, checkingSourcePage: {
                            try await source.validate(excluding: roots)
                        }, loading: { .stagedUpload(staged, progress: progress) }, rechecking: { _ in }).outcome
                } catch {
                    await spool.closeAndDrain()
                    throw error
                }
                await spool.closeAndDrain()
                return outcome
            }
        }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, loading: {
            let bytes = try await source.read(excluding: roots)
            guard bytes.count == source.byteCount else { throw S3Failure.localUploadChanged }
            return .upload(bytes)
        }, rechecking: { bytes in
            guard try await source.read(excluding: roots) == bytes else { throw S3Failure.localUploadChanged }
        })
    }

    public func uploadLocalFiles(_ sources: [S3UploadSource], in expected: S3BucketPage, excluding roots: [URL],
                                 history: S3UploadHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
                                 reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> CloudUploadGroupReport {
        let (client, page, binding) = try checkedUploadPage(expected)
        guard page.canUpload, page.service == .amazon || page.service == .cloudflare else { throw S3Failure.uploadUnavailable }
        if page.service == .cloudflare,
           !sources.allSatisfy({ (1...Self.maximumCloudflareUploadBytes).contains($0.byteCount) }) {
            throw S3Failure.cloudflareUploadSize
        }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        guard CloudUploadGroup.valid(files, acceptsName: S3UploadIntent.acceptsName, matches: S3UploadIntent.namesMatch)
        else { throw S3Failure.invalidUploadGroup }
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw S3Failure.changed }
            let listed = try await client.list(page.folder)
            return await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw CancellationError() }
                try client.requireVacant(file.name, in: page)
                try client.requireVacant(file.name, in: listed)
                try await file.source.validate(excluding: roots)
            }, reporting: progress, writing: { file in
                guard await current() else { throw CancellationError() }
                let publication = try await Self.publishCheckedNewObject(named: file.name, in: listed, client: client,
                    binding: binding, history: history, confirming: current, loading: {
                        .upload(try await file.source.read(excluding: roots))
                    }, rechecking: { bytes in
                        guard try await file.source.read(excluding: roots) == bytes else { throw S3Failure.localUploadChanged }
                    })
                return try publication.outcome.groupOutcome()
            }, message: { ($0 as? S3Failure ?? .unavailable).userMessage })
        }
    }

    public func createEmptyItem(_ item: S3EmptyItemKind, named name: String, in expected: S3BucketPage,
                                history: S3UploadHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        guard expected.canCreate(item) else { throw S3Failure.uploadUnavailable }
        guard item.acceptsName(name) else { throw S3Failure.invalidUploadName }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current,
            emptyItem: item, loading: { .upload(Data()) }, rechecking: { _ in })
    }

    public func uploadLocalFolder(_ source: S3UploadFolder, named name: String, in expected: S3BucketPage,
                                  excluding roots: [URL], history: S3UploadHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool,
                                  reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> S3FolderUploadReport {
        let (client, page, binding) = try checkedUploadPage(expected)
        guard page.service == .amazon, page.canUpload else { throw S3Failure.uploadUnavailable }
        let target = try client.uploadFolderLocation(named: name, from: page, children: source.fileNames)
        return try await run(deliveringSettlement: true) {
            try await source.validate(excluding: roots)
            let created = try await Self.publishCheckedNewObject(named: name, in: page, client: client, binding: binding,
                history: history, confirming: current, emptyItem: .folder, loading: { .upload(Data()) },
                rechecking: { _ in try await source.validate(excluding: roots) })
            guard created.outcome == .created, let folder = created.folder else { return .init(folder: created.outcome, files: nil) }
            if source.files.isEmpty {
                return .init(folder: .created, files: .init(verified: 0, total: 0, stop: nil))
            }
            let files: CloudUploadGroupReport
            do {
                guard await current() else { throw CancellationError() }
                let first = try await client.list(target)
                guard first.canUpload, first.items.isEmpty else { throw S3Failure.changed }
                files = await CloudUploadGroup.perform(source.files, checkingSlot: { file in
                    guard await current() else { throw CancellationError() }
                    try client.requireVacant(file.name, in: first)
                }, reporting: progress, writing: { file in
                    guard await current() else { throw CancellationError() }
                    try await client.requireSameNewFolder(folder, for: target)
                    try await source.validate(excluding: roots)
                    let publication = try await Self.publishCheckedNewObject(named: file.name, in: first, client: client, binding: binding,
                        history: history, confirming: current, under: folder, loading: {
                            .upload(try await source.read(file.source, excluding: roots))
                        }, rechecking: { bytes in
                            try await source.validate(excluding: roots)
                            guard try await source.read(file.source, excluding: roots) == bytes else { throw S3Failure.localUploadChanged }
                        })
                    return try publication.outcome.groupOutcome()
                }, message: { ($0 as? S3Failure ?? .unavailable).userMessage })
            } catch {
                let stop: CloudUploadGroupReport.Stop = if Task.isCancelled || error is CancellationError { .cancelled }
                    else { .refused(name: name, reason: (error as? S3Failure ?? .unavailable).userMessage) }
                files = .init(verified: 0, total: source.files.count, stop: stop)
            }
            return .init(folder: .created, files: files)
        }
    }

    public func copyFromNextcloud(_ source: WebDAVCopySource, named name: String, in expected: S3BucketPage,
                                  history: S3UploadHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        guard source.provider == .nextcloud, (1...S3UploadSource.maximumBytes).contains(source.byteCount),
              expected.service == .amazon, expected.canUpload else { throw S3Failure.uploadUnavailable }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, loading: {
            let bytes = try await source.read()
            guard bytes.count == source.byteCount else { throw WebDAVFailure.changed }
            return .upload(bytes)
        }, rechecking: { _ in try await source.revalidate() })
    }

    public func bucketCopySource(_ item: S3BucketItem, in expected: S3BucketPage) throws -> S3BucketCopySource {
        let (_, selected) = try checkedBucketCopyObject(item, in: expected)
        return .init(session: self, page: expected, item: selected)
    }

    public func copyWithinBucket(_ source: S3BucketCopySource, named name: String, in expected: S3BucketPage,
                                 history: S3UploadHistory,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        guard source.session !== self, expected.canReceiveCopy(from: source.page) else { throw S3Failure.changed }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, checkingSourcePage: {
            _ = try await source.session.bucketCopySource(source.item, in: source.page)
        }, loading: { try await source.session.readBucketCopy(source) }, rechecking: { _ in })
    }

    private func readBucketCopy(_ source: S3BucketCopySource) async throws -> NewObjectPayload {
        let (client, item) = try checkedBucketCopyObject(source.item, in: source.page)
        let parent = source.page.folder.components
        let maximum = source.page.service == .cloudflare ? Self.maximumCloudflareUploadBytes : S3UploadSource.maximumBytes
        let captured = try await run { try await Self.captureCopyPayload(for: item, under: parent, using: client, within: maximum) }
        _ = try checkedBucketCopyObject(source.item, in: source.page)
        return captured
    }

    private static func captureCopyPayload(for item: S3BucketItem, under parent: [String], using client: S3BucketClient,
                                           within maximum: Int = S3UploadSource.maximumBytes) async throws -> NewObjectPayload {
        if item.canDuplicateWithServerChecksum {
            return .checksummedCopy(try await client.observeServerCopyVersion(item), item: item, parent: parent)
        }
        let checked = try await client.readWithVersion(item, within: maximum)
        return .copy(checked.bytes, item: item, version: checked.version, parent: parent)
    }

    public func publishTextCopy(_ contents: TextDocumentValue, named name: String, of original: S3EditorDraft,
                                in expected: S3BucketPage, history: S3UploadHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        let (client, selected) = try checkedDraft(original, in: expected)
        guard expected.canUpload, expected.service == .amazon || expected.service == .cloudflare else { throw S3Failure.uploadUnavailable }
        guard Self.acceptsDraftName(name, differingFrom: original.name) else { throw S3Failure.invalidUploadName }
        let bytes = contents.encoded
        guard (1...Self.maximumTextBytes).contains(bytes.count) else { throw S3Failure.invalidDraft }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, loading: { .upload(bytes) },
            rechecking: { _ in
                guard try await client.observeVersion(selected, within: Self.maximumTextBytes).version == original.version else {
                    throw S3Failure.changed
                }
            })
    }

    public func duplicate(_ item: S3BucketItem, named name: String, in expected: S3BucketPage, history: S3UploadHistory,
                          confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        let (client, selected) = try displayedObject(item, in: expected)
        guard expected.canUpload else { throw S3Failure.uploadUnavailable }
        guard expected.canDuplicate(selected) else { throw S3Failure.unsupportedObject }
        guard Self.acceptsDraftName(name, differingFrom: selected.name) else { throw S3Failure.invalidUploadName }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, loading: {
            try await Self.captureCopyPayload(for: selected, under: expected.folder.components, using: client,
                within: expected.service == .cloudflare ? Self.maximumCloudflareUploadBytes : S3UploadSource.maximumBytes)
        }, rechecking: { _ in })
    }

    public func copyEarlierVersion(_ id: UUID, from versions: S3VersionHistory, named name: String, in expected: S3BucketPage,
                                   history: S3UploadHistory,
                                   confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        let (client, version) = try checkedVersion(id, from: versions, in: expected)
        guard expected.service == .amazon, expected.canUpload else { throw S3Failure.uploadUnavailable }
        guard !versions.isIncomplete, (1...Int64(S3UploadSource.maximumBytes)).contains(version.size)
        else { throw S3Failure.unsupportedObject }
        guard Self.acceptsDraftName(name, differingFrom: versions.item.name) else { throw S3Failure.invalidUploadName }
        return try await publishNewObject(named: name, in: expected, history: history, confirming: current, loading: {
            .upload(try await client.readEarlier(version, from: versions, within: S3UploadSource.maximumBytes))
        }, rechecking: { _ in
            try await client.validateEarlier(version, from: versions, within: S3UploadSource.maximumBytes)
        })
    }

    /// Save the checked earlier bytes at a different key. No request changes the
    /// original key or its delete marker.
    public func copyDeletedObject(_ id: UUID, from report: S3DeletedObjects, named name: String, in expected: S3BucketPage,
                                  history: S3UploadHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> S3UploadOutcome {
        let (client, page) = try checkedDeletedObjectsPage(expected)
        guard page.canUpload else { throw S3Failure.uploadUnavailable }
        guard report.page == page.id, let item = report.items.first(where: { $0.id == id }) else { throw S3Failure.changed }
        guard !report.isIncomplete, item.canSaveNewCopy, let previous = item.previous else { throw S3Failure.unsupportedObject }
        guard Self.acceptsDraftName(name, differingFrom: item.name) else { throw S3Failure.invalidUploadName }
        return try await publishNewObject(named: name, in: page, history: history, confirming: current, loading: {
            .upload(try await client.readDeletedObject(item, previous: previous, confirming: current))
        }, rechecking: { _ in
            try await client.validateDeletedObject(item, previous: previous, confirming: current)
        })
    }

    private enum NewObjectPayload: Sendable {
        case upload(Data)
        case stagedUpload(ProviderStagedTransferBody, progress: S3UploadProgressHandler?)
        case copy(Data, item: S3BucketItem, version: S3BucketClient.ObjectVersion, parent: [String])
        case checksummedCopy(S3BucketClient.ServerCopyVersion, item: S3BucketItem, parent: [String])

        func intent(named name: String, in folder: S3BucketLocation, boundTo binding: Data, emptyItem: S3EmptyItemKind?) -> S3UploadIntent {
            let parent = folder.components.map { Data($0.utf8) }
            let size: Int, digest: Data, representation: Int
            switch self {
            case .upload(let bytes), .copy(let bytes, _, _, _):
                size = bytes.count
                digest = Data(SHA256.hash(data: bytes))
                representation = S3UploadIntent.representation(parentIsEmpty: parent.isEmpty, byteCount: size, emptyItem: emptyItem)
            case .stagedUpload(let body, _):
                size = body.length
                digest = body.digest
                representation = S3UploadIntent.stagedUploadRepresentation
            case .checksummedCopy(let proof, _, _):
                size = Int(proof.version.size)
                digest = proof.sha256
                representation = S3UploadIntent.checksumCopyRepresentation
            }
            return .init(version: representation, id: UUID(), account: binding, parentComponents: parent.isEmpty ? nil : parent,
                name: name, byteCount: size, digest: digest, emptyItem: emptyItem)
        }
    }

    private func publishNewObject(named name: String, in expected: S3BucketPage, history: S3UploadHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool,
                                  emptyItem: S3EmptyItemKind? = nil,
                                  checkingSourcePage sourceIsCurrent: @escaping @Sendable () async throws -> Void = {},
                                  loading load: @escaping @Sendable () async throws -> NewObjectPayload,
                                  rechecking validate: @escaping @Sendable (Data) async throws -> Void) async throws -> S3UploadOutcome {
        let (client, page, binding) = try checkedUploadPage(expected)
        return try await run(deliveringSettlement: true) {
            try await Self.publishCheckedNewObject(named: name, in: page, client: client, binding: binding,
                history: history, confirming: current, emptyItem: emptyItem, checkingSourcePage: sourceIsCurrent,
                loading: load, rechecking: validate).outcome
        }
    }

    private static func publishCheckedNewObject(named name: String, in page: S3BucketPage, client: S3BucketClient, binding: Data,
        history: S3UploadHistory, confirming current: @MainActor @Sendable () -> Bool, emptyItem: S3EmptyItemKind? = nil,
        under folder: S3BucketClient.CreatedFolder? = nil,
        checkingSourcePage sourceIsCurrent: @Sendable () async throws -> Void = {},
        loading load: @Sendable () async throws -> NewObjectPayload,
        rechecking validate: @Sendable (Data) async throws -> Void) async throws -> S3BucketClient.Publication {
        guard Self.acceptsUploadName(name) else { throw S3Failure.invalidUploadName }
        try client.requireVacant(name, in: page, emptyItem: emptyItem)
        guard await current() else { throw S3Failure.changed }
        try await client.requireVacant(name, in: client.list(page.folder), emptyItem: emptyItem)
        let payload = try await load()
        let intent = payload.intent(named: name, in: page.folder, boundTo: binding, emptyItem: emptyItem)
        let record = try await history.add(intent)
        var submitted = false
        do {
            try await client.requireVacant(name, in: client.list(page.folder), emptyItem: emptyItem)
            switch payload {
            case .upload(let bytes): try await validate(bytes)
            case .stagedUpload(let body, _): try body.validate()
            case .copy(let bytes, let item, let version, _):
                let maximum = page.service == .cloudflare ? maximumCloudflareUploadBytes : S3UploadSource.maximumBytes
                guard try await client.observeVersion(item, within: maximum).version == version
                else { throw S3Failure.changed }
                try await validate(bytes)
            case .checksummedCopy(let proof, let item, _):
                guard try await client.observeServerCopyVersion(item) == proof else { throw S3Failure.changed }
            }
            if emptyItem == .folder { try await client.requireVacantFolder(intent) }
            if let folder { try await client.requireSameNewFolder(folder, for: page.folder) }
            try await sourceIsCurrent()
            guard await current() else { throw S3Failure.changed }
            try Task.checkCancellation()
            let staged: S3BucketClient.PreparedStagedPut?
            if case .stagedUpload(let body, let progress) = payload { staged = try client.preparePut(intent, body: body, progress: progress) }
            else { staged = nil }
            try Task.checkCancellation()
            submitted = true
            let publication: S3BucketClient.Publication
            switch payload {
            case .upload(let bytes): publication = try await client.put(intent, bytes: bytes)
            case .stagedUpload:
                guard let staged else { throw S3Failure.changed }
                publication = try await client.put(staged)
            case .copy(let bytes, let item, let version, let parent):
                if page.service == .cloudflare {
                    publication = try await client.put(intent, bytes: bytes)
                } else {
                    publication = .init(try await client.copy(intent, from: item, version: version, under: parent))
                }
            case .checksummedCopy(let proof, let item, let parent):
                publication = .init(try await client.copy(intent, from: item, version: proof.version, under: parent))
            }
            switch publication.outcome {
            case .created:
                if let folder { try await client.requireSameNewFolder(folder, for: page.folder) }
                return await Self.retire(record, from: history) ? publication : .init(.createdWithLocalRecord)
            case .nameInUse: return .init(await Self.retire(record, from: history) ? .nameInUse : .stoppedWithLocalRecord)
            default: return publication
            }
        } catch {
            if submitted { return .init(.needsReview) }
            guard await Self.retire(record, from: history) else { return .init(.stoppedWithLocalRecord) }
            throw error
        }
    }

    public func pendingUploads(in expected: S3BucketPage, history: S3UploadHistory) async throws -> [S3UploadReview] {
        let (_, page, binding) = try checkedUploadPage(expected)
        let result = try await history.pending(account: binding)
        _ = try checkedUploadPage(expected)
        return result.filter { $0.intent.isVisible(in: page.folder) }
    }

    public func checkUpload(_ item: S3UploadReview, in expected: S3BucketPage, history: S3UploadHistory) async throws -> S3UploadStatus {
        let (client, page, binding) = try checkedUploadPage(expected)
        guard item.intent.account == binding, item.intent.isVisible(in: page.folder) else { throw S3Failure.changed }
        return try await run {
            let record = try await history.reserve(item)
            defer { withExtendedLifetime(record) {} }
            return try await client.check(item.intent)
        }
    }

    public func clearUpload(_ item: S3UploadReview, in expected: S3BucketPage, history: S3UploadHistory) async throws {
        let (_, page, binding) = try checkedUploadPage(expected)
        guard item.intent.account == binding, item.intent.isVisible(in: page.folder) else { throw S3Failure.changed }
        try await run {
            let record = try await history.reserve(item)
            try Task.checkCancellation()
            try await history.retire(record)
        }
    }

    private static func retire(_ record: S3UploadHistory.Reservation, from history: S3UploadHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(record); return true }
            catch { return false }
        }.value
    }

    public func disconnect() async {
        generation = UUID()
        client = nil
        page = nil
        request?.cancel()
        await request?.drain()
    }

    private func displayedObject(_ item: S3BucketItem, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketItem) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id, let selected = page.items.first(where: { $0.id == item.id }),
              !selected.isFolder else { throw S3Failure.changed }
        return (client, selected)
    }

    private func checkedObject(_ item: S3BucketItem, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketItem) {
        let displayed = try displayedObject(item, in: expected)
        guard displayed.1.canDownload else { throw S3Failure.unsupportedObject }
        return displayed
    }

    private func checkedBucketCopyObject(_ item: S3BucketItem, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketItem) {
        let displayed = try displayedObject(item, in: expected)
        guard expected.canProvidePaneCopy(displayed.1)
        else { throw S3Failure.unsupportedObject }
        return displayed
    }

    private func checkedArchive(_ item: S3BucketItem, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketItem) {
        let (client, selected) = try displayedObject(item, in: expected)
        guard expected.folder.nameSearch == nil, client.target.service == .amazon, selected.canCheckArchiveAvailability
        else { throw S3Failure.archiveDownloadUnavailable }
        return (client, selected)
    }

    private func checkedArchiveRestorePage(_ expected: S3BucketPage) throws -> (S3BucketClient, S3BucketPage, Data) {
        guard allowsArchiveRestores, expected.service == .amazon, expected.folder.nameSearch == nil
        else { throw S3Failure.archiveRestoreUnavailable }
        let (client, page, _) = try checkedUploadPage(expected)
        guard let account = client.archiveRestoreBinding else { throw S3Failure.archiveRestoreUnavailable }
        return (client, page, account)
    }

    private func checkedUploadPage(_ expected: S3BucketPage) throws -> (S3BucketClient, S3BucketPage, Data) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard page.canReviewUploads, let binding = client.uploadBinding
        else { throw S3Failure.uploadUnavailable }
        return (client, page, binding)
    }

    private func checkedDraft(_ draft: S3EditorDraft, in expected: S3BucketPage) throws -> (S3BucketClient, S3BucketItem) {
        guard let page, page.id == expected.id, let item = page.original(for: draft) else { throw S3Failure.changed }
        return try checkedObject(item, in: expected)
    }

    private func checkedVersion(_ id: UUID, from history: S3VersionHistory, in expected: S3BucketPage) throws
        -> (S3BucketClient, S3BucketClient.ObjectVersion) {
        let (client, _) = try checkedObject(history.item, in: expected)
        guard history.page == expected.id, let entry = history.entries.first(where: { $0.id == id }) else { throw S3Failure.changed }
        guard let version = entry.version else { throw S3Failure.unsupportedObject }
        return (client, version)
    }

    private func checkedDeletedObjectsPage(_ expected: S3BucketPage) throws -> (S3BucketClient, S3BucketPage) {
        try Task.checkCancellation()
        guard let client, let page, page.id == expected.id else { throw S3Failure.changed }
        guard client.target.service == .amazon, page.canReviewDeletedObjects else { throw S3Failure.deletedObjectsUnavailable }
        return (client, page)
    }

    private func run<Value: Sendable>(deliveringSettlement: Bool = false,
                                     discarding discard: (@Sendable (Value) async -> Void)? = nil,
                                     _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard request == nil else { throw S3Failure.busy }
        let id = UUID(), started = generation
        let worker = Task { try await work() }
        request = .init(id: id, cancel: { worker.cancel() }, drain: { _ = await worker.result })
        defer { if request?.id == id { request = nil } }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            do {
                if !deliveringSettlement { try Task.checkCancellation() }
                guard generation == started else { throw S3Failure.changed }
                return result
            } catch {
                await discard?(result)
                throw error
            }
        } onCancel: { worker.cancel() }
    }
}

private struct S3BucketClient: Sendable {
    typealias Transport = @Sendable (URLRequest, Int, ProviderStagedUploadInput?) async throws -> BoundedProviderHTTPS.Reply
    typealias Stream = @Sendable (URLRequest, Int, @Sendable (BoundedProviderHTTPS.Reply) throws -> Void,
                                 @Sendable (Data, Int) async throws -> Void) async throws -> Void
    static let replyHeaders = ["ETag", "Content-Length", "Content-Range", "Content-Encoding", "x-amz-version-id",
        "x-amz-delete-marker", "x-amz-checksum-sha256", "x-amz-copy-source-version-id", "x-amz-storage-class", "x-amz-restore",
        "x-amz-checksum-type", "x-amz-archive-status", "x-amz-request-charged", S3UploadIntent.markerHeader]
        + S3ObjectLockStatus.replyHeaders

    private struct Label: Hashable { let name: String; let isFolder: Bool }

    fileprivate struct ObjectVersion: Equatable, Sendable {
        let tag: WebDAVETag
        let size: Int64
        let version: String?
        var hasStableVersion: Bool { version.map { $0 != "null" } == true }

        static func acceptsVersion(_ version: String?) -> Bool {
            version.map(S3VersionListing.validVersion) != false
        }

        init(tag: WebDAVETag, size: Int64, version: String?) {
            self.tag = tag
            self.size = size
            self.version = version
        }

        init?(_ response: BoundedProviderHTTPS.Reply) {
            guard let text = response.headers["ETag"], let tag = WebDAVETag(text), tag.isStrong,
                  let length = response.headers["Content-Length"], !length.isEmpty,
                  length.utf8.allSatisfy({ (48...57).contains($0) }), let size = Int64(length),
                  response.headers["Content-Range"] == nil,
                  response.headers["x-amz-delete-marker"].map({ $0 == "false" }) != false,
                  response.headers["Content-Encoding"].map({ $0.lowercased() == "identity" }) != false else { return nil }
            let version = response.headers["x-amz-version-id"]
            guard Self.acceptsVersion(version) else { return nil }
            self.init(tag: tag, size: size, version: version)
        }
    }

    fileprivate struct ServerCopyVersion: Equatable, Sendable {
        let version: ObjectVersion
        let sha256: Data
    }

    private static let checksumReadHeaders = ["x-amz-checksum-mode": "ENABLED"]

    private static func fullObjectSHA256(in response: BoundedProviderHTTPS.Reply) -> Data? {
        guard response.headers["x-amz-checksum-type"] == "FULL_OBJECT", let wire = response.headers["x-amz-checksum-sha256"],
              wire.utf8.count == 44, let digest = Data(base64Encoded: wire), digest.count == 32,
              digest.base64EncodedString() == wire else { return nil }
        return digest
    }

    let target: S3BucketTarget
    let access: S3AccessKey
    let permitsNewObjects: Bool
    let allowsArchiveRestoreRequests: Bool
    let send: Transport
    let receive: Stream
    private let connectionID = UUID()
    var root: S3BucketLocation { .init(connectionID: connectionID, bucketName: target.bucket, service: target.service, components: []) }
    var reconnectIdentity: S3ReconnectIdentity { .init(target: target, key: access, permitsNewObjects: permitsNewObjects) }

    var uploadBinding: Data? {
        guard permitsNewObjects else { return nil }
        let fields: [String]
        if let owner = target.expectedBucketOwner {
            fields = ["Traverse S3 Upload v1", owner, target.serverName, target.region, target.bucket,
                      S3BucketTarget.prefix(target.root), access.id]
        } else if target.allowsCloudflareNewFiles {
            fields = ["Traverse R2 Upload v1", target.address, target.region, target.bucket,
                      S3BucketTarget.prefix(target.root), access.id]
        } else { return nil }
        return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)))
    }

    var archiveRestoreBinding: Data? {
        guard target.service == .amazon, let owner = target.expectedBucketOwner else { return nil }
        let fields = ["Traverse S3 Restore v1", owner, target.serverName, target.region, target.bucket, access.id]
        return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)))
    }

    func requireVacant(_ name: String, in page: S3BucketPage, emptyItem: S3EmptyItemKind? = nil) throws {
        guard page.canUpload, page.folder.connectionID == connectionID else { throw S3Failure.uploadUnavailable }
        _ = try uploadKey(named: name, under: page.folder.components, emptyItem: emptyItem)
        guard !page.items.contains(where: { S3UploadIntent.namesMatch($0.name, name) }) else { throw S3Failure.nameInUse }
    }

    func uploadFolderLocation(named name: String, from page: S3BucketPage, children: [String]) throws -> S3BucketLocation {
        try requireVacant(name, in: page, emptyItem: .folder)
        let components = page.folder.components + [name]
        for child in children { _ = try uploadKey(named: child, under: components) }
        return .init(connectionID: connectionID, bucketName: target.bucket, service: target.service, components: components)
    }

    private func uploadKey(named name: String, under parent: [String], emptyItem: S3EmptyItemKind? = nil) throws -> String {
        let components = target.root + parent
        let key = S3BucketTarget.prefix(components) + name + (emptyItem?.suffix ?? "")
        guard permitsNewObjects, target.expectedBucketOwner != nil || (target.allowsCloudflareNewFiles && emptyItem != .folder),
              S3UploadIntent.acceptsName(name),
              emptyItem?.acceptsName(name) != false, components.count <= (emptyItem == .folder ? 31 : 32),
              components.allSatisfy(S3BucketTarget.validComponent), key.utf8.count <= 1_024
        else { throw S3Failure.invalidUploadName }
        return key
    }

    func requireVacantFolder(_ intent: S3UploadIntent) async throws {
        let key = try uploadKey(named: intent.name, under: intent.parent, emptyItem: .folder)
        let scope = try await listing(prefix: key, after: nil, grouped: false)
        guard scope.objects.isEmpty, scope.continuation == nil else { throw S3Failure.nameInUse }
    }

    func list(_ folder: S3BucketLocation) async throws -> S3BucketPage {
        let components = target.root + folder.components
        let prefix = try listingPrefix(for: folder)
        var rows: [Label: S3BucketItem] = [:]
        var ambiguous = Set<Label>(), seenKeys = Set<Data>(), offeredTokens = Set<String>()
        var continuation: String?
        var incomplete = false

        func add(_ item: S3BucketItem) {
            let label = Label(name: item.name, isFolder: item.isFolder)
            if ambiguous.contains(label) || rows.removeValue(forKey: label) != nil {
                ambiguous.insert(label)
                incomplete = true
            } else { rows[label] = item }
        }

        for number in 1...5 {
            try Task.checkCancellation()
            let listed = try await listing(prefix: prefix, after: continuation, grouped: true)
            for key in listed.prefixes {
                guard key.utf8.starts(with: prefix.utf8), key.hasSuffix("/"),
                      seenKeys.insert(Data(key.utf8)).inserted else { throw S3Failure.unexpectedReply }
                let tail = key.utf8.dropFirst(prefix.utf8.count)
                let name = String(decoding: tail.dropLast(), as: UTF8.self)
                guard S3BucketTarget.validComponent(name), components.count < 32 else { incomplete = true; continue }
                let child = S3BucketLocation(connectionID: connectionID, bucketName: target.bucket,
                    service: target.service, components: folder.components + [name])
                add(.init(id: UUID(), name: name, folder: child, byteCount: nil, modifiedAt: nil, key: nil, tag: nil, isArchived: false))
            }
            for object in listed.objects {
                guard object.key.utf8.starts(with: prefix.utf8), seenKeys.insert(Data(object.key.utf8)).inserted else {
                    throw S3Failure.unexpectedReply
                }
                let name = String(decoding: object.key.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
                if name.isEmpty, !prefix.isEmpty, object.size == 0 { continue }
                guard S3BucketTarget.validComponent(name) else { incomplete = true; continue }
                add(.init(id: UUID(), name: name, folder: nil, byteCount: object.size, modifiedAt: object.modified,
                    key: object.key, tag: object.tag, isArchived: object.isArchived, isAmazonObject: target.service == .amazon))
            }
            guard let next = listed.continuation else { break }
            guard offeredTokens.insert(next).inserted else { throw S3Failure.unexpectedReply }
            continuation = next
            if number == 5 { incomplete = true }
        }
        let ordered = rows.values.sorted { ($0.isFolder ? 0 : 1, $0.name) < ($1.isFolder ? 0 : 1, $1.name) }
        return .init(id: UUID(), serverName: target.serverName, service: target.service,
            reconnectIdentity: reconnectIdentity, path: path(to: folder), items: ordered, isIncomplete: incomplete,
            prefix: prefix, canReviewUploads: permitsNewObjects,
            allowsArchiveRestoreRequests: allowsArchiveRestoreRequests,
            hasObjectsInPrefix: !seenKeys.isEmpty)
    }

    /// List the exact existing prefix without grouping. The name filter stays on this Mac,
    /// and result rows deliberately carry no object-read or upload authority.
    func findNames(_ text: String, under folder: S3BucketLocation) async throws -> S3BucketPage {
        guard target.service == .amazon, let query = S3BucketSession.filenameQuery(text) else { throw S3Failure.changed }
        let prefix = try listingPrefix(for: folder)
        let locale = Locale(identifier: "en_US_POSIX")
        let deadline = ContinuousClock.now + .seconds(12)
        var rows: [String: S3BucketItem] = [:]
        var ambiguous = Set<String>(), seenKeys = Set<Data>(), offeredTokens = Set<String>()
        var continuation: String?
        var incomplete = false
        for number in 1...5 {
            try Task.checkCancellation()
            if number > 1, ContinuousClock.now >= deadline { incomplete = true; break }
            let listed = try await listing(prefix: prefix, after: continuation, grouped: false)
            for object in listed.objects {
                let key = Data(object.key.utf8)
                guard key.starts(with: prefix.utf8), seenKeys.insert(key).inserted else { throw S3Failure.unexpectedReply }
                if object.size == 0, object.key.hasSuffix("/") { continue }
                let suffix = String(decoding: key.dropFirst(prefix.utf8.count), as: UTF8.self)
                let components = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
                guard let name = components.last, name.range(of: query, options: .caseInsensitive, locale: locale) != nil else { continue }
                let parent = folder.components + components.dropLast()
                guard target.root.count + parent.count <= 32, components.allSatisfy(S3BucketTarget.validComponent) else {
                    incomplete = true
                    continue
                }
                if ambiguous.contains(suffix) || rows.removeValue(forKey: suffix) != nil {
                    ambiguous.insert(suffix)
                    incomplete = true
                    continue
                }
                let containing = (target.root + parent).joined(separator: "/")
                var item = S3BucketItem(id: UUID(), name: name, folder: nil, byteCount: object.size, modifiedAt: object.modified,
                    key: nil, tag: nil, isArchived: object.isArchived, containingPath: containing.isEmpty ? "/" : containing)
                if let tag = object.tag, tag.isStrong, let date = object.modified {
                    item.searchMatch = .init(parent: .init(connectionID: connectionID, bucketName: target.bucket,
                                                         service: target.service, components: parent),
                        key: key, tag: tag, modified: date, isArchived: object.isArchived)
                }
                rows[suffix] = item
            }
            guard let next = listed.continuation else { break }
            guard offeredTokens.insert(next).inserted else { throw S3Failure.unexpectedReply }
            continuation = next
            if number == 5 { incomplete = true }
        }
        let search = S3BucketLocation(connectionID: connectionID, bucketName: target.bucket,
            service: target.service, components: folder.components, nameSearch: query)
        let ordered = rows.values.sorted { ($0.name, $0.containingPath ?? "") < ($1.name, $1.containingPath ?? "") }
        return .init(id: UUID(), serverName: target.serverName, service: target.service,
            reconnectIdentity: reconnectIdentity, path: path(to: folder) + [search], items: ordered, isIncomplete: incomplete,
            prefix: prefix, canReviewUploads: false, allowsArchiveRestoreRequests: false, hasObjectsInPrefix: false)
    }

    private func listingPrefix(for folder: S3BucketLocation) throws -> String {
        let components = target.root + folder.components
        let prefix = S3BucketTarget.prefix(components)
        guard folder.connectionID == connectionID, folder.bucketName == target.bucket, folder.service == target.service, folder.nameSearch == nil,
              components.count <= 32, components.allSatisfy(S3BucketTarget.validComponent), prefix.utf8.count <= 1_024
        else { throw S3Failure.changed }
        return prefix
    }

    private func path(to folder: S3BucketLocation) -> [S3BucketLocation] {
        let components = folder.components
        return (0...components.count).map { count in
            .init(connectionID: connectionID, bucketName: target.bucket, service: target.service, components: Array(components.prefix(count)))
        }
    }

    func checkListAccess() async throws {
        let prefix = try listingPrefix(for: root)
        let observed = try await listing(prefix: prefix, after: nil, grouped: true, maximumKeys: 1, maximumBytes: 32 << 10)
        guard observed.objects.count + observed.prefixes.count <= 1,
              observed.prefixes.allSatisfy({ $0.hasSuffix("/") && $0.utf8.starts(with: prefix.utf8) }),
              observed.objects.allSatisfy({ $0.key.utf8.starts(with: prefix.utf8) }) else { throw S3Failure.unexpectedReply }
        try Task.checkCancellation()
    }

    private func listing(prefix: String, after cursor: String?, grouped: Bool, maximumKeys: Int = S3Listing.pageSize,
        maximumBytes: Int = S3Listing.maximumBytes) async throws -> S3Listing {
        var query = [URLQueryItem(name: "list-type", value: "2"), .init(name: "max-keys", value: String(maximumKeys)),
                     .init(name: "prefix", value: prefix), .init(name: "encoding-type", value: "url")]
        if grouped { query.append(.init(name: "delimiter", value: "/")) }
        if let cursor { query.append(.init(name: "continuation-token", value: cursor)) }
        let response = try await request("GET", query: query, maximum: maximumBytes)
        guard response.status == 200 else { throw S3Failure.status(response.status, listing: true) }
        return try S3Listing.decode(response.body, bucket: target.bucket, prefix: prefix, grouped: grouped)
    }

    func captureDownloadTree(_ folder: S3BucketLocation, deadline: ContinuousClock.Instant) async throws -> S3DownloadTreeSnapshot {
        let prefix = try listingPrefix(for: folder)
        guard !prefix.isEmpty else { throw S3Failure.changed }
        let limits = CloudFolderDownloadProducer.self
        let maximumObjects = limits.maximumFiles + limits.maximumFolders + 1
        var objects: [S3DownloadTreeSnapshot.Record] = []
        var seen = Set<Data>()
        var cursor: String?
        for page in 0..<2 {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw S3Failure.unavailable }
            let response = try await listing(prefix: prefix, after: cursor, grouped: false)
            guard response.objects.count <= maximumObjects - objects.count else { throw S3Failure.folderDownloadUnavailable }
            for row in response.objects {
                let key = Data(row.key.utf8)
                guard row.key.utf8.starts(with: prefix.utf8), seen.insert(key).inserted,
                      let tag = row.tag, tag.isStrong, !row.isArchived else { throw S3Failure.folderDownloadUnavailable }
                objects.append(.init(key: key, tag: tag, bytes: row.size, modified: row.modified))
            }
            guard let next = response.continuation else { break }
            guard page == 0, next != cursor else { throw S3Failure.folderDownloadUnavailable }
            cursor = next
        }
        guard !objects.isEmpty else { throw S3Failure.changed }
        let ordered = objects.sorted { $0.key.lexicographicallyPrecedes($1.key) }
        var directories = Set<[Data]>()
        var files: [S3DownloadTreeSnapshot.File] = []
        var remaining = Int64(CloudDownloadProducer.maximumBufferedBytes)
        for object in ordered {
            try Task.checkCancellation()
            let relative = object.key.dropFirst(prefix.utf8.count)
            let marker = object.key.last == 47
            if marker && object.bytes != 0 { throw S3Failure.folderDownloadUnavailable }
            if relative.isEmpty {
                guard marker else { throw S3Failure.folderDownloadUnavailable }
                continue
            }
            let name = marker ? relative.dropLast() : relative
            let components = name.split(separator: 47, omittingEmptySubsequences: false).map { Data($0) }
            guard !components.isEmpty, components.count <= limits.maximumDepth,
                  components.allSatisfy({ part in
                      DownloadTreeManifest.localName(part).map(S3BucketTarget.validComponent) == true
                  }) else { throw S3Failure.folderDownloadUnavailable }
            let depth = marker ? components.count : components.count - 1
            for size in 0..<depth {
                directories.insert(Array(components.prefix(size + 1)))
                guard directories.count <= limits.maximumFolders else { throw S3Failure.folderDownloadUnavailable }
            }
            if !marker {
                guard files.count < limits.maximumFiles, (0...remaining).contains(object.bytes) else {
                    throw S3Failure.folderDownloadUnavailable
                }
                remaining -= object.bytes
                files.append(.init(record: object, components: components))
            }
        }
        let directoryNodes: [DownloadTreeManifest.Node] = directories.sorted {
            DownloadTreeManifest.pathKey($0).lexicographicallyPrecedes(DownloadTreeManifest.pathKey($1))
        }.map { .init(components: $0, size: nil) }
        let nodes: [DownloadTreeManifest.Node] = [.init(components: [], size: nil)] + directoryNodes + files.map {
            .init(components: $0.components, size: UInt64($0.record.bytes))
        }
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw S3Failure.folderDownloadUnavailable }
        return .init(objects: ordered, files: files, manifest: manifest)
    }

    func read(_ object: S3BucketItem, within maximum: Int) async throws -> Data {
        try await readWithVersion(object, within: maximum).bytes
    }

    func readWithVersion(_ object: S3BucketItem, within maximum: Int, requiring expected: ObjectVersion? = nil)
        async throws -> (bytes: Data, version: ObjectVersion) {
        let (key, version) = try await observeVersion(object, within: maximum)
        if let expected, expected != version { throw S3Failure.changed }
        return (try await readCheckedBytes(at: key, version: version), version)
    }

    func observeVersion(_ object: S3BucketItem, within maximum: Int) async throws -> (key: String, version: ObjectVersion) {
        guard object.canDownload, let size = object.byteCount, size <= Int64(maximum) else { throw S3Failure.unsupportedObject }
        return try await observeListedVersion(object)
    }

    private func observeListedVersion(_ object: S3BucketItem) async throws -> (key: String, version: ObjectVersion) {
        let head = try await observeListedHead(object)
        return (head.key, head.version)
    }

    private func observeListedHead(_ object: S3BucketItem) async throws -> (key: String, version: ObjectVersion, headers: [String: String]) {
        guard let key = object.key, let tag = object.tag, tag.isStrong, let size = object.byteCount
        else { throw S3Failure.unsupportedObject }
        let before = try await request("HEAD", objectKey: key, tag: tag, maximum: 0)
        guard before.status == 200 else { throw S3Failure.status(before.status) }
        guard before.body.isEmpty, let version = ObjectVersion(before), version.tag == tag, version.size == size else { throw S3Failure.changed }
        return (key, version, before.headers)
    }

    func objectTags(for object: S3BucketItem, confirming current: @MainActor @Sendable () -> Bool) async throws -> S3ObjectTags {
        guard await current() else { throw S3Failure.changed }
        let (key, before) = try await observeListedVersion(object)
        guard before.hasStableVersion, let version = before.version else { throw S3Failure.objectTagsRequireVersion }
        guard await current() else { throw S3Failure.changed }
        let reply = try await request("GET", objectKey: key,
            query: [.init(name: "tagging", value: ""), .init(name: "versionId", value: version)],
            maximum: S3ObjectTags.maximumBytes)
        guard reply.status == 200 else { throw S3Failure.status(reply.status) }
        guard reply.headers["x-amz-version-id"] == version else { throw S3Failure.changed }
        let report = try S3ObjectTags.decode(reply.body)
        guard await current(), try await observeListedVersion(object).version == before, await current()
        else { throw S3Failure.changed }
        return report
    }

    func objectLockStatus(for object: S3BucketItem, confirming current: @MainActor @Sendable () -> Bool) async throws -> S3ObjectLockStatus {
        guard await current() else { throw S3Failure.changed }
        let head = try await observeListedHead(object)
        guard await current() else { throw S3Failure.changed }
        guard head.version.hasStableVersion else { throw S3Failure.objectLockRequiresVersion }
        return S3ObjectLockStatus(headers: head.headers)
    }

    func observeServerCopyVersion(_ object: S3BucketItem) async throws -> ServerCopyVersion {
        guard target.service == .amazon, target.expectedBucketOwner != nil, object.canDuplicateWithServerChecksum,
              let key = object.key, let tag = object.tag, let size = object.byteCount else { throw S3Failure.serverCopyUnavailable }
        let reply = try await request("HEAD", objectKey: key, tag: tag, maximum: 0, adding: Self.checksumReadHeaders)
        guard reply.status == 200 else { throw S3Failure.status(reply.status) }
        guard reply.body.isEmpty, let version = ObjectVersion(reply), version.tag == tag, version.size == size else {
            throw S3Failure.changed
        }
        guard version.hasStableVersion, let digest = Self.fullObjectSHA256(in: reply),
              reply.headers["x-amz-archive-status"] == nil,
              !["GLACIER", "DEEP_ARCHIVE"].contains(reply.headers["x-amz-storage-class"] ?? "") else {
            throw S3Failure.serverCopyUnavailable
        }
        return .init(version: version, sha256: digest)
    }

    func observeArchive(_ object: S3BucketItem, on page: UUID) async throws -> S3ArchiveReview {
        guard target.service == .amazon, object.canCheckArchiveAvailability,
              let key = object.key, let tag = object.tag, let size = object.byteCount else { throw S3Failure.archiveDownloadUnavailable }
        let head = try await request("HEAD", objectKey: key, tag: tag, maximum: 0)
        guard head.status == 200 else { throw S3Failure.status(head.status) }
        guard head.body.isEmpty, let version = ObjectVersion(head), version.tag == tag, version.size == size,
              let storage = head.headers["x-amz-storage-class"], storage == "GLACIER" || storage == "DEEP_ARCHIVE"
        else { throw S3Failure.changed }
        return .init(availability: .init(restore: head.headers["x-amz-restore"], now: .now), page: page, item: object.id,
            version: version, storageClass: storage)
    }

    func checkedRestoredArchive(_ object: S3BucketItem, matching review: S3ArchiveReview) async throws -> String {
        let fresh = try await observeArchive(object, on: review.page)
        guard fresh.version == review.version, fresh.storageClass == review.storageClass else { throw S3Failure.changed }
        guard fresh.canDownload, let key = object.key else { throw S3Failure.archiveDownloadUnavailable }
        return key
    }

    func requireRestorableArchive(_ object: S3BucketItem, matching review: S3ArchiveReview) async throws {
        let fresh = try await observeArchive(object, on: review.page)
        guard fresh.version == review.version, fresh.storageClass == review.storageClass else { throw S3Failure.changed }
        guard fresh.canRequestRestore else { throw S3Failure.archiveRestoreUnavailable }
    }

    func archiveKey(_ intent: S3ArchiveRestoreIntent) throws -> String {
        try intent.validate()
        guard intent.account == archiveRestoreBinding, intent.isVisible(under: target.root) else { throw S3Failure.changed }
        return S3BucketTarget.prefix(intent.parent) + intent.name
    }

    func archiveRestoreRequest(_ intent: S3ArchiveRestoreIntent, at key: String) throws -> URLRequest {
        guard try archiveKey(intent).utf8.elementsEqual(key.utf8) else { throw S3Failure.changed }
        let xml = """
            <RestoreRequest xmlns="http://s3.amazonaws.com/doc/2006-03-01/"><Days>1</Days><GlacierJobParameters><Tier>Standard</Tier></GlacierJobParameters></RestoreRequest>
            """
        return try signedRequest("POST", objectKey: key,
            query: [.init(name: "restore", value: ""), .init(name: "versionId", value: intent.objectVersion)],
            tag: nil, body: Data(xml.utf8), adding: ["content-type": "application/xml"])
    }

    func submitArchiveRestore(_ request: URLRequest) async throws -> S3ArchiveRestoreOutcome {
        try Task.checkCancellation()
        let response = try await send(request, 4 << 10, nil)
        try Task.checkCancellation()
        return response.status == 202 && response.body.isEmpty && response.headers["x-amz-request-charged"] == nil
            ? .accepted : .needsReview
    }

    func checkArchiveRestore(_ intent: S3ArchiveRestoreIntent) async throws -> S3ArchiveReview.Availability {
        let key = try archiveKey(intent)
        let head = try await request("HEAD", objectKey: key, query: [.init(name: "versionId", value: intent.objectVersion)],
            tag: WebDAVETag(intent.etag), maximum: 0)
        if head.status == 404 || head.status == 412 { return .unreported }
        guard head.status == 200 else { throw S3Failure.status(head.status) }
        guard head.body.isEmpty, let version = ObjectVersion(head), version.tag.value == intent.etag, version.size == intent.size,
              version.version == intent.objectVersion, head.headers["x-amz-storage-class"] == intent.storageClass
        else { return .unreported }
        return .init(restore: head.headers["x-amz-restore"], now: .now)
    }

    func receiveCurrent(_ object: S3BucketItem, into spool: ProviderTransferSpool, requiring expected: ObjectVersion? = nil,
        confirming current: @MainActor @Sendable () -> Bool, receivedBytes: (@Sendable (Int, Int) async -> Void)?) async throws {
        guard target.service == .amazon, object.requiresDownloadStaging, await current() else { throw S3Failure.changed }
        let (key, version) = try await observeVersion(object, within: S3BucketSession.maximumAmazonDownloadBytes)
        guard expected.map({ $0 == version }) != false else { throw S3Failure.changed }
        try await receiveObject(key, version: version, into: spool, confirming: current, receivedBytes: receivedBytes)
    }

    func versionHistory(for item: S3BucketItem, page: UUID) async throws -> S3VersionHistory {
        guard target.service == .amazon else { throw S3Failure.versionHistoryUnavailable }
        let maximum = S3BucketSession.maximumAmazonDownloadBytes
        let (key, current) = try await observeVersion(item, within: maximum)
        guard let currentID = current.version, currentID != "null" else { throw S3Failure.versionHistoryUnavailable }
        let base = [URLQueryItem(name: "versions", value: ""), .init(name: "prefix", value: key),
                    .init(name: "encoding-type", value: "url"), .init(name: "max-keys", value: String(S3Listing.pageSize))]
        var cursor: String?, cursors = Set<String>(), observed = Set<String>()
        var entries: [S3VersionHistory.Entry] = [], omitted = false, verifiedCurrent = false
        for index in 0..<4 {
            let query = base + (cursor.map { [.init(name: "key-marker", value: key), .init(name: "version-id-marker", value: $0)] } ?? [])
            let reply = try await request("GET", query: query, maximum: S3Listing.maximumBytes)
            guard reply.status == 200 else { throw S3Failure.status(reply.status, listing: true) }
            let listing = try S3VersionListing.decode(reply.body, bucket: target.bucket, key: key, after: cursor)
            for row in listing.entries {
                guard observed.insert(row.version).inserted else { throw S3Failure.unexpectedReply }
                if row.isLatest {
                    guard index == 0, !verifiedCurrent, !row.isDeleteMarker, row.version == currentID,
                          row.size == current.size, row.tag == current.tag else { throw S3Failure.changed }
                    verifiedCurrent = true
                    continue
                }
                guard !row.isDeleteMarker else { continue }
                guard let timestamp = row.date else { omitted = true; continue }
                let version: ObjectVersion?
                if !row.isArchived, row.version != "null", let size = row.size, size <= maximum, let tag = row.tag, tag.isStrong {
                    version = .init(tag: tag, size: size, version: row.version)
                } else { version = nil }
                entries.append(.init(id: UUID(), timestamp: timestamp, byteCount: row.size,
                    storageClass: row.storageClass, version: version))
            }
            guard verifiedCurrent else { throw S3Failure.changed }
            cursor = listing.nextVersion
            guard let cursor else { break }
            guard cursors.insert(cursor).inserted else { throw S3Failure.unexpectedReply }
        }
        guard try await observeVersion(item, within: maximum).version == current else { throw S3Failure.changed }
        return .init(entries: entries.sorted { $0.timestamp > $1.timestamp }, isIncomplete: omitted || cursor != nil,
                     page: page, item: item, current: current)
    }

    func deletedObjects(prefix: String, page: UUID) async throws -> S3DeletedObjects {
        guard target.service == .amazon else { throw S3Failure.deletedObjectsUnavailable }
        let query: [URLQueryItem] = [.init(name: "versions", value: ""), .init(name: "prefix", value: prefix),
            .init(name: "delimiter", value: "/"), .init(name: "encoding-type", value: "url"),
            .init(name: "max-keys", value: String(S3Listing.pageSize))]
        var pages: [S3DeletedObjectListing.Page] = []
        var cursor: S3DeletedObjectListing.Cursor?
        var usedCursors = Set<S3DeletedObjectListing.Cursor>()
        for _ in 0..<S3DeletedObjectListing.maximumPages {
            try Task.checkCancellation()
            let reply = try await request("GET", query: query + (cursor?.query ?? []), maximum: S3Listing.maximumBytes)
            guard reply.status == 200 else { throw S3Failure.status(reply.status, listing: true) }
            let batch = try S3DeletedObjectListing.decodePage(reply.body, bucket: target.bucket, prefix: prefix, after: cursor)
            pages.append(batch)
            guard let next = batch.next else { break }
            guard usedCursors.insert(next).inserted else { throw S3Failure.unexpectedReply }
            cursor = next
        }
        let listing = try S3DeletedObjectListing.combine(pages, prefix: prefix)
        return .init(items: listing.rows.map { row in
            .init(id: UUID(), name: row.name, deletedAt: row.deletedAt, previousByteCount: row.earlier?.size,
                  key: row.key, deleteMarker: row.deletion.version, previous: Self.readableDeletedVersion(row.earlier))
        }, isIncomplete: listing.isIncomplete, page: page)
    }

    func bucketVersioning() async throws -> S3BucketVersioning {
        let reply = try await request("GET", query: [.init(name: "versioning", value: "")], maximum: S3BucketVersioning.maximumBytes)
        guard reply.status == 200 else { throw S3Failure.status(reply.status, listing: true) }
        return try S3BucketVersioning.decode(reply.body)
    }

    func bucketPublicAccess() async throws -> S3BucketPublicAccess {
        let reply = try await request("GET", query: [.init(name: "publicAccessBlock", value: "")],
            maximum: S3BucketPublicAccess.maximumBytes)
        if reply.status == 404 { throw S3Failure.bucketPublicAccessNotReported }
        guard reply.status == 200 else { throw S3Failure.status(reply.status) }
        return try S3BucketPublicAccess.decode(reply.body)
    }

    func bucketEncryption() async throws -> S3BucketEncryption {
        let reply = try await request("GET", query: [.init(name: "encryption", value: "")],
            maximum: S3BucketEncryption.maximumBytes)
        if reply.status == 404 { throw S3Failure.bucketEncryptionNotReported }
        guard reply.status == 200 else { throw S3Failure.status(reply.status) }
        return try S3BucketEncryption.decode(reply.body)
    }

    func bucketLifecycle() async throws -> S3BucketLifecycle {
        let reply = try await request("GET", query: [.init(name: "lifecycle", value: "")],
            maximum: S3BucketLifecycle.maximumBytes)
        if reply.status == 404 { throw S3Failure.bucketLifecycleNotReported }
        guard reply.status == 200 else { throw S3Failure.status(reply.status) }
        return try S3BucketLifecycle.decode(reply.body)
    }

    func bucketObjectLock() async throws -> S3BucketObjectLock {
        let reply = try await request("GET", query: [.init(name: "object-lock", value: "")], maximum: S3BucketObjectLock.maximumBytes)
        if reply.status == 404 { throw S3Failure.bucketObjectLockNotReported }
        guard reply.status == 200 else { throw S3Failure.status(reply.status) }
        return try S3BucketObjectLock.decode(reply.body)
    }

    private static func readableDeletedVersion(_ row: S3VersionListing.Entry?) -> ObjectVersion? {
        guard let row, !row.isLatest, !row.isDeleteMarker, row.version != "null", !row.isArchived,
              let size = row.size, size <= S3BucketSession.maximumAmazonDownloadBytes,
              let tag = row.tag, tag.isStrong else { return nil }
        return .init(tag: tag, size: size, version: row.version)
    }

    func readDeletedObject(_ item: S3DeletedObjects.Item, previous: ObjectVersion,
                           confirming current: @MainActor @Sendable () -> Bool) async throws -> Data {
        guard previous.size <= CloudDownloadProducer.maximumBufferedBytes else { throw S3Failure.unsupportedObject }
        guard let version = previous.version, version != "null" else { throw S3Failure.changed }
        try await validateDeletedObject(item, previous: previous, confirming: current)
        let bytes = try await readCheckedBytes(at: item.key, version: previous, query: [.init(name: "versionId", value: version)])
        try await validateDeletedObject(item, previous: previous, confirming: current)
        return bytes
    }

    func receiveDeletedObject(_ item: S3DeletedObjects.Item, previous: ObjectVersion, into spool: ProviderTransferSpool,
        confirming current: @MainActor @Sendable () -> Bool, receivedBytes: (@Sendable (Int, Int) async -> Void)?) async throws {
        guard let version = previous.version, version != "null" else { throw S3Failure.changed }
        try await validateDeletedObject(item, previous: previous, confirming: current)
        try await receiveObject(item.key, version: previous, query: [.init(name: "versionId", value: version)], into: spool,
            confirming: current, receivedBytes: receivedBytes)
        try await validateDeletedObject(item, previous: previous, confirming: current)
    }

    func validateDeletedObject(_ item: S3DeletedObjects.Item, previous: ObjectVersion,
                               confirming current: @MainActor @Sendable () -> Bool) async throws {
        guard target.service == .amazon, previous == item.previous, let version = previous.version, version != "null" else {
            throw S3Failure.changed
        }
        let query: [URLQueryItem] = [.init(name: "versions", value: ""), .init(name: "prefix", value: item.key),
            .init(name: "encoding-type", value: "url"), .init(name: "max-keys", value: String(S3Listing.pageSize))]
        var cursor: String?
        var seen = Set<String>()
        for _ in 0..<S3DeletedObjectListing.maximumPages {
            guard await current() else { throw S3Failure.changed }
            let markers = cursor.map {
                [URLQueryItem(name: "key-marker", value: item.key), .init(name: "version-id-marker", value: $0)]
            } ?? []
            let reply = try await request("GET", query: query + markers, maximum: S3Listing.maximumBytes)
            guard reply.status == 200 else { throw S3Failure.status(reply.status, listing: true) }
            let listed = try S3VersionListing.decode(reply.body, bucket: target.bucket, key: item.key, after: cursor)
            let entries: ArraySlice<S3VersionListing.Entry>
            if cursor == nil {
                guard let marker = listed.entries.first, marker.isLatest, marker.isDeleteMarker,
                      marker.version == item.deleteMarker, marker.date == item.deletedAt else { throw S3Failure.changed }
                seen.insert(marker.version)
                entries = listed.entries.dropFirst()
            } else { entries = listed.entries[...] }
            guard entries.allSatisfy({ !$0.isLatest && seen.insert($0.version).inserted }), await current()
            else { throw S3Failure.changed }
            if let candidate = entries.first(where: { !$0.isDeleteMarker }) {
                guard Self.readableDeletedVersion(candidate) == previous else { throw S3Failure.changed }
                return
            }
            guard let next = listed.nextVersion else { break }
            cursor = next
        }
        throw S3Failure.changed
    }

    func readEarlier(_ version: ObjectVersion, from history: S3VersionHistory, within maximum: Int) async throws -> Data {
        let (key, query) = try await checkedEarlierRoute(version, from: history, within: maximum)
        let bytes = try await readCheckedBytes(at: key, version: version, query: query)
        try await validateCurrentVersion(history)
        return bytes
    }

    func validateEarlier(_ version: ObjectVersion, from history: S3VersionHistory, within maximum: Int) async throws {
        _ = try await checkedEarlierRoute(version, from: history, within: maximum)
        try await validateCurrentVersion(history)
    }

    func receiveEarlier(_ version: ObjectVersion, from history: S3VersionHistory, into spool: ProviderTransferSpool,
        confirming current: @MainActor @Sendable () -> Bool, receivedBytes: (@Sendable (Int, Int) async -> Void)?) async throws {
        guard target.service == .amazon, await current() else { throw S3Failure.changed }
        let (key, query) = try await checkedEarlierRoute(version, from: history, within: S3BucketSession.maximumAmazonDownloadBytes)
        try await receiveObject(key, version: version, query: query, into: spool, confirming: current, receivedBytes: receivedBytes)
        try await validateCurrentVersion(history)
    }

    private func checkedEarlierRoute(_ version: ObjectVersion, from history: S3VersionHistory, within maximum: Int) async throws
        -> (key: String, query: [URLQueryItem]) {
        guard version.size <= maximum, let versionID = version.version, versionID != "null" else { throw S3Failure.unsupportedObject }
        let (key, current) = try await observeVersion(history.item, within: S3BucketSession.maximumAmazonDownloadBytes)
        guard current == history.current else { throw S3Failure.changed }
        let query = [URLQueryItem(name: "versionId", value: versionID)]
        let head = try await request("HEAD", objectKey: key, query: query, tag: version.tag, maximum: 0)
        guard head.status == 200 else { throw S3Failure.status(head.status) }
        guard head.body.isEmpty, ObjectVersion(head) == version else { throw S3Failure.changed }
        return (key, query)
    }

    private func validateCurrentVersion(_ history: S3VersionHistory) async throws {
        guard try await observeVersion(history.item, within: S3BucketSession.maximumAmazonDownloadBytes).version == history.current
        else { throw S3Failure.changed }
    }

    fileprivate func receiveObject(_ key: String, version: ObjectVersion, query: [URLQueryItem] = [], into spool: ProviderTransferSpool,
        confirming current: @MainActor @Sendable () -> Bool, receivedBytes: (@Sendable (Int, Int) async -> Void)?) async throws {
        guard (Int64(CloudDownloadProducer.maximumBufferedBytes) + 1...Int64(S3BucketSession.maximumAmazonDownloadBytes)).contains(version.size),
              await current() else { throw S3Failure.changed }
        let length = Int(version.size)
        let get = try signedRequest("GET", objectKey: key, query: query, tag: version.tag)
        try await receive(get, length, { reply in
            guard reply.status == 200 else { throw S3Failure.status(reply.status) }
            guard ObjectVersion(reply) == version else { throw S3Failure.changed }
        }, { chunk, offset in
            try await spool.append(chunk, offset: offset)
            let received = offset + chunk.count
            if received == length || received >> 20 != offset >> 20 {
                guard await current() else { throw S3Failure.changed }
                await receivedBytes?(received, length)
            }
        })
        guard await current() else { throw S3Failure.changed }
        let after = try await request("HEAD", objectKey: key, query: query, tag: version.tag, maximum: 0)
        guard after.status == 200 else { throw S3Failure.status(after.status) }
        guard after.body.isEmpty, ObjectVersion(after) == version else { throw S3Failure.changed }
    }

    struct CreatedFolder: Sendable {
        let intent: S3UploadIntent
        let version: ObjectVersion
    }

    struct Publication: Sendable {
        let outcome: S3UploadOutcome
        let folder: CreatedFolder?

        init(_ outcome: S3UploadOutcome, folder: CreatedFolder? = nil) {
            self.outcome = outcome
            self.folder = folder
        }
    }

    func put(_ intent: S3UploadIntent, bytes: Data) async throws -> Publication {
        guard intent.account == uploadBinding, !intent.isStagedUpload, bytes.count == intent.byteCount else { throw S3Failure.changed }
        guard !target.allowsCloudflareNewFiles || intent.isCloudflareFile else { throw S3Failure.cloudflareUploadSize }
        let key = try uploadKey(named: intent.name, under: intent.parent, emptyItem: intent.emptyItem)
        var headers = putHeaders(intent)
        if target.allowsCloudflareNewFiles {
            headers.removeValue(forKey: "x-amz-checksum-sha256")
            headers["content-md5"] = Data(Insecure.MD5.hash(data: bytes)).base64EncodedString()
        }
        let response = try await request("PUT", objectKey: key, maximum: 0, body: bytes, adding: headers)
        return try await checkedPut(response, intent: intent, key: key)
    }

    struct PreparedStagedPut: Sendable {
        let intent: S3UploadIntent
        let key: String
        let request: URLRequest
        let input: ProviderStagedUploadInput
        let progress: S3UploadProgressHandler?
    }

    func preparePut(_ intent: S3UploadIntent, body: ProviderStagedTransferBody, progress: S3UploadProgressHandler?) throws -> PreparedStagedPut {
        guard target.service == .amazon, target.expectedBucketOwner != nil, intent.account == uploadBinding, intent.isStagedUpload,
              intent.emptyItem == nil, body.length == intent.byteCount, body.digest == intent.digest else { throw S3Failure.changed }
        let key = try uploadKey(named: intent.name, under: intent.parent)
        var headers = putHeaders(intent)
        headers["content-length"] = String(intent.byteCount)
        var request = try signedRequest("PUT", objectKey: key, query: [], tag: nil, bodyDigest: body.digest, adding: headers)
        let reporting: ProviderStagedUploadInput.Progress? = if let progress {
            { sent, total in progress(.transmitting(sent, total: total)) }
        } else { nil }
        let input = try ProviderStagedUploadInput(body, unavailable: S3Failure.uploadStagingUnavailable, progress: reporting)
        request.httpBodyStream = try input.stream()
        return .init(intent: intent, key: key, request: request, input: input, progress: progress)
    }

    func put(_ staged: PreparedStagedPut) async throws -> Publication {
        let response = try await send(staged.request, 0, staged.input)
        try Task.checkCancellation()
        if response.status == 200 { await staged.progress?(.verifying(total: staged.intent.byteCount)) }
        return try await checkedPut(response, intent: staged.intent, key: staged.key)
    }

    private func putHeaders(_ intent: S3UploadIntent) -> [String: String] {
        ["content-type": intent.emptyItem == .textFile ? "text/plain;charset=utf-8" : "application/octet-stream",
         "if-none-match": "*", S3UploadIntent.markerHeader: intent.marker, "x-amz-checksum-sha256": intent.digest.base64EncodedString()]
    }

    private func checkedPut(_ response: BoundedProviderHTTPS.Reply, intent: S3UploadIntent, key: String) async throws -> Publication {
        if response.status == 412 {
            // A transport may lose a prior success before returning this
            // response. A matching marker still needs independent readback.
            let observed = try await request("HEAD", objectKey: key, maximum: 0)
            guard observed.status == 200, observed.body.isEmpty, let version = ObjectVersion(observed) else { return .init(.needsReview) }
            if observed.headers[S3UploadIntent.markerHeader] == intent.marker {
                return try await verifyPut(intent, at: key, tag: version.tag, version: version.version)
            }
            return .init(.nameInUse)
        }
        guard response.status == 200, response.body.isEmpty,
              let offered = response.headers["ETag"], let tag = WebDAVETag(offered), tag.isStrong,
              response.headers["x-amz-checksum-sha256"].map({ $0 == intent.digest.base64EncodedString() }) ?? !intent.isStagedUpload
        else { return .init(.needsReview) }
        let version = response.headers["x-amz-version-id"]
        guard ObjectVersion.acceptsVersion(version) else { return .init(.needsReview) }
        return try await verifyPut(intent, at: key, tag: tag, version: version)
    }

    private func verifyPut(_ intent: S3UploadIntent, at key: String, tag: WebDAVETag, version: String?) async throws -> Publication {
        guard try await check(intent, requiring: tag, version: version) == .matchingObject else { return .init(.needsReview) }
        guard intent.emptyItem == .folder else { return .init(.created) }
        let scope = try await listing(prefix: key, after: nil, grouped: false)
        guard scope.continuation == nil, scope.objects.count == 1, let marker = scope.objects.first, marker.size == 0,
              marker.key.utf8.elementsEqual(key.utf8), marker.tag == tag else { return .init(.needsReview) }
        let folder = CreatedFolder(intent: intent, version: .init(tag: tag, size: 0, version: version))
        guard try await sameFolderMarker(folder, at: key) else { return .init(.needsReview) }
        return .init(.created, folder: folder)
    }

    func requireSameNewFolder(_ folder: CreatedFolder, for location: S3BucketLocation) async throws {
        let intent = folder.intent
        guard intent.account == uploadBinding, location.connectionID == connectionID, location.bucketName == target.bucket,
              intent.emptyItem == .folder,
              location.components.map({ Data($0.utf8) }) == (intent.parent + [intent.name]).map({ Data($0.utf8) })
        else { throw S3Failure.changed }
        let key = try uploadKey(named: intent.name, under: intent.parent, emptyItem: .folder)
        guard try await sameFolderMarker(folder, at: key) else { throw S3Failure.changed }
    }

    private func sameFolderMarker(_ folder: CreatedFolder, at key: String) async throws -> Bool {
        let head = try await request("HEAD", objectKey: key, tag: folder.version.tag, maximum: 0)
        return head.status == 200 && head.body.isEmpty && ObjectVersion(head) == folder.version
            && head.headers[S3UploadIntent.markerHeader] == folder.intent.marker
    }

    func copy(_ intent: S3UploadIntent, from object: S3BucketItem, version: ObjectVersion,
              under sourceParent: [String]) async throws -> S3UploadOutcome {
        let parent = S3BucketTarget.prefix(target.root + sourceParent)
        let key = try uploadKey(named: intent.name, under: intent.parent)
        let checkedByChecksum = intent.usesServerChecksum
        guard target.service == .amazon, let owner = target.expectedBucketOwner, intent.account == uploadBinding, intent.emptyItem == nil,
              checkedByChecksum ? object.canDuplicateWithServerChecksum && version.hasStableVersion : object.canDuplicate,
              let sourceKey = object.key, sourceKey.utf8.elementsEqual((parent + object.name).utf8),
              object.tag == version.tag, object.byteCount == version.size, version.size == intent.byteCount,
              !sourceKey.utf8.elementsEqual(key.utf8) else { throw S3Failure.changed }
        let versionQuery = version.version.map { "?versionId=" + S3SignatureV4.encode($0) } ?? ""
        let encodedSource = "/" + target.bucket + "/" + S3SignatureV4.encode(sourceKey, keepingSlashes: true) + versionQuery
        var headers = [
            "if-none-match": "*", "x-amz-copy-source": encodedSource, "x-amz-copy-source-if-match": version.tag.value,
            "x-amz-source-expected-bucket-owner": owner, "x-amz-metadata-directive": "REPLACE", "x-amz-tagging-directive": "REPLACE",
            "x-amz-object-annotation-directive": "EXCLUDE", "content-type": "application/octet-stream",
            S3UploadIntent.markerHeader: intent.marker,
        ]
        if checkedByChecksum { headers["x-amz-checksum-algorithm"] = "SHA256" }
        let response = try await request("PUT", objectKey: key, maximum: S3CopyResult.maximumBytes, adding: headers)
        // HTTP 200 can carry an embedded CopyObject error. Require the
        // success document and independently verify the named new object.
        guard response.status == 200, let tag = try? S3CopyResult.tag(in: response.body),
              response.headers["x-amz-copy-source-version-id"] == version.version else { return .needsReview }
        let destinationVersion = response.headers["x-amz-version-id"]
        guard ObjectVersion.acceptsVersion(destinationVersion),
              !checkedByChecksum || destinationVersion.map({ $0 != "null" }) == true,
              try await check(intent, requiring: tag, version: destinationVersion) == .matchingObject else { return .needsReview }
        if checkedByChecksum {
            let confirmed = try await observeServerCopyVersion(object)
            guard confirmed.version == version, confirmed.sha256 == intent.digest,
                  try await check(intent, requiring: tag, version: destinationVersion) == .matchingObject else { return .needsReview }
        } else {
            guard try await observeVersion(object, within: S3UploadSource.maximumBytes).version == version else { return .needsReview }
        }
        return .created
    }

    func check(_ intent: S3UploadIntent, requiring tag: WebDAVETag? = nil, version expectedVersion: String? = nil) async throws -> S3UploadStatus {
        guard intent.account == uploadBinding else { throw S3Failure.changed }
        guard !target.allowsCloudflareNewFiles || intent.isCloudflareFile else { throw S3Failure.changed }
        let key = try uploadKey(named: intent.name, under: intent.parent, emptyItem: intent.emptyItem)
        let verifyChecksum = intent.usesServerChecksum || intent.isStagedUpload
        let before = try await request("HEAD", objectKey: key, tag: tag, maximum: 0, adding: verifyChecksum ? Self.checksumReadHeaders : [:])
        if before.status == 404 { return .missingObject }
        if before.status == 412 { return .differentObject }
        guard before.status == 200 else { throw S3Failure.status(before.status) }
        guard before.body.isEmpty, let version = ObjectVersion(before), version.size == intent.byteCount,
              before.headers[S3UploadIntent.markerHeader] == intent.marker,
              tag.map({ $0 == version.tag && expectedVersion == version.version }) != false else { return .differentObject }
        if verifyChecksum {
            return (!intent.usesServerChecksum || version.hasStableVersion) && Self.fullObjectSHA256(in: before) == intent.digest
                ? .matchingObject : .differentObject
        }
        do {
            let bytes = try await readCheckedBytes(at: key, version: version, marker: intent.marker)
            return Data(SHA256.hash(data: bytes)) == intent.digest ? .matchingObject : .differentObject
        } catch S3Failure.changed { return .differentObject }
    }

    fileprivate func readCheckedBytes(at key: String, version: ObjectVersion, marker: String? = nil, query: [URLQueryItem] = []) async throws -> Data {
        func matches(_ reply: BoundedProviderHTTPS.Reply) -> Bool {
            ObjectVersion(reply) == version && marker.map { reply.headers[S3UploadIntent.markerHeader] == $0 } != false
        }
        let selected = try await request("GET", objectKey: key, query: query, tag: version.tag, maximum: Int(version.size))
        guard selected.status == 200 else { throw S3Failure.status(selected.status) }
        guard matches(selected), selected.body.count == version.size else { throw S3Failure.changed }
        let after = try await request("HEAD", objectKey: key, query: query, tag: version.tag, maximum: 0)
        guard after.status == 200 else { throw S3Failure.status(after.status) }
        guard after.body.isEmpty, matches(after) else { throw S3Failure.changed }
        return selected.body
    }

    private func request(_ method: String, objectKey: String? = nil, query: [URLQueryItem] = [],
                         tag: WebDAVETag? = nil, maximum: Int, body: Data? = nil,
                         adding extraHeaders: [String: String] = [:]) async throws -> BoundedProviderHTTPS.Reply {
        let request = try signedRequest(method, objectKey: objectKey, query: query, tag: tag, body: body, adding: extraHeaders)
        let response = try await send(request, maximum, nil)
        try Task.checkCancellation()
        return response
    }

    private func signedRequest(_ method: String, objectKey: String?, query: [URLQueryItem], tag: WebDAVETag?,
                               body: Data? = nil, bodyDigest: Data? = nil, adding extraHeaders: [String: String] = [:]) throws -> URLRequest {
        try Task.checkCancellation()
        guard permitsNewObjects || method == "GET" || method == "HEAD" else { throw S3Failure.uploadUnavailable }
        let route = try target.url(objectKey: objectKey, query: query)
        var headers = extraHeaders
        headers["accept-encoding"] = "identity"
        headers["if-match"] = tag?.value
        headers["x-amz-expected-bucket-owner"] = target.expectedBucketOwner
        return try S3SignatureV4.sign(method, url: route.url, host: route.host, region: target.region, access: access,
                                     headers: headers, body: body, bodyDigest: bodyDigest, now: Date())
    }
}
