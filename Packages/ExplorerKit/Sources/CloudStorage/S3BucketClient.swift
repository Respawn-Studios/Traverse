import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import ExplorerCore
import FileOperations
import Foundation

/// The same signed route may reopen in its original tab. The key secret and

struct S3BucketClient: Sendable {
    enum ResponseProjection: Equatable, Sendable {
        case ordinary, earlierTextMetadata, configurationAbsence, awsOriginalTextMetadata, awsOriginalTextWrite
    }
    typealias Transport = @Sendable (URLRequest, Int, ProviderStagedUploadInput?, ResponseProjection) async throws -> BoundedProviderHTTPS.Reply
    typealias Stream = @Sendable (URLRequest, Int, @Sendable (BoundedProviderHTTPS.Reply) throws -> Void,
                                 @Sendable (Data, Int) async throws -> Void) async throws -> Void
    static let replyHeaders = ["ETag", "Content-Length", "Content-Range", "Content-Encoding", "x-amz-version-id",
        "x-amz-delete-marker", "x-amz-checksum-sha256", "x-amz-copy-source-version-id", "x-amz-storage-class", "x-amz-restore",
        "x-amz-checksum-type", "x-amz-archive-status", "x-amz-request-charged", "x-backblaze-live-read-enabled",
        S3UploadIntent.markerHeader]
        + S3ObjectLockStatus.replyHeaders
    static let r2MetadataHeaders = ["Content-Type", "Last-Modified", R2OriginalTextMetadata.writeIDHeader]

    struct Label: Hashable { let name: String; let isFolder: Bool }

    struct ObjectVersion: Equatable, Sendable {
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

    struct ServerCopyVersion: Equatable, Sendable {
        let version: ObjectVersion
        let sha256: Data
    }

    static let checksumReadHeaders = ["x-amz-checksum-mode": "ENABLED"]

    static func fullObjectSHA256(in response: BoundedProviderHTTPS.Reply) -> Data? {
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
    let permitsR2OriginalTextSave: Bool
    let scalewayProject: ScalewayProjectScope?
    let permitsAWSVersionPromotion: Bool
    let permitsAWSOriginalTextSave: Bool
    let connectionID = UUID()

    init(target: S3BucketTarget, access: S3AccessKey, permitsNewObjects: Bool, allowsArchiveRestoreRequests: Bool,
         send: @escaping Transport, receive: @escaping Stream, permitsR2OriginalTextSave: Bool = false,
         scalewayProject: ScalewayProjectScope? = nil, permitsAWSVersionPromotion: Bool = false, permitsAWSOriginalTextSave: Bool = false) {
        self.target = target; self.access = access; self.permitsNewObjects = permitsNewObjects
        self.allowsArchiveRestoreRequests = allowsArchiveRestoreRequests
        self.send = send; self.receive = receive; self.permitsR2OriginalTextSave = permitsR2OriginalTextSave
        self.scalewayProject = scalewayProject
        self.permitsAWSVersionPromotion = permitsAWSVersionPromotion
        self.permitsAWSOriginalTextSave = permitsAWSOriginalTextSave
    }
    var root: S3BucketLocation { .init(connectionID: connectionID, bucketName: target.bucket, service: target.service, components: []) }
    var reconnectIdentity: S3ReconnectIdentity {
        .init(target: target, key: access, permitsNewObjects: permitsNewObjects, scalewayProject: scalewayProject)
    }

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

    func uploadKey(named name: String, under parent: [String], emptyItem: S3EmptyItemKind? = nil) throws -> String {
        guard permitsNewObjects, target.expectedBucketOwner != nil || target.allowsCloudflareNewFiles
        else { throw S3Failure.invalidUploadName }
        return try newObjectKey(named: name, under: parent, emptyItem: emptyItem)
    }

    func newObjectKey(named name: String, under parent: [String], emptyItem: S3EmptyItemKind? = nil) throws -> String {
        let components = target.root + parent
        let key = S3BucketTarget.prefix(components) + name + (emptyItem?.suffix ?? "")
        guard S3UploadIntent.acceptsName(name),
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
            permitsR2OriginalTextSave: permitsR2OriginalTextSave, permitsAWSVersionPromotion: permitsAWSVersionPromotion,
            permitsAWSOriginalTextSave: permitsAWSOriginalTextSave,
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
            prefix: prefix, canReviewUploads: false, allowsArchiveRestoreRequests: false,
            permitsR2OriginalTextSave: false, permitsAWSVersionPromotion: false, permitsAWSOriginalTextSave: false, hasObjectsInPrefix: false)
    }

    func listingPrefix(for folder: S3BucketLocation) throws -> String {
        let components = target.root + folder.components
        let prefix = S3BucketTarget.prefix(components)
        guard folder.connectionID == connectionID, folder.bucketName == target.bucket, folder.service == target.service, folder.nameSearch == nil,
              components.count <= 32, components.allSatisfy(S3BucketTarget.validComponent), prefix.utf8.count <= 1_024
        else { throw S3Failure.changed }
        return prefix
    }

