import CryptoKit
import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public struct NextcloudUploadSource: Sendable, CustomReflectable {
    public static let maximumBytes = 16 << 20
    public static let maximumSingleFileBytes = 64 << 20
    private let source: ResidentLocalFileSource
    private let access: any Sendable
    public var name: String { source.url.lastPathComponent }
    public var byteCount: Int { source.byteCount }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching selection: FileOperationSelection? = nil, listedRow: FileEntry? = nil,
                               allowingChunked: Bool = false) async throws -> Self {
        try await work {
            let limit = allowingChunked ? maximumSingleFileBytes : maximumBytes
            let source = try ResidentLocalFileSource.observe(url, maximumBytes: limit, excluding: roots,
                matching: selection, listedRow: listedRow, check: { try Task.checkCancellation() })
            return .init(source: source, access: access)
        }
    }

    func read(excluding roots: [URL]) async throws -> Data {
        guard byteCount <= Self.maximumBytes else { throw WebDAVFailure.responseLimit }
        return try await Self.work {
            defer { withExtendedLifetime(access) {} }
            return try source.read(excluding: roots, check: { try Task.checkCancellation() })
        }
    }

    func stage(excluding roots: [URL], into spool: ProviderTransferSpool) async throws -> ProviderStagedTransferBody {
        try await Self.work {
            defer { withExtendedLifetime(access) {} }
            let check: () throws -> Void = { try Task.checkCancellation() }
            return try source.withRegularFile(excluding: roots, check: check) { fd in try spool.capture(fd, check: check) }
        }
    }

    func validate(excluding roots: [URL]) async throws {
        try await Self.work {
            defer { withExtendedLifetime(access) {} }
            try source.validate(excluding: roots, check: { try Task.checkCancellation() })
        }
    }

    fileprivate static func work<Value: Sendable>(_ read: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .utility) {
            do { return try DatalessFilePolicy.withoutMaterialization { try read() } }
            catch ResidentLocalFileSource.Failure.changed { throw WebDAVFailure.changed }
            catch ResidentUploadFolder.Failure.changed { throw WebDAVFailure.changed }
            catch ResidentUploadFolder.Failure.invalidGroup { throw WebDAVFailure.invalidUploadGroup }
            catch let failure as WebDAVFailure { throw failure }
            catch is CancellationError { throw CancellationError() }
            catch { throw WebDAVFailure.localUploadUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

enum WebDAVChunkedUpload: Sendable {
    case nextcloud, ownCloudServer

    var chunkBytes: Int { self == .nextcloud ? 6 << 20 : 2 << 20 }
    var provider: WebDAVProvider { self == .nextcloud ? .nextcloud : .ownCloudServer }
    var exportScope: WebDAVUnsharedExport { self == .nextcloud ? .classic : .ownCloudServer }
    var stagedRecordVersion: Int { self == .nextcloud ? 3 : 4 }

    var stagedByteRange: ClosedRange<Int> {
        switch self {
        case .nextcloud: (NextcloudUploadSource.maximumBytes + 1)...NextcloudUploadSource.maximumSingleFileBytes
        case .ownCloudServer: (WebDAVSession.maximumOwnCloudUploadBytes + 1)...WebDAVSession.maximumOwnCloudSingleUploadBytes
        }
    }

    var byteRange: ClosedRange<Int> {
        switch self {
        case .nextcloud: stagedByteRange
        case .ownCloudServer: 0...WebDAVSession.maximumOwnCloudSingleUploadBytes
        }
    }

    func readsRecord(version: Int) -> Bool {
        switch self {
        case .nextcloud: (1...stagedRecordVersion).contains(version)
        case .ownCloudServer: version == 1 || version == stagedRecordVersion
        }
    }

    enum Step: Sendable {
        case start
        case part(number: Int, bytes: Data)
        case publish(stagedTag: WebDAVETag)
    }
}

/// One reviewed local folder and its bounded subfolders.
@_spi(ApplicationOwnership)
public struct NextcloudUploadFolder: Sendable, CustomReflectable {
    let folder: ResidentUploadFolder
    public var name: String { folder.name }
    public var entryPaths: [String] {
        func paths(in folder: ResidentUploadFolder, prefix: String) -> [String] {
            folder.fileNames.map { prefix + $0 } + folder.subfolders.flatMap { child in
                let path = prefix + child.name + "/"
                return [path] + paths(in: child, prefix: path)
            }
        }
        return paths(in: folder, prefix: "")
    }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               allowingSubfolders: Bool = true, matching selection: FileOperationSelection? = nil) async throws -> Self {
        try await NextcloudUploadSource.work {
            .init(folder: try ResidentUploadFolder.observe(url, excluding: roots, retaining: access,
                acceptsName: WebDAVFolderIntent.validName, matches: WebDAVFolderIntent.matchesName, allowsEmptyFiles: true,
                maximumSubfolders: allowingSubfolders ? 4 : 0, maximumDepth: allowingSubfolders ? 2 : 0, matching: selection))
        }
    }

    func validate(excluding roots: [URL]) async throws {
        try await NextcloudUploadSource.work { try folder.validate(excluding: roots) }
    }

    func read(_ file: ResidentLocalFileSource, from location: ResidentUploadFolder, excluding roots: [URL]) async throws -> Data {
        try await NextcloudUploadSource.work {
            try folder.validate(excluding: roots)
            let bytes = try location.read(file, excluding: roots)
            try folder.validate(excluding: roots)
            return bytes
        }
    }
}

@_spi(ApplicationOwnership)
public struct NextcloudFolderCopySource: Sendable, CustomReflectable {
    static let maximumSubfolders = 4
    let session: WebDAVSession
    let page: WebDAVFolderPage
    let item: WebDAVItem
    let destinationPage: UUID
    let maximumSubfolderDepth: Int
    let snapshot: WebDAVFolderDownloadSnapshot
    let files: [CloudUploadGroup.File<WebDAVResource>]
    public var name: String { snapshot.folder.name }
    public var fileCount: Int { files.count }
    public var fileNames: [String] { files.map(\.name) }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    func validate(before deadline: ContinuousClock.Instant,
                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        _ = try await session.checkedNextcloudFolderCopy(self, reading: .none, inWriter: false,
            boundary: deadline, confirming: current)
    }

    func readFile(at index: Int, before deadline: ContinuousClock.Instant,
                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        let contents = try await session.checkedNextcloudFolderCopy(self, reading: .file(index), inWriter: false,
            boundary: deadline, confirming: current)
        guard contents.count == 1, let data = contents.first else { throw WebDAVFailure.changed }
        return data
    }
}

/// A reviewed flat contents copy bound to one destination page. Only the
/// provider session can attach the source and its revalidation worker.
@_spi(ApplicationOwnership)
public struct NextcloudIncomingFolderCopy: Sendable, CustomReflectable {
    enum Provider: Sendable { case googleDrive, oneDrive, dropbox }

    let provider: Provider
    let destinationPage: UUID
    let files: [CloudUploadGroup.File<Int>]
    let recheck: @Sendable (Int?, ContinuousClock.Instant, @escaping @MainActor @Sendable () -> Bool) async throws -> Data?
    public let name: String
    public var providerName: String {
        switch provider {
        case .googleDrive: "Google Drive"
        case .oneDrive: "OneDrive"
        case .dropbox: "Dropbox"
        }
    }
    public var fileNames: [String] { files.map(\.name) }
    public var byteCount: Int { files.reduce(0) { $0 + $1.bytes } }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    func validate(before deadline: ContinuousClock.Instant,
                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        _ = try await recheck(nil, deadline, current)
    }

    func readFile(at index: Int, before deadline: ContinuousClock.Instant,
                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        guard let bytes = try await recheck(index, deadline, current) else { throw WebDAVFailure.changed }
        return bytes
    }
}

/// One unshared, flat Nextcloud folder, reviewed for one OneDrive page.
@_spi(ApplicationOwnership)
public struct NextcloudOneDriveFolderCopy: Sendable, CustomReflectable {
    let folder: NextcloudFolderCopySource
    public var name: String { folder.name }
    public var fileNames: [String] { folder.fileNames }
    public var byteCount: Int { Int(folder.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    func validate(before deadline: ContinuousClock.Instant,
                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        try await folder.validate(before: deadline, confirming: current)
    }

    func readFile(at index: Int, before deadline: ContinuousClock.Instant,
                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        try await folder.readFile(at: index, before: deadline, confirming: current)
    }
}

@_spi(ApplicationOwnership)
public struct NextcloudFolderUploadReport: Sendable {
    public let folder: WebDAVFolderCreationOutcome
    public let contents: CloudUploadGroupReport?
    public let needsSubfolderReview: Bool
}

struct WebDAVFileCopyIntent: PrivateProviderIntent {
    static let maximumBytes = 8_192
    let version: Int
    let id: UUID
    let account: Data
    let path: [String]
    let parentID: String
    let parentInstanceID: String
    let name: String
    let bytes: Int
    let digest: Data
    var recordName: String { "file-" + id.uuidString + ".json" }

    func validate() throws {
        let isValidSize = switch version {
        case 1: (0...CloudUploadGroupReport.maximumFileBytes).contains(bytes)
        case 2: bytes > CloudUploadGroupReport.maximumFileBytes && bytes <= NextcloudUploadSource.maximumBytes
        case 3: WebDAVChunkedUpload.nextcloud.stagedByteRange.contains(bytes)
        case 4: WebDAVChunkedUpload.ownCloudServer.stagedByteRange.contains(bytes)
        default: false
        }
        guard isValidSize, account.count == 32, digest.count == 32,
              WebDAVFolderIntent.validName(name), WebDAVFolderIntent.supportsParent(path),
              WebDAVResource.validFileID(parentID), WebDAVResource.validFileID(parentInstanceID),
              path.allSatisfy({ $0.removingPercentEncoding.flatMap(WebDAVServer.wireSegment) == $0 }) else {
            throw WebDAVFailure.activityUnavailable
        }
    }

    func overlaps(_ other: Self) -> Bool {
        WebDAVFolderIntent.matchesName(name, other.name)
            && (path == other.path || parentID == other.parentID && parentInstanceID == other.parentInstanceID)
    }

    func matchesParent(_ folder: WebDAVResource) -> Bool {
        folder.isIdentifiedUnsharedFolder && folder.path == path && folder.fileID == parentID && folder.instanceFileID == parentInstanceID
    }

    func matches(_ data: Data) -> Bool { data.count == bytes && Data(SHA256.hash(data: data)) == digest }
}

@_spi(ApplicationOwnership)
public struct WebDAVFileCopyReview: Identifiable, Sendable, CustomReflectable {
    let intent: WebDAVFileCopyIntent
    public var id: UUID { intent.id }
    public var displayName: String { (intent.path.compactMap(\.removingPercentEncoding) + [intent.name]).joined(separator: " / ") }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum WebDAVFileCopyOutcome: Sendable, Equatable {
    case created, createdWithLocalRecord, stoppedWithLocalRecord, needsReview
}

@_spi(ApplicationOwnership)
public enum WebDAVFileCopyState: Sendable, Equatable {
    case matchingBytes, otherItem, nameVacant, parentNotOpen
}

@_spi(ApplicationOwnership)
public struct WebDAVFileCopyHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<WebDAVFileCopyIntent>
    private static let nextcloud = PrivateProviderRecords.Namespace(leaf: "nextcloud-file-copy-records",
        marker: ".traverse-nextcloud-file-copies-v1", markerBytes: Data("Traverse Nextcloud file copies v1\n".utf8))
    private static let ownCloud = PrivateProviderRecords.Namespace(leaf: "owncloud-file-copy-records",
        marker: ".traverse-owncloud-file-copies-v1", markerBytes: Data("Traverse ownCloud file copies v1\n".utf8))
    let provider: WebDAVProvider
    private let records: PrivateProviderIntents<WebDAVFileCopyIntent>

    public init(stateDirectory: URL) { self.init(stateDirectory: stateDirectory, provider: .nextcloud) }

    public static func ownCloudServer(stateDirectory: URL) -> Self {
        .init(stateDirectory: stateDirectory, provider: .ownCloudServer)
    }

    private init(stateDirectory: URL, provider: WebDAVProvider) {
        self.provider = provider
        records = .init(stateDirectory: stateDirectory, namespace: provider == .ownCloudServer ? Self.ownCloud : Self.nextcloud)
    }

    func add(_ intent: WebDAVFileCopyIntent) async throws -> Reservation { try await perform { try await records.add(intent) } }
    func pending(account: Data) async throws -> [WebDAVFileCopyReview] {
        try await perform { try await records.pending(account: account).map { .init(intent: $0) } }
    }
    func reserve(_ review: WebDAVFileCopyReview) async throws -> Reservation { try await perform { try await records.reserve(review.intent) } }
    func retire(_ reservation: Reservation) async throws { try await perform { try await records.retire(reservation) } }

    private func perform<Value>(_ action: () async throws -> Value) async throws -> Value {
        do { return try await action() }
        catch PrivateProviderIntentFailure.overlapping { throw WebDAVFailure.fileCopyNeedsReview }
        catch let failure as WebDAVFailure { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch { throw WebDAVFailure.activityUnavailable }
    }
}
