import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import ExplorerCore
import FileOperations
import Foundation

/// The same signed route may reopen in its original tab. The key secret and
/// session token are deliberately absent from this in-memory witness.
@_spi(ApplicationOwnership)
public struct S3ReconnectIdentity: Equatable, Sendable, CustomReflectable {
    public let target: S3BucketTarget
    public let permitsNewObjects: Bool
    let keyHash: Data
    let scalewayProject: ScalewayProjectScope?
    public var scalewayProjectID: UUID? { scalewayProject?.id }

    /// Reopening a disconnected Scaleway project retains its route and drops file-creation authority.
    public func permitsReadOnlyScalewayReconnect(to candidate: Self) -> Bool {
        guard let prior = scalewayProject, let current = candidate.scalewayProject, prior.id == current.id,
              !candidate.permitsNewObjects, !current.permitsFileCreation else { return false }
        return keyHash == candidate.keyHash && target == candidate.target
            && target.firstPrefix.utf8.elementsEqual(candidate.target.firstPrefix.utf8)
    }

    init(target: S3BucketTarget, key: S3AccessKey, permitsNewObjects: Bool,
                     scalewayProject: ScalewayProjectScope?) {
        self.target = target
        self.permitsNewObjects = permitsNewObjects
        self.scalewayProject = scalewayProject
        keyHash = Data(SHA256.hash(data: Data(key.id.utf8)))
    }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3BucketItem: Identifiable, Sendable, CustomReflectable {
    struct SearchMatch: Sendable {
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
    let key: String?
    let tag: WebDAVETag?
    let isArchived: Bool
    public internal(set) var containingPath: String? = nil
    var searchMatch: SearchMatch? = nil
    var isAmazonObject = false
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

        init(restore: String?, now: Date) {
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

        var isAvailable: Bool {
            if case .restored(let until) = self { return until > .now }
            return false
        }
    }

    public let availability: Availability
    let page: UUID
    let item: UUID
    let version: S3BucketClient.ObjectVersion
    let storageClass: String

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
    let page: UUID
    let item: UUID
    let version: S3BucketClient.ObjectVersion
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3EditorDraft: Sendable, CustomReflectable {
    public let contents: TextDocumentValue
    public var name: String { item.name }
    let item: S3BucketItem
    let version: S3BucketClient.ObjectVersion
    let folder: S3BucketLocation
    let account: S3ReconnectIdentity
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3NextcloudCopySource: Sendable, CustomReflectable {
    let session: S3BucketSession
    let page: S3BucketPage
    let item: S3BucketItem
    let version: S3BucketClient.ObjectVersion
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
    let session: S3BucketSession
    let page: S3BucketPage
    let item: S3BucketItem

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
        let version: S3BucketClient.ObjectVersion?
        let supportsObjectCopy: Bool
        public var canDownload: Bool { version != nil }
        public var canCopyToNewObject: Bool {
            supportsObjectCopy && version.map { (1...Int64(S3UploadSource.maximumBytes)).contains($0.size) } == true
        }
        public var requiresDownloadStaging: Bool { version.map { $0.size > CloudDownloadProducer.maximumBufferedBytes } == true }
        public var canReadText: Bool { version.map { $0.size <= S3BucketSession.maximumTextBytes } == true }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let entries: [Entry]
    public let isIncomplete: Bool
    public let canCompareCurrentText: Bool
    public var glacierArchiveCount: Int {
        service == .amazon ? entries.count { $0.storageClass?.isGlacierArchive == true } : 0
    }
    let hasPromotionVersionShape: Bool

    /// A cheap offer hint from the displayed version snapshot.
    public func canOfferEarlierTextPromotion(_ id: UUID) -> Bool {
        hasPromotionVersionShape && entries.count == 1 && entries.first?.id == id
    }
    let service: S3ObjectStorageService
    let page: UUID
    let item: S3BucketItem
    let current: S3BucketClient.ObjectVersion
    let currentStorageClass: S3VersionStorageClass?
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3DeletedObjects: Sendable, CustomReflectable {
    public struct Item: Identifiable, Sendable, CustomReflectable {
        public let id: UUID
        public let name: String
        public let deletedAt: Date
        public let previousByteCount: Int64?
        let key: String
        let deleteMarker: String
        let previous: S3BucketClient.ObjectVersion?
        public var canDownloadCopy: Bool { previous != nil }
        public var canSaveNewCopy: Bool { previous.map { (1...Int64(S3UploadSource.maximumBytes)).contains($0.size) } == true }
        public var requiresDownloadStaging: Bool { previous.map { $0.size > CloudDownloadProducer.maximumBufferedBytes } == true }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let items: [Item]
    public let isIncomplete: Bool
    let page: UUID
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
    public let permitsR2OriginalTextSave: Bool
    public let permitsAWSVersionPromotion: Bool
    public let permitsAWSOriginalTextSave: Bool
    let hasObjectsInPrefix: Bool
    public var canReviewEarlierTextPromotions: Bool {
        service == .amazon && folder.nameSearch == nil && reconnectIdentity.target.expectedBucketOwner != nil
    }
    public var canUpload: Bool { canReviewUploads && !isIncomplete }
    public var canReviewScalewayUploads: Bool {
        service == .scaleway && reconnectIdentity.scalewayProject != nil && folder.nameSearch == nil
    }
    public var canUploadScalewayFile: Bool {
        canReviewScalewayUploads && reconnectIdentity.scalewayProject?.permitsFileCreation == true
            && !isIncomplete && (folder.isRoot || hasObjectsInPrefix)
    }
    public var canBrowseScalewayVersions: Bool {
        #if DEBUG
        canReviewScalewayUploads
        #else
        false
        #endif
    }
    public func canCreate(_ item: S3EmptyItemKind) -> Bool {
        if service == .scaleway { return item == .textFile && canUploadScalewayFile }
        return canUpload && (service == .amazon || service == .cloudflare)
    }
    public var canUploadLocalFolder: Bool { service == .amazon && canUpload }
    public func canDuplicate(_ item: S3BucketItem) -> Bool {
        if service == .scaleway {
            guard canUploadScalewayFile, let listed = items.first(where: { $0.id == item.id }), listed.canDownload,
                  let bytes = listed.byteCount else { return false }
            return (1...Int64(S3BucketSession.maximumScalewayUploadBytes)).contains(bytes)
        }
        return canUpload && canProvidePaneCopy(item)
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
        reconnectIdentity.scalewayProject == nil && folder.nameSearch == nil
            && !isIncomplete && (folder.isRoot || hasObjectsInPrefix)
    }
    public var canReviewDeletedObjects: Bool { service == .amazon && folder.nameSearch == nil }
    public var canReviewArchiveRestores: Bool {
        service == .amazon && folder.nameSearch == nil && reconnectIdentity.target.expectedBucketOwner != nil
    }
    public var canCheckBucketSettings: Bool {
        service == .amazon && prefix.isEmpty && folder.nameSearch == nil && !folder.bucketName.hasSuffix("--x-s3")
    }
    public var canCheckWasabiCompliance: Bool { service == .wasabi && folder.isRoot && prefix.isEmpty }
    public var canCheckBackblazeLifecycle: Bool {
        #if DEBUG
        service == .backblaze && folder.isRoot && folder.nameSearch == nil && prefix.isEmpty
        #else
        false
        #endif
    }
    public var canCheckScalewayVersioning: Bool {
        #if DEBUG
        service == .scaleway && reconnectIdentity.scalewayProjectID != nil
            && folder.isRoot && folder.nameSearch == nil && prefix.isEmpty
        #else
        false
        #endif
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
    func storageAddress(_ key: String) -> String {
        "s3://\(folder.bucketName)/" + S3SignatureV4.encode(key, keepingSlashes: true)
    }
    public func representsFolder(_ location: S3BucketLocation) -> Bool {
        let displayed = folder
        return displayed.nameSearch == nil && location.nameSearch == nil && displayed.bucketName == location.bucketName
            && displayed.components.map({ Data($0.utf8) }) == location.components.map({ Data($0.utf8) })
    }
    public func canDownloadFolder(_ item: S3BucketItem) -> Bool { folderDownloadTarget(item.id) != nil }

    func folderDownloadTarget(_ id: UUID) -> S3BucketLocation? {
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
    func original(for draft: S3EditorDraft) -> S3BucketItem? {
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
    let page: UUID
    let item: UUID
    let folder: S3BucketLocation
    let inventory: S3DownloadTreeSnapshot
    let versions: [S3BucketClient.ObjectVersion]
    public var name: String { folder.name }
    public var fileCount: Int { inventory.manifest.files }
    public var folderCount: Int { inventory.manifest.folders }
    public var logicalBytes: Int64 { Int64(inventory.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct S3DownloadTreeSnapshot: Equatable, Sendable {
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