    func path(to folder: S3BucketLocation) -> [S3BucketLocation] {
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

    func listing(prefix: String, after cursor: String?, grouped: Bool, maximumKeys: Int = S3Listing.pageSize,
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

    func observeListedVersion(_ object: S3BucketItem) async throws -> (key: String, version: ObjectVersion) {
        let head = try await observeListedHead(object)
        return (head.key, head.version)
    }

    func observeListedHead(_ object: S3BucketItem, forBackblazeHistory: Bool = false)
        async throws -> (key: String, version: ObjectVersion, headers: [String: String]) {
        guard let key = object.key, let tag = object.tag, tag.isStrong, let size = object.byteCount
        else { throw S3Failure.unsupportedObject }
        let before = try await request("HEAD", objectKey: key, tag: forBackblazeHistory ? nil : tag, maximum: 0)
        guard before.status == 200 else { throw S3Failure.status(before.status) }
        let observed = forBackblazeHistory ? Self.backblazeVersion(before) : ObjectVersion(before)
        guard before.body.isEmpty, let version = observed, version.tag == tag, version.size == size else { throw S3Failure.changed }
        return (key, version, before.headers)
    }

    static func backblazeVersion(_ reply: BoundedProviderHTTPS.Reply) -> ObjectVersion? {
        guard reply.headers["x-backblaze-live-read-enabled"].map({ $0.lowercased() == "false" }) != false,
              let version = ObjectVersion(reply), let id = version.version, id.lowercased() != "null" else { return nil }
        return version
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
        let response = try await send(request, 4 << 10, nil, .ordinary)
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

    var versionHistoryMaximumBytes: Int {
        target.service == .amazon ? S3BucketSession.maximumAmazonDownloadBytes : CloudDownloadProducer.maximumBufferedBytes
    }

    func observeHistoryCurrent(_ item: S3BucketItem) async throws -> (key: String, version: ObjectVersion) {
        if target.service == .backblaze {
            guard item.canDownload else { throw S3Failure.unsupportedObject }
            let observed = try await observeListedHead(item, forBackblazeHistory: true)
            return (observed.key, observed.version)
        }
        if target.service == .scaleway {
            try await requireScalewayProjectBucket()
            let observed = try await observeVersion(item, within: versionHistoryMaximumBytes)
            guard observed.version.version.map(Self.isScalewayNumberedVersion) == true
            else { throw S3Failure.versionHistoryUnavailable }
            return observed
        }
        return try await observeVersion(item, within: versionHistoryMaximumBytes)
    }

    func versionHistory(for item: S3BucketItem, page: UUID) async throws -> S3VersionHistory {
        let aws = target.service == .amazon
        let scaleway = target.service == .scaleway
        #if DEBUG
        guard aws || target.service == .backblaze || target.service == .digitalOcean || target.service == .wasabi
            || scaleway && scalewayProject != nil
        else { throw S3Failure.versionHistoryUnavailable }
        #else
        guard aws else { throw S3Failure.versionHistoryUnavailable }
        #endif
        let maximum = versionHistoryMaximumBytes
        let (key, current) = try await observeHistoryCurrent(item)
        guard let currentID = current.version, currentID != "null",
              target.service != .digitalOcean && target.service != .wasabi || currentID.lowercased() != "null"
        else { throw S3Failure.versionHistoryUnavailable }
        let base = historyListQuery(for: key, maximumRows: S3Listing.pageSize)
        var cursor: String?, cursors = Set<String>(), observed = Set<String>()
        var entries: [S3VersionHistory.Entry] = [], omitted = false, verifiedCurrent = false
        var standardNumberedVersions = 0
        var currentStorageClass: S3VersionStorageClass?
        var canCompareCurrentText = item.canReadText
        for index in 0..<4 {
            let query = base + (cursor.map { [.init(name: "key-marker", value: key), .init(name: "version-id-marker", value: $0)] } ?? [])
            let reply = try await request("GET", query: query, maximum: S3Listing.maximumBytes)
            guard reply.status == 200 else { throw S3Failure.status(reply.status, listing: true) }
            let listing = try S3VersionListing.decode(reply.body, bucket: target.bucket, key: key, after: cursor,
                requiringCursorEcho: !aws)
            for row in listing.entries {
                guard observed.insert(row.version).inserted else { throw S3Failure.unexpectedReply }
                if aws, !row.isDeleteMarker, row.storageClass == .standard, S3EarlierTextPromotionVersion.numbered(row.version) {
                    standardNumberedVersions += 1
                }
                if row.isLatest {
                    guard index == 0, !verifiedCurrent, !row.isDeleteMarker, row.version == currentID,
                          row.size == current.size, row.tag == current.tag else { throw S3Failure.changed }
                    verifiedCurrent = true
                    currentStorageClass = row.storageClass
                    canCompareCurrentText = canCompareCurrentText && (aws || supportsListedVersionRead(row))
                    continue
                }
                guard !row.isDeleteMarker else { continue }
                guard let timestamp = row.date else { omitted = true; continue }
                let version: ObjectVersion?
                if supportsListedVersionRead(row), let size = row.size, size <= maximum, let tag = row.tag, tag.isStrong {
                    version = .init(tag: tag, size: size, version: row.version)
                } else { version = nil }
                let storageClass = aws || row.storageClass == .standard ? row.storageClass : nil
                entries.append(.init(id: UUID(), timestamp: timestamp, byteCount: row.size,
                    storageClass: storageClass, version: version, supportsObjectCopy: aws || scaleway && scalewayProject?.permitsFileCreation == true))
            }
            guard verifiedCurrent else { throw S3Failure.changed }
            cursor = listing.nextVersion
            guard let cursor else { break }
            guard cursors.insert(cursor).inserted else { throw S3Failure.unexpectedReply }
        }
        guard try await observeHistoryCurrent(item).version == current else { throw S3Failure.changed }
        let complete = !omitted && cursor == nil
        let hasPromotionVersionShape = aws && complete && observed.count == 2 && standardNumberedVersions == 2
            && item.canReadText && entries.count == 1 && entries.first?.canReadText == true
            && entries.first?.version?.tag != current.tag
        return .init(entries: entries.sorted { $0.timestamp > $1.timestamp }, isIncomplete: !complete,
                     canCompareCurrentText: canCompareCurrentText, hasPromotionVersionShape: hasPromotionVersionShape,
                     service: target.service, page: page, item: item, current: current, currentStorageClass: currentStorageClass)
    }

    func supportsListedVersionRead(_ row: S3VersionListing.Entry) -> Bool {
        switch target.service {
        case .amazon: !row.isArchived && row.version != "null"
        case .backblaze: row.supportsBackblazeVersionRead && row.version.lowercased() != "null"
        case .digitalOcean, .wasabi: row.storageClass == .standard && row.version.lowercased() != "null"
        case .scaleway: row.storageClass == .standard && Self.isScalewayNumberedVersion(row.version)
        default: false
        }
    }

    func historyListQuery(for key: String, maximumRows: Int) -> [URLQueryItem] {
        [.init(name: "versions", value: ""), .init(name: "prefix", value: key),
         .init(name: "encoding-type", value: "url"), .init(name: "max-keys", value: String(maximumRows))]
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

    func readScalewayBucketVersioning(confirming current: @MainActor @Sendable () -> Bool) async throws
        -> ScalewayBucketVersioning {
        do {
            guard await current() else { throw S3Failure.changed }
            try await requireScalewayProjectBucket()
            guard await current() else { throw S3Failure.changed }
            let reply = try await request("GET", query: [.init(name: "versioning", value: "")],
                maximum: ScalewayBucketVersioning.maximumBytes)
            let report = try ScalewayBucketVersioning.decode(reply, region: target.region, bucket: target.bucket)
            if report != .unreported {
                guard await current() else { throw S3Failure.changed }
                try await requireScalewayProjectBucket()
            }
            return report
        } catch let failure as S3Failure where failure != .changed {
            return .unreported
        }
    }

    func wasabiBucketCompliance() async throws -> WasabiBucketCompliance {
        guard target.service == .wasabi, target.root.isEmpty else { throw WasabiBucketComplianceFailure.unavailable }
        let reply = try await request("GET", query: [.init(name: "compliance", value: "")],
            maximum: WasabiBucketCompliance.maximumBytes)
        if reply.status == 404 { throw WasabiBucketComplianceFailure.notReported }
        guard reply.status == 200 else { throw S3Failure.status(reply.status, listing: true) }
        return try WasabiBucketCompliance.decode(reply.body)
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

    func backblazeBucketLifecycle() async throws -> BackblazeBucketLifecycle {
        guard target.service == .backblaze, target.root.isEmpty else { throw S3Failure.changed }
        do {
            let reply = try await request("GET", query: [.init(name: "lifecycle", value: "")],
                maximum: S3BucketLifecycle.maximumBytes, projection: .configurationAbsence)
            return try BackblazeBucketLifecycle.decode(reply, bucket: target.bucket)
        } catch is CancellationError { throw CancellationError() }
        catch { return .unavailable }
    }

    func bucketObjectLock() async throws -> S3BucketObjectLock {
        let reply = try await request("GET", query: [.init(name: "object-lock", value: "")], maximum: S3BucketObjectLock.maximumBytes)
        if reply.status == 404 { throw S3Failure.bucketObjectLockNotReported }
        guard reply.status == 200 else { throw S3Failure.status(reply.status) }
        return try S3BucketObjectLock.decode(reply.body)
    }

    static func readableDeletedVersion(_ row: S3VersionListing.Entry?) -> ObjectVersion? {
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

    func readHistoryCurrent(_ history: S3VersionHistory, within maximum: Int) async throws -> Data {
        guard target.service == .backblaze || target.service == .scaleway || target.service == .digitalOcean || target.service == .wasabi else {
            return try await readWithVersion(history.item, within: maximum, requiring: history.current).bytes
        }
        let version = history.current
        guard history.canCompareCurrentText, version.size <= maximum, let id = version.version
        else { throw S3Failure.unsupportedObject }
        let key = try await checkedHistoryCurrentKey(history)
        let query = [URLQueryItem(name: "versionId", value: id)]
        try await checkHistoryVersionHead(key, version: version, query: query)
        let bytes = try await readCheckedBytes(at: key, version: version, query: query)
        if target.service != .backblaze { try await validateCurrentVersion(history) }
        return bytes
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

    func checkedEarlierRoute(_ version: ObjectVersion, from history: S3VersionHistory, within maximum: Int) async throws
        -> (key: String, query: [URLQueryItem]) {
        guard version.size <= maximum, let versionID = version.version, versionID != "null" else { throw S3Failure.unsupportedObject }
        let key = try await checkedHistoryCurrentKey(history)
        let query = [URLQueryItem(name: "versionId", value: versionID)]
        try await checkHistoryVersionHead(key, version: version, query: query)
        return (key, query)
    }

    func checkHistoryVersionHead(_ key: String, version: ObjectVersion, query: [URLQueryItem]) async throws {
        let backblaze = target.service == .backblaze
        let head = try await request("HEAD", objectKey: key, query: query, tag: backblaze ? nil : version.tag, maximum: 0)
        guard head.status == 200 else { throw S3Failure.status(head.status) }
        let observed = backblaze ? Self.backblazeVersion(head) : ObjectVersion(head)
        guard head.body.isEmpty, observed == version else { throw S3Failure.changed }
    }

    func validateCurrentVersion(_ history: S3VersionHistory) async throws {
        _ = try await checkedHistoryCurrentKey(history)
    }

    func checkedHistoryCurrentKey(_ history: S3VersionHistory) async throws -> String {
        let (key, current) = try await observeHistoryCurrent(history.item)
        guard current == history.current else { throw S3Failure.changed }
        if target.service == .wasabi {
            // A numbered object can still be readable after a delete marker becomes current.
            let reply = try await request("GET", query: historyListQuery(for: key, maximumRows: 1), maximum: 16 << 10)
            guard reply.status == 200 else { throw S3Failure.status(reply.status, listing: true) }
            let listing = try S3VersionListing.decode(reply.body, bucket: target.bucket, key: key, after: nil, maximumRows: 1)
            guard listing.entries.count == 1, let row = listing.entries.first, row.isLatest, !row.isDeleteMarker,
                  row.version == current.version, row.size == current.size, row.tag == current.tag,
                  row.storageClass == history.currentStorageClass else { throw S3Failure.changed }
        }
        return key
    }

    func receiveObject(_ key: String, version: ObjectVersion, query: [URLQueryItem] = [], into spool: ProviderTransferSpool,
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
        guard !target.allowsCloudflareNewFiles || intent.isCloudflareNewObject else { throw S3Failure.cloudflareUploadSize }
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
        let response = try await send(staged.request, 0, staged.input, .ordinary)
        try Task.checkCancellation()
        if response.status == 200 { await staged.progress?(.verifying(total: staged.intent.byteCount)) }
        return try await checkedPut(response, intent: staged.intent, key: staged.key)
    }

    func putHeaders(_ intent: S3UploadIntent) -> [String: String] {
        ["content-type": intent.emptyItem == .textFile ? "text/plain;charset=utf-8" : "application/octet-stream",
         "if-none-match": "*", S3UploadIntent.markerHeader: intent.marker, "x-amz-checksum-sha256": intent.digest.base64EncodedString()]
    }

    func checkedPut(_ response: BoundedProviderHTTPS.Reply, intent: S3UploadIntent, key: String) async throws -> Publication {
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

    func verifyPut(_ intent: S3UploadIntent, at key: String, tag: WebDAVETag, version: String?) async throws -> Publication {
        guard try await check(intent, requiring: tag, version: version) == .matchingObject else { return .init(.needsReview) }
        guard intent.emptyItem == .folder else { return .init(.created) }
        let scope = try await listing(prefix: key, after: nil, grouped: false)
        guard scope.continuation == nil, scope.objects.count == 1, let marker = scope.objects.first, marker.size == 0,
              marker.key.utf8.elementsEqual(key.utf8), marker.tag == tag else { return .init(.needsReview) }
        let folder = CreatedFolder(intent: intent, version: .init(tag: tag, size: 0, version: version))
        guard try await sameFolderMarker(folder, at: key) else { return .init(.needsReview) }
        return .init(.created, folder: target.service == .amazon ? folder : nil)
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

    func sameFolderMarker(_ folder: CreatedFolder, at key: String) async throws -> Bool {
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
        guard !target.allowsCloudflareNewFiles || intent.isCloudflareNewObject else { throw S3Failure.changed }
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

    func readCheckedBytes(at key: String, version: ObjectVersion, marker: String? = nil, query: [URLQueryItem] = []) async throws -> Data {
        let backblazeVersionRead = target.service == .backblaze && !query.isEmpty
        if backblazeVersionRead {
            guard let id = version.version, query == [.init(name: "versionId", value: id)] else { throw S3Failure.changed }
        }
        func matches(_ reply: BoundedProviderHTTPS.Reply) -> Bool {
            let observed = backblazeVersionRead ? Self.backblazeVersion(reply) : ObjectVersion(reply)
            return observed == version && marker.map { reply.headers[S3UploadIntent.markerHeader] == $0 } != false
        }
        // The documented Backblaze exact-version route uses the numbered ID and echoed response.
        let condition = backblazeVersionRead ? nil : version.tag
        let selected = try await request("GET", objectKey: key, query: query, tag: condition, maximum: Int(version.size))
        guard selected.status == 200 else { throw S3Failure.status(selected.status) }
        guard matches(selected), selected.body.count == version.size else { throw S3Failure.changed }
        let after = try await request("HEAD", objectKey: key, query: query, tag: condition, maximum: 0)
        guard after.status == 200 else { throw S3Failure.status(after.status) }
        guard after.body.isEmpty, matches(after) else { throw S3Failure.changed }
        return selected.body
    }

    func request(_ method: String, objectKey: String? = nil, query: [URLQueryItem] = [],
                         tag: WebDAVETag? = nil, maximum: Int, body: Data? = nil,
                         adding extraHeaders: [String: String] = [:], projection: ResponseProjection = .ordinary) async throws -> BoundedProviderHTTPS.Reply {
        let request = try signedRequest(method, objectKey: objectKey, query: query, tag: tag, body: body, adding: extraHeaders)
        let response = try await send(request, maximum, nil, projection)
        try Task.checkCancellation()
        return response
    }

    func signedRequest(_ method: String, objectKey: String?, query: [URLQueryItem], tag: WebDAVETag?,
                               body: Data? = nil, bodyDigest: Data? = nil, adding extraHeaders: [String: String] = [:],
                               savingR2OriginalText: Bool = false) throws -> URLRequest {
        try Task.checkCancellation()
        if savingR2OriginalText {
            guard permitsR2OriginalTextSave, target.service == .cloudflare, method == "PUT", query.isEmpty,
                  objectKey != nil, tag?.isStrong == true, let body, body.count <= S3BucketSession.maximumTextBytes
            else { throw R2OriginalTextSaveFailure.unavailable }
        } else {
            guard permitsNewObjects || method == "GET" || method == "HEAD" else { throw S3Failure.uploadUnavailable }
        }
        let route = try target.url(objectKey: objectKey, query: query)
        var headers = extraHeaders
        headers["accept-encoding"] = "identity"
        headers["if-match"] = tag?.value
        headers["x-amz-expected-bucket-owner"] = target.expectedBucketOwner
        return try S3SignatureV4.sign(method, url: route.url, host: route.host, region: target.region, access: access,
                                     headers: headers, body: body, bodyDigest: bodyDigest, now: Date(),
                                     scalewayProjectID: scalewayProject?.id)
    }
}


extension S3BucketClient {
    var r2OriginalTextAccount: Data? {
        guard target.service == .cloudflare else { return nil }
        let fields = ["Traverse R2 original text v1", target.address, target.region, target.bucket, access.id]
        return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)))
    }

    func r2OriginalTextKey(_ object: S3BucketItem, in page: S3BucketPage) throws -> String {
        let components = target.root + page.folder.components
        let key = S3BucketTarget.prefix(components) + object.name
        guard object.canReadText, object.tag.flatMap({ R2OriginalTextObservation.strongTag($0.value) }) != nil,
              page.folder.connectionID == connectionID, components.count <= 32, key.utf8.count <= 1_024,
              object.key.map({ $0.utf8.elementsEqual(key.utf8) }) == true else { throw R2OriginalTextSaveFailure.changed }
        return key
    }

    func readR2OriginalText(_ key: String, matching tag: WebDAVETag? = nil) async throws -> R2OriginalTextObservation? {
        guard r2OriginalTextAccount != nil, key.utf8.starts(with: S3BucketTarget.prefix(target.root).utf8)
        else { throw R2OriginalTextSaveFailure.changed }
        let head = try await request("HEAD", objectKey: key, tag: tag, maximum: 0)
        if head.status == 404 { return nil }
        if head.status == 412 { throw R2OriginalTextSaveFailure.changed }
        guard head.status == 200 else { throw S3Failure.status(head.status) }
        guard head.body.isEmpty, let version = ObjectVersion(head), version.version == nil,
              R2OriginalTextObservation.strongTag(version.tag.value) != nil, tag.map({ $0 == version.tag }) != false,
              (0...Int64(S3BucketSession.maximumTextBytes)).contains(version.size)
        else { throw R2OriginalTextSaveFailure.unsupportedMetadata }
        let metadata = try R2OriginalTextMetadata(head)
        // Standard-class objects need not report storage class on HeadObject.
        // Require a positive exact-key ListObjectsV2 observation.
        let scope = try await listing(prefix: key, after: nil, grouped: false, maximumKeys: 1, maximumBytes: 32 << 10)
        guard scope.objects.count == 1, let item = scope.objects.first, item.key.utf8.elementsEqual(key.utf8),
              item.size == version.size, item.tag == version.tag else { throw R2OriginalTextSaveFailure.changed }
        guard item.storageClass == "STANDARD" else { throw R2OriginalTextSaveFailure.unsupportedMetadata }
        let get = try await request("GET", objectKey: key, tag: version.tag, maximum: Int(version.size))
        guard get.status == 200, ObjectVersion(get) == version, get.body.count == version.size,
              try R2OriginalTextMetadata(get) == metadata else { throw R2OriginalTextSaveFailure.changed }
        let after = try await request("HEAD", objectKey: key, tag: version.tag, maximum: 0)
        guard after.status == 200, after.body.isEmpty, ObjectVersion(after) == version,
              try R2OriginalTextMetadata(after) == metadata else { throw R2OriginalTextSaveFailure.changed }
        guard let contents = try? TextDocumentValue.original(get.body) else { throw S3Failure.unsupportedText }
        return .init(tag: version.tag, metadata: metadata, contents: contents)
    }

    func makeR2OriginalTextPut(_ intent: R2OriginalTextSaveIntent, bytes: Data) throws -> URLRequest {
        guard r2OriginalTextAccount == intent.account, intent.visible(from: target.root, under: []),
              intent.submittedSize == bytes.count, intent.submittedDigest == R2OriginalTextSaveIntent.digest(bytes),
              let tag = R2OriginalTextObservation.strongTag(intent.originalTag) else { throw R2OriginalTextSaveFailure.changed }
        return try signedRequest("PUT", objectKey: intent.key, query: [], tag: tag, body: bytes,
            adding: intent.originalMetadata.replacementHeaders(writeID: intent.writeID, bytes: bytes), savingR2OriginalText: true)
    }
}


extension S3BucketClient {
    struct PreparedScalewayUpload: Sendable {
        let request: URLRequest
        let key: String
        let intent: S3UploadIntent
    }

    var scalewayUploadBinding: Data? {
        guard target.service == .scaleway, let project = scalewayProject else { return nil }
        let fields = ["Traverse Scaleway Upload v1", project.id.uuidString.lowercased(), target.address, target.region,
                      target.bucket, S3BucketTarget.prefix(target.root), access.id]
        return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)))
    }

    func checkScalewayProjectAccess() async throws {
        try await requireScalewayProjectBucket()
        if scalewayProject?.permitsFileCreation == true { try await requireScalewayVersioning() }
    }

    func requireScalewayProjectBucket() async throws {
        guard target.service == .scaleway, let project = scalewayProject,
              var route = URLComponents(string: target.address)
        else { throw S3Failure.uploadUnavailable }
        route.path = "/"
        guard let url = route.url, let host = route.host else { throw S3Failure.invalidEndpoint }
        let signed = try S3SignatureV4.sign("GET", url: url, host: host, region: target.region, access: access,
            headers: ["accept-encoding": "identity"], now: Date(), scalewayProjectID: project.id)
        try Task.checkCancellation()
        let reply = try await send(signed, S3BucketCatalog.maximumBytes, nil, .ordinary)
        try Task.checkCancellation()
        guard reply.status == 200 else { throw S3Failure.status(reply.status) }
        let buckets = try S3BucketCatalog.decode(reply.body, in: target.region)
        guard !buckets.isPartial, buckets.names.contains(target.bucket) else { throw S3Failure.uploadUnavailable }
    }

    func requireScalewayVersioning() async throws {
        guard scalewayProject?.permitsFileCreation == true, try await bucketVersioning().state == .enabled
        else { throw S3Failure.uploadUnavailable }
    }

    func observeScalewayCopyVersion(_ object: S3BucketItem) async throws -> (key: String, version: ObjectVersion) {
        guard target.service == .scaleway, scalewayProject?.permitsFileCreation == true,
              let bytes = object.byteCount, (1...Int64(S3BucketSession.maximumScalewayUploadBytes)).contains(bytes)
        else { throw S3Failure.uploadUnavailable }
        let head = try await observeListedHead(object)
        guard head.version.version.map(Self.isScalewayNumberedVersion) == true,
              head.headers["x-amz-storage-class"].map({ $0 == "STANDARD" }) != false else { throw S3Failure.changed }
        return (head.key, head.version)
    }

    func requireScalewayVacancy(_ name: String, in page: S3BucketPage) throws {
        guard page.canUploadScalewayFile, page.folder.connectionID == connectionID else { throw S3Failure.uploadUnavailable }
        _ = try newObjectKey(named: name, under: page.folder.components)
        guard !page.items.contains(where: { S3UploadIntent.namesMatch($0.name, name) }) else { throw S3Failure.nameInUse }
    }

    func prepareScalewayUpload(_ intent: S3UploadIntent, bytes: Data) throws -> PreparedScalewayUpload {
        guard let project = scalewayProject, project.permitsFileCreation, bytes.count == intent.byteCount
        else { throw S3Failure.uploadUnavailable }
        let key = try scalewayUploadKey(intent)
        let route = try target.url(objectKey: key, query: [])
        let signed = try S3SignatureV4.sign("PUT", url: route.url, host: route.host, region: target.region, access: access,
            headers: ["content-type": intent.emptyItem == .textFile ? "text/plain; charset=utf-8" : "application/octet-stream",
                      "accept-encoding": "identity",
                      "if-none-match": "*", S3UploadIntent.markerHeader: intent.marker],
            body: bytes, now: Date(), scalewayProjectID: project.id)
        return .init(request: signed, key: key, intent: intent)
    }

    func submitScalewayUpload(_ prepared: PreparedScalewayUpload) async throws -> S3UploadOutcome {
        let response = try await send(prepared.request, 0, nil, .ordinary)
        try Task.checkCancellation()
        let intent = prepared.intent, key = prepared.key
        if response.status == 412 {
            let head = try await request("HEAD", objectKey: key, maximum: 0)
            guard head.status == 200, head.body.isEmpty, ObjectVersion(head) != nil else { return .needsReview }
            if head.headers[S3UploadIntent.markerHeader] != intent.marker { return .nameInUse }
            return try await verifyScalewayUpload(intent, at: key, head: head) == .matchingObject ? .created : .needsReview
        }
        let acknowledgementVersion = response.headers["x-amz-version-id"]
        guard response.status == 200, response.body.isEmpty, let rawTag = response.headers["ETag"],
              let tag = WebDAVETag(rawTag), tag.isStrong,
              acknowledgementVersion.map(Self.isScalewayNumberedVersion) != false else { return .needsReview }
        let head = try await request("HEAD", objectKey: key, maximum: 0)
        return try await verifyScalewayUpload(intent, at: key, head: head, tag: tag, version: acknowledgementVersion)
            == .matchingObject ? .created : .needsReview
    }

    func checkScalewayUpload(_ intent: S3UploadIntent) async throws -> S3UploadStatus {
        let key = try scalewayUploadKey(intent)
        let head = try await request("HEAD", objectKey: key, maximum: 0)
        return try await verifyScalewayUpload(intent, at: key, head: head)
    }

    func scalewayUploadKey(_ intent: S3UploadIntent) throws -> String {
        guard intent.account == scalewayUploadBinding, !intent.usesServerChecksum, !intent.isStagedUpload,
              intent.emptyItem == .textFile && intent.byteCount == 0
                || intent.emptyItem == nil && (1...S3BucketSession.maximumScalewayUploadBytes).contains(intent.byteCount)
        else { throw S3Failure.changed }
        return try newObjectKey(named: intent.name, under: intent.parent)
    }

    static func isScalewayNumberedVersion(_ value: String) -> Bool {
        S3VersionListing.validVersion(value) && !["null", "default"].contains(value.lowercased())
    }

    func verifyScalewayUpload(_ intent: S3UploadIntent, at key: String, head: BoundedProviderHTTPS.Reply,
                                      tag: WebDAVETag? = nil, version: String? = nil) async throws -> S3UploadStatus {
        if head.status == 404 { return .missingObject }
        guard head.status == 200 else { throw S3Failure.status(head.status) }
        guard head.body.isEmpty, let observed = ObjectVersion(head), let number = observed.version,
              Self.isScalewayNumberedVersion(number), observed.size == intent.byteCount,
              head.headers[S3UploadIntent.markerHeader] == intent.marker,
              tag.map({ $0 == observed.tag }) != false, version.map({ $0 == number }) != false
        else { return .differentObject }

        let readback = try await request("GET", objectKey: key, query: [.init(name: "versionId", value: number)],
            tag: observed.tag, maximum: intent.byteCount)
        if readback.status == 404 || readback.status == 412 { return .differentObject }
        guard readback.status == 200 else { throw S3Failure.status(readback.status) }
        guard ObjectVersion(readback) == observed, readback.headers[S3UploadIntent.markerHeader] == intent.marker,
              readback.body.count == intent.byteCount, Data(SHA256.hash(data: readback.body)) == intent.digest
        else { return .differentObject }

        let current = try await request("HEAD", objectKey: key, tag: observed.tag, maximum: 0)
        if current.status == 404 || current.status == 412 { return .differentObject }
        guard current.status == 200 else { throw S3Failure.status(current.status) }
        return current.body.isEmpty && ObjectVersion(current) == observed
            && current.headers[S3UploadIntent.markerHeader] == intent.marker ? .matchingObject : .differentObject
    }
}


extension S3BucketClient {
    /// Reads the bucket controls for a separately admitted AWS current-text Save.
    /// The canonical owner is for matching the exact-version object ACL.
    func checkAWSOriginalTextBucket() async throws -> String {
        guard target.service == .amazon, target.expectedBucketOwner != nil
        else { throw S3AWSOriginalTextBucketFailure.unavailable }

        func read(_ resource: String, maximum: Int = S3EarlierTextPromotionEligibility.xmlLimit,
                  projection: ResponseProjection = .ordinary) async throws -> BoundedProviderHTTPS.Reply {
            try await request("GET", query: [.init(name: resource, value: "")], maximum: maximum, projection: projection)
        }

        do {
            try S3AWSOriginalTextBucketEligibility.requireVersioning(
                await read("versioning", maximum: S3BucketVersioning.maximumBytes))
            try S3EarlierTextPromotionEligibility.requireOwnerEnforced(await read("ownershipControls"))
            try S3EarlierTextPromotionEligibility.requireNoObjectLock(
                await read("object-lock", projection: .configurationAbsence), bucket: target.bucket)
            try S3EarlierTextPromotionEligibility.requireNoLifecycle(
                await read("lifecycle", projection: .configurationAbsence), bucket: target.bucket)
            let owner = try S3AWSOriginalTextBucketEligibility.canonicalBucketOwner(await read("acl"))
            try S3AWSOriginalTextBucketEligibility.requirePublicAccessBlock(
                await read("publicAccessBlock", maximum: S3BucketPublicAccess.maximumBytes))
            try S3AWSOriginalTextBucketEligibility.requireNoPolicy(
                await read("policy", projection: .configurationAbsence), bucket: target.bucket)
            try S3AWSOriginalTextBucketEligibility.requireNoReplication(
                await read("replication", projection: .configurationAbsence), bucket: target.bucket)
            try S3AWSOriginalTextBucketEligibility.requireS3ManagedEncryption(
                await read("encryption", maximum: S3BucketEncryption.maximumBytes))
            try Task.checkCancellation()
            return owner
        } catch S3EarlierTextPromotionFailure.ownership {
            throw S3AWSOriginalTextBucketFailure.ownership
        } catch S3EarlierTextPromotionFailure.objectLock {
            throw S3AWSOriginalTextBucketFailure.objectLock
        } catch S3EarlierTextPromotionFailure.lifecycle {
            throw S3AWSOriginalTextBucketFailure.lifecycle
        } catch let failure as S3AWSOriginalTextBucketFailure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw S3AWSOriginalTextBucketFailure.unavailable
        }
    }
}

extension S3BucketClient {
    var earlierTextPromotionAccount: Data? {
        guard target.service == .amazon, let owner = target.expectedBucketOwner else { return nil }
        let fields = ["Traverse AWS S3 Earlier Text Promotion v1", target.address, target.region, target.bucket, owner, access.id]
        return Data(SHA256.hash(data: Data(fields.joined(separator: "\0").utf8)))
    }

    func inspectEarlierTextPair(_ key: String, before: ObjectVersion, earlier: ObjectVersion,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> (owner: String, mime: String, previous: Data, earlier: Data) {
        guard let beforeID = before.version, let earlierID = earlier.version, await current(),
              try await currentPromotionVersion(key, matching: before.tag) == before else { throw S3EarlierTextPromotionFailure.changed }
        try await checkEarlierTextPromotionBucket()
        guard await current() else { throw S3EarlierTextPromotionFailure.changed }
        let previous = try await checkPlainVersionedTextObject(key, version: before, id: beforeID)
        let source = try await checkPlainVersionedTextObject(key, version: earlier, id: earlierID)
        guard previous.owner == source.owner else { throw S3EarlierTextPromotionFailure.acl }
        guard previous.mime == source.mime else { throw S3EarlierTextPromotionFailure.metadata }
        guard previous.bytes != source.bytes else { throw S3EarlierTextPromotionFailure.identicalText }
        guard await current(), try await currentPromotionVersion(key, matching: before.tag) == before, await current()
        else { throw S3EarlierTextPromotionFailure.changed }
        return (previous.owner, previous.mime, previous.bytes, source.bytes)
    }

    func currentPromotionVersion(_ key: String, matching tag: WebDAVETag? = nil) async throws -> ObjectVersion {
        let reply = try await request("HEAD", objectKey: key, tag: tag, maximum: 0)
        guard reply.status == 200, reply.body.isEmpty, let version = ObjectVersion(reply),
              tag.map({ version.tag == $0 }) != false, let id = version.version, S3EarlierTextPromotionVersion.numbered(id)
        else { throw S3EarlierTextPromotionFailure.changed }
        return version
    }

    func requirePromotionRetention(_ key: String, earlier: ObjectVersion, before: ObjectVersion, latest: ObjectVersion) async throws {
        // A suspended bucket can overwrite a null version if one exists.
        // In the initial slice, neither a null version nor any other row
        // outside the reviewed numbered versions is admitted.
        let expected = latest == before ? [before, earlier] : [latest, before, earlier]
        let reply = try await request("GET", query: [.init(name: "versions", value: ""), .init(name: "prefix", value: key),
            .init(name: "encoding-type", value: "url"), .init(name: "max-keys", value: "4")], maximum: 24 << 10)
        guard reply.status == 200, reply.headers["x-amz-request-charged"] == nil else { throw S3EarlierTextPromotionFailure.historyChanged }
        let listing = try S3VersionListing.decode(reply.body, bucket: target.bucket, key: key, after: nil)
        guard listing.nextVersion == nil, listing.entries.count == expected.count,
              listing.entries.allSatisfy({ row in
                  !row.isDeleteMarker && S3EarlierTextPromotionVersion.numbered(row.version) && row.storageClass == .standard
                      && row.isLatest == (row.version == latest.version)
                      && expected.contains(where: { $0.version == row.version && $0.size == row.size && $0.tag == row.tag })
              }) else { throw S3EarlierTextPromotionFailure.historyChanged }
        let lifecycle = try await request("GET", query: [.init(name: "lifecycle", value: "")],
            maximum: S3EarlierTextPromotionEligibility.xmlLimit, projection: .configurationAbsence)
        try S3EarlierTextPromotionEligibility.requireNoLifecycle(lifecycle)
        guard try await bucketVersioning().state == .enabled else { throw S3EarlierTextPromotionFailure.versioning }
    }

    func makeEarlierTextPromotion(_ intent: S3EarlierTextPromotionIntent) throws -> URLRequest {
        try intent.validate()
        guard permitsAWSVersionPromotion, target.service == .amazon, let owner = target.expectedBucketOwner,
              intent.account == earlierTextPromotionAccount,
              intent.root == target.root.map({ Data($0.utf8) }), let condition = WebDAVETag(intent.before.tag)
        else { throw S3EarlierTextPromotionFailure.unavailable }
        let source = "/" + target.bucket + "/" + S3SignatureV4.encode(intent.key, keepingSlashes: true)
            + "?versionId=" + S3SignatureV4.encode(intent.source.id)
        let headers = [
            "x-amz-copy-source": source, "x-amz-copy-source-if-match": intent.source.tag, "x-amz-source-expected-bucket-owner": owner,
            "x-amz-metadata-directive": "REPLACE", "x-amz-tagging-directive": "REPLACE", "x-amz-object-annotation-directive": "EXCLUDE",
            "content-type": intent.mime, "x-amz-storage-class": "STANDARD", "x-amz-server-side-encryption": "AES256",
            S3EarlierTextPromotionIntent.markerHeader: intent.marker,
        ]
        return try signedRequest("PUT", objectKey: intent.key, query: [], tag: condition, adding: headers)
    }

    func verifyEarlierTextPromotion(_ intent: S3EarlierTextPromotionIntent, requiring newID: String? = nil) async throws
        -> S3EarlierTextPromotionStatus {
        try intent.validate()
        guard intent.account == earlierTextPromotionAccount, intent.root == target.root.map({ Data($0.utf8) }),
              let beforeTag = WebDAVETag(intent.before.tag), let sourceTag = WebDAVETag(intent.source.tag)
        else { throw S3EarlierTextPromotionFailure.changed }
        let key = intent.key
        let before = ObjectVersion(tag: beforeTag, size: Int64(intent.before.count), version: intent.before.id)
        let source = ObjectVersion(tag: sourceTag, size: Int64(intent.source.count), version: intent.source.id)
        let latest = try await currentPromotionVersion(key)
        guard let currentID = latest.version, currentID != intent.source.id,
              newID.map({ $0 == currentID && currentID != intent.before.id }) != false,
              latest == before || (latest.tag == source.tag && latest.size == source.size && currentID != intent.before.id)
        else { return .needsReview }

        try await checkEarlierTextPromotionBucket()
        let earlier = try await checkPlainVersionedTextObject(key, version: source, id: intent.source.id)
        let previous = try await checkPlainVersionedTextObject(key, version: before, id: intent.before.id)
        guard earlier.owner == intent.owner, previous.owner == intent.owner, earlier.mime == intent.mime, previous.mime == intent.mime,
              intent.source.matches(earlier.bytes), previous.bytes == intent.backup else { return .needsReview }
        let marker = latest == before ? nil : intent.marker
        if let marker {
            let published = try await checkPlainVersionedTextObject(key, version: latest, id: currentID, marker: marker)
            guard published.owner == intent.owner, published.mime == intent.mime,
                  intent.source.matches(published.bytes), published.bytes == earlier.bytes else { return .needsReview }
        }
        try await requirePromotionRetention(key, earlier: source, before: before, latest: latest)
        guard try await plainVersionedTextMIME(key, version: latest, query: [], marker: marker) == intent.mime else { return .needsReview }
        return latest == before ? .previousVersionStillCurrent : .matchingCurrentVersion(currentID)
    }

    func checkEarlierTextPromotionBucket() async throws {
        guard try await bucketVersioning().state == .enabled else { throw S3EarlierTextPromotionFailure.versioning }
        let limit = S3EarlierTextPromotionEligibility.xmlLimit
        let ownership = try await request("GET", query: [.init(name: "ownershipControls", value: "")], maximum: limit)
        try S3EarlierTextPromotionEligibility.requireOwnerEnforced(ownership)
        let lock = try await request("GET", query: [.init(name: "object-lock", value: "")], maximum: limit, projection: .configurationAbsence)
        try S3EarlierTextPromotionEligibility.requireNoObjectLock(lock)
    }

    func checkPlainVersionedTextObject(_ key: String, version: ObjectVersion, id: String, marker: String? = nil,
        markerHeader: String = S3EarlierTextPromotionIntent.markerHeader, projection: ResponseProjection = .earlierTextMetadata) async throws
        -> (owner: String, mime: String, bytes: Data) {
        let limit = S3EarlierTextPromotionEligibility.xmlLimit
        let versionQuery = [URLQueryItem(name: "versionId", value: id)]
        let mime = try await plainVersionedTextMIME(key, version: version, query: versionQuery, marker: marker,
                  markerHeader: markerHeader, projection: projection)
        let acl = try await request("GET", objectKey: key, query: versionQuery + [.init(name: "acl", value: "")], maximum: limit)
        let owner = try S3EarlierTextPromotionEligibility.canonicalACL(acl, version: id)
        let tags = try await request("GET", objectKey: key, query: versionQuery + [.init(name: "tagging", value: "")], maximum: limit)
        guard tags.status == 200, tags.headers["x-amz-version-id"] == id,
              tags.headers["x-amz-request-charged"] == nil, try S3ObjectTags.decode(tags.body).tags.isEmpty
        else { throw S3EarlierTextPromotionFailure.tags }
        let annotations = try await request("GET", objectKey: key, query: versionQuery + [.init(name: "annotation", value: ""),
            .init(name: "max-annotation-results", value: "1")], maximum: limit, projection: .earlierTextMetadata)
        try S3EarlierTextPromotionEligibility.requireEmptyAnnotations(annotations, bucket: target.bucket, key: key, version: id)
        let bytes = try await readCheckedBytes(at: key, version: version, query: versionQuery)
        guard (try? TextDocumentValue.original(bytes)) != nil,
              try await plainVersionedTextMIME(key, version: version, query: versionQuery, marker: marker,
                  markerHeader: markerHeader, projection: projection) == mime
        else { throw S3EarlierTextPromotionFailure.metadata }
        return (owner, mime, bytes)
    }

    func plainVersionedTextMIME(_ key: String, version: ObjectVersion, query: [URLQueryItem], marker: String?,
        markerHeader: String = S3EarlierTextPromotionIntent.markerHeader, projection: ResponseProjection = .earlierTextMetadata) async throws -> String {
        let head = try await request("HEAD", objectKey: key, query: query, tag: version.tag, maximum: 0, projection: projection)
        guard head.status == 200, head.body.isEmpty, ObjectVersion(head) == version else { throw S3EarlierTextPromotionFailure.changed }
        return try S3EarlierTextPromotionEligibility.checkPlainObject(head, marker: marker, markerHeader: markerHeader)
    }
}


extension S3BucketClient {
    var awsOriginalTextBucketBinding: Data? {
        guard target.service == .amazon, let owner = target.expectedBucketOwner else { return nil }
        let fields = ["Traverse AWS S3 Original Text Bucket v1", target.address, target.region, target.bucket, owner]
        return S3EarlierTextPromotionVersion.sha256(Data(fields.joined(separator: "\0").utf8))
    }

    var awsOriginalTextAccount: Data? {
        guard var fields = awsOriginalTextBucketBinding else { return nil }
        fields.append(Data(access.id.utf8))
        return S3EarlierTextPromotionVersion.sha256(fields)
    }

    func observeAWSOriginalText(_ key: String, before: ObjectVersion, bytes: Data,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> (owner: String, mime: String, marker: String?, versions: [S3AWSOriginalTextVersion]) {
        guard await current(), let id = before.version, try await currentPromotionVersion(key, matching: before.tag) == before
        else { throw S3AWSOriginalTextSaveFailure.changed }
        let owner = try await checkAWSOriginalTextBucket()
        guard await current() else { throw S3AWSOriginalTextSaveFailure.changed }
        let markerHeader = S3AWSOriginalTextSaveIntent.markerHeader
        let currentHead = try await request("HEAD", objectKey: key, tag: before.tag, maximum: 0, projection: .awsOriginalTextMetadata)
        guard currentHead.status == 200, ObjectVersion(currentHead) == before else { throw S3AWSOriginalTextSaveFailure.changed }
        let marker = currentHead.headers[markerHeader]
        guard marker.map(S3AWSOriginalTextSaveIntent.isMarker) != false else { throw S3AWSOriginalTextSaveFailure.changed }
        let known = try await checkPlainVersionedTextObject(key, version: before, id: id, marker: marker,
            markerHeader: markerHeader, projection: .awsOriginalTextMetadata)
        guard known.owner == owner, known.bytes == bytes else { throw S3AWSOriginalTextSaveFailure.changed }
        let versions = try await awsOriginalTextVersions(key, latest: before)
        guard versions.count <= S3AWSOriginalTextSaveIntent.maximumPriorVersions else { throw S3AWSOriginalTextSaveFailure.historyLimit }
        guard try await plainVersionedTextMIME(key, version: before, query: [], marker: marker,
                  markerHeader: markerHeader, projection: .awsOriginalTextMetadata) == known.mime,
              await current() else { throw S3AWSOriginalTextSaveFailure.changed }
        return (owner, known.mime, marker, versions)
    }

    func awsOriginalTextVersions(_ key: String, latest: ObjectVersion) async throws -> [S3AWSOriginalTextVersion] {
        let resultLimit = S3AWSOriginalTextSaveIntent.maximumPriorVersions + 1
        let reply = try await request("GET", query: [.init(name: "versions", value: ""), .init(name: "prefix", value: key),
            .init(name: "encoding-type", value: "url"), .init(name: "max-keys", value: String(resultLimit))], maximum: 24 << 10)
        guard reply.status == 200, reply.headers["x-amz-request-charged"] == nil else { throw S3AWSOriginalTextSaveFailure.changed }
        let listing = try S3VersionListing.decode(reply.body, bucket: target.bucket, key: key, after: nil)
        guard listing.nextVersion == nil, (1...resultLimit).contains(listing.entries.count),
              listing.entries.contains(where: {
                  $0.isLatest && $0.version == latest.version && $0.tag == latest.tag && $0.size == latest.size
              }) else { throw S3AWSOriginalTextSaveFailure.changed }
        let versions = try listing.entries.map { row -> S3AWSOriginalTextVersion in
            guard !row.isDeleteMarker, S3EarlierTextPromotionVersion.numbered(row.version), row.storageClass == .standard,
                  row.isLatest == (row.version == latest.version), let size = row.size, let tag = row.tag, tag.isStrong
            else { throw S3AWSOriginalTextSaveFailure.changed }
            return .init(id: row.version, tag: tag.value, size: size)
        }
        return versions.sorted { $0.id < $1.id }
    }

    func makeAWSOriginalTextSave(_ intent: S3AWSOriginalTextSaveIntent, bytes: Data) throws -> URLRequest {
        guard permitsAWSOriginalTextSave, intent.account == awsOriginalTextAccount,
              intent.bucketBinding == awsOriginalTextBucketBinding, intent.root == target.root.map({ Data($0.utf8) }),
              intent.matchesSubmitted(bytes), let condition = WebDAVETag(intent.previous.tag) else { throw S3AWSOriginalTextSaveFailure.changed }
        let headers = [
            "content-type": intent.mime, "x-amz-storage-class": "STANDARD", "x-amz-server-side-encryption": "AES256",
            "x-amz-checksum-sha256": intent.submittedDigest.base64EncodedString(), S3AWSOriginalTextSaveIntent.markerHeader: intent.marker,
        ]
        return try signedRequest("PUT", objectKey: intent.key, query: [], tag: condition, body: bytes, adding: headers)
    }

    func acknowledgedAWSOriginalTextSave(_ reply: BoundedProviderHTTPS.Reply, intent: S3AWSOriginalTextSaveIntent) -> String? {
        guard reply.status == 200, reply.body.isEmpty, reply.headers["x-amz-request-charged"] == nil,
              reply.headers["ETag"] == intent.submittedTag, reply.headers["x-amz-server-side-encryption"] == "AES256",
              Self.fullObjectSHA256(in: reply) == intent.submittedDigest, let version = reply.headers["x-amz-version-id"],
              S3EarlierTextPromotionVersion.numbered(version), !intent.priorVersions.contains(where: { $0.id == version }) else { return nil }
        return version
    }

    func verifyAWSOriginalTextSave(_ intent: S3AWSOriginalTextSaveIntent, requiring acknowledgement: String? = nil) async throws
        -> S3AWSOriginalTextSaveState {
        try intent.validate()
        guard intent.account == awsOriginalTextAccount, intent.bucketBinding == awsOriginalTextBucketBinding,
              intent.root == target.root.map({ Data($0.utf8) }),
              let priorTag = WebDAVETag(intent.previous.tag) else { throw S3AWSOriginalTextSaveFailure.changed }
        let key = intent.key, priorID = intent.previous.id
        let prior = ObjectVersion(tag: priorTag, size: Int64(intent.previous.count), version: priorID)
        let latest = try await currentPromotionVersion(key)
        guard let version = latest.version, acknowledgement.map({ $0 == version && priorID != $0 }) != false,
              latest == prior || (latest.tag.value == intent.submittedTag && latest.size == intent.submittedBytes
                  && !intent.priorVersions.contains(where: { $0.id == version })),
              try await checkAWSOriginalTextBucket() == intent.owner else { return .needsReview }
        let original = try await checkPlainVersionedTextObject(key, version: prior, id: priorID, marker: intent.previousMarker,
            markerHeader: S3AWSOriginalTextSaveIntent.markerHeader, projection: .awsOriginalTextMetadata)
        guard original.owner == intent.owner, original.mime == intent.mime, original.bytes == intent.original else { return .needsReview }
        let newMarker = latest == prior ? nil : intent.marker
        if let newMarker {
            let added = try await checkPlainVersionedTextObject(key, version: latest, id: version, marker: newMarker,
                markerHeader: S3AWSOriginalTextSaveIntent.markerHeader, projection: .awsOriginalTextMetadata)
            guard added.owner == intent.owner, added.mime == intent.mime, intent.matchesSubmitted(added.bytes) else { return .needsReview }
        }
        let versions = try await awsOriginalTextVersions(key, latest: latest)
        let previous = versions.filter { latest == prior || $0.id != version }
        guard previous == intent.priorVersions,
              try await plainVersionedTextMIME(key, version: latest, query: [], marker: latest == prior ? intent.previousMarker : newMarker,
                  markerHeader: S3AWSOriginalTextSaveIntent.markerHeader, projection: .awsOriginalTextMetadata) == intent.mime
        else { return .needsReview }
        return latest == prior ? .priorVersionStillCurrent : .verifiedCurrentVersion(version)
    }
}
