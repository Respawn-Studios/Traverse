import CryptoKit
import Darwin
import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public struct S3UploadSource: Sendable, CustomReflectable {
    public static let maximumBytes = CloudUploadGroupReport.maximumFileBytes
    public static let maximumSingleFileBytes = CloudDownloadProducer.maximumBufferedBytes
    public static let maximumStagedFileBytes = 64 << 20
    static let stagedSizes = (maximumSingleFileBytes + 1)...maximumStagedFileBytes
    private let source: ResidentLocalFileSource
    private let access: any Sendable
    public var name: String { source.url.lastPathComponent }
    public var byteCount: Int { source.byteCount }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching selection: FileOperationSelection? = nil, listedRow: FileEntry? = nil,
                               allowsStagedFile: Bool = false) async throws -> Self {
        try await work {
            let maximum = allowsStagedFile ? maximumStagedFileBytes : maximumSingleFileBytes
            let source = try ResidentLocalFileSource.observe(url, maximumBytes: maximum, excluding: roots,
                matching: selection, listedRow: listedRow,
                check: { try Task.checkCancellation() })
            guard source.byteCount > 0 else { throw S3Failure.localUploadUnavailable }
            return .init(source: source, access: access)
        }
    }

    func read(excluding roots: [URL]) async throws -> Data {
        guard byteCount <= Self.maximumSingleFileBytes else { throw S3Failure.responseLimit }
        return try await Self.work {
            defer { withExtendedLifetime(access) {} }
            return try source.read(excluding: roots, check: { try Task.checkCancellation() })
        }
    }

    func stage(excluding roots: [URL], into spool: ProviderTransferSpool) async throws -> ProviderStagedTransferBody {
        try await Self.work {
            defer { withExtendedLifetime(access) {} }
            let check: () throws -> Void = { try Task.checkCancellation() }
            return try source.withRegularFile(excluding: roots, check: check) { try spool.capture($0, check: check) }
        }
    }

    func validate(excluding roots: [URL]) async throws {
        try await Self.work {
            defer { withExtendedLifetime(access) {} }
            try source.validate(excluding: roots, check: { try Task.checkCancellation() })
        }
    }

    fileprivate static func work<Value: Sendable>(_ operation: @escaping @Sendable () throws -> Value) async throws -> Value {
        let worker = Task.detached(priority: .userInitiated) {
            do { return try DatalessFilePolicy.withoutMaterialization { try operation() } }
            catch ResidentLocalFileSource.Failure.changed { throw S3Failure.localUploadChanged }
            catch ResidentLocalFileSource.Failure.tooLarge { throw S3Failure.responseLimit }
            catch ResidentUploadFolder.Failure.changed { throw S3Failure.localUploadChanged }
            catch let failure as S3Failure { throw failure }
            catch is CancellationError { throw CancellationError() }
            catch { throw S3Failure.localUploadUnavailable }
        }
        return try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }
}

@_spi(ApplicationOwnership)
public enum S3StagedUploadProgress: Sendable {
    case transmitting(Int, total: Int)
    case verifying(total: Int)
}

typealias S3UploadProgressHandler = @MainActor @Sendable (S3StagedUploadProgress) -> Void

@_spi(ApplicationOwnership)
public struct S3UploadFolder: Sendable, CustomReflectable {
    private let folder: ResidentUploadFolder
    var files: [CloudUploadGroup.File<ResidentLocalFileSource>] { folder.files }
    public var name: String { folder.name }
    public var fileNames: [String] { folder.fileNames }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public static func observe(_ url: URL, excluding roots: [URL], retaining access: any Sendable,
                               matching selection: FileOperationSelection? = nil) async throws -> Self {
        try await S3UploadSource.work {
            do {
                return .init(folder: try ResidentUploadFolder.observe(url, excluding: roots, retaining: access,
                    acceptsName: S3UploadIntent.acceptsName, matches: S3UploadIntent.namesMatch, allowsEmptyFiles: false,
                    matching: selection))
            } catch ResidentUploadFolder.Failure.changed { throw S3Failure.localUploadChanged }
            catch is CancellationError { throw CancellationError() }
            catch { throw S3Failure.invalidUploadFolder }
        }
    }

    func validate(excluding roots: [URL]) async throws {
        try await S3UploadSource.work { try folder.validate(excluding: roots) }
    }

    func read(_ file: ResidentLocalFileSource, excluding roots: [URL]) async throws -> Data {
        try await S3UploadSource.work { try folder.read(file, excluding: roots) }
    }
}

@_spi(ApplicationOwnership)
public struct S3FolderUploadReport: Sendable {
    public let folder: S3UploadOutcome
    public let files: CloudUploadGroupReport?
}

@_spi(ApplicationOwnership)
public enum S3EmptyItemKind: String, Sendable, Codable {
    case textFile, folder

    public func acceptsName(_ name: String) -> Bool {
        S3UploadIntent.acceptsName(name)
    }

    var suffix: String { self == .folder ? "/" : "" }
}

struct S3UploadIntent: PrivateProviderIntent {
    static let maximumBytes = 4 << 10
    static let markerHeader = "x-amz-meta-traverse-publication"
    static let checksumCopyRepresentation = 5
    static let stagedUploadRepresentation = 6
    static let maximumChecksumCopyBytes = 512 << 20

    let version: Int
    let id: UUID
    let account: Data
    let parentComponents: [Data]?
    let name: String
    let byteCount: Int
    let digest: Data
    let emptyItem: S3EmptyItemKind?
    var recordName: String { "upload-" + id.uuidString + ".json" }
    var marker: String { id.uuidString.lowercased() }
    var usesServerChecksum: Bool { version == Self.checksumCopyRepresentation }
    var isStagedUpload: Bool { version == Self.stagedUploadRepresentation }
    var isCloudflareFile: Bool {
        guard !usesServerChecksum, !isStagedUpload else { return false }
        switch emptyItem {
        case .textFile: return byteCount == 0
        case nil: return (1...S3BucketSession.maximumCloudflareUploadBytes).contains(byteCount)
        case .folder: return false
        }
    }
    var parent: [String] { (parentComponents ?? []).map { String(decoding: $0, as: UTF8.self) } }

    static func acceptsName(_ name: String) -> Bool {
        S3BucketTarget.validComponent(name) && name.utf8.count <= 180
            && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    static func namesMatch(_ lhs: String, _ rhs: String) -> Bool {
        lhs.compare(rhs, options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
    }

    static func representation(parentIsEmpty: Bool, byteCount: Int, emptyItem: S3EmptyItemKind?) -> Int {
        if emptyItem != nil { return 3 }
        if byteCount > S3UploadSource.maximumBytes { return 4 }
        return parentIsEmpty ? 1 : 2
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.version == rhs.version && lhs.id == rhs.id && lhs.account == rhs.account
            && lhs.parentComponents == rhs.parentComponents && lhs.name.utf8.elementsEqual(rhs.name.utf8)
            && lhs.byteCount == rhs.byteCount && lhs.digest == rhs.digest && lhs.emptyItem == rhs.emptyItem
    }
    func validate() throws {
        let validParent = parentComponents.map { (1...32).contains($0.count) } ?? true
        let validRepresentation: Bool
        if let emptyItem {
            validRepresentation = version == 3 && byteCount == 0 && digest == Data(SHA256.hash(data: Data()))
                && emptyItem.acceptsName(name) && (emptyItem != .folder || (parentComponents?.count ?? 0) < 32)
        } else if usesServerChecksum {
            validRepresentation = (S3UploadSource.maximumBytes + 1...Self.maximumChecksumCopyBytes).contains(byteCount)
        } else if isStagedUpload {
            validRepresentation = S3UploadSource.stagedSizes.contains(byteCount)
        } else {
            validRepresentation = version == Self.representation(parentIsEmpty: parentComponents == nil,
                byteCount: byteCount, emptyItem: nil) && (1...S3UploadSource.maximumSingleFileBytes).contains(byteCount)
        }
        guard validRepresentation, validParent, account.count == 32, digest.count == 32,
              (parentComponents ?? []).allSatisfy({ String(data: $0, encoding: .utf8).map(S3BucketTarget.validComponent) == true }),
              S3BucketTarget.prefix(parent).utf8.count + name.utf8.count + (emptyItem?.suffix.utf8.count ?? 0) <= 1_024,
              Self.acceptsName(name)
        else { throw S3Failure.activityUnavailable }
    }
    func overlaps(_ other: Self) -> Bool { parentComponents == other.parentComponents && Self.namesMatch(name, other.name) }
    func isVisible(in folder: S3BucketLocation) -> Bool {
        (parentComponents ?? []).starts(with: folder.components.map { Data($0.utf8) })
    }
}

@_spi(ApplicationOwnership)
public enum S3UploadOutcome: Sendable, Equatable {
    case created, createdWithLocalRecord, nameInUse, needsReview, stoppedWithLocalRecord

    func groupOutcome() throws -> CloudUploadGroup.Outcome {
        switch self {
        case .created: .verified
        case .createdWithLocalRecord: .verifiedWithRecord
        case .nameInUse: throw S3Failure.nameInUse
        case .needsReview: .unconfirmed
        case .stoppedWithLocalRecord: .stoppedWithRecord
        }
    }
}

@_spi(ApplicationOwnership)
public enum S3UploadStatus: Sendable, Equatable {
    case matchingObject, missingObject, differentObject
}

@_spi(ApplicationOwnership)
public struct S3UploadReview: Identifiable, Sendable, CustomReflectable {
    let intent: S3UploadIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var displayName: String { (intent.parent + [intent.name + (intent.emptyItem?.suffix ?? "")]).joined(separator: " › ") }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3UploadHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<S3UploadIntent>
    private static let namespace = PrivateProviderRecords.Namespace(leaf: "s3-upload-activity",
        marker: ".traverse-s3-upload-v1", markerBytes: Data("Traverse S3 upload records v1\n".utf8))
    private let records: PrivateProviderIntents<S3UploadIntent>
    private let stateDirectory: URL

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        records = .init(stateDirectory: stateDirectory, namespace: Self.namespace)
    }
    func stage(bytes: Int) async throws -> ProviderTransferSpool {
        try await ProviderTransferSpool.openS3Upload(in: stateDirectory, expectedBytes: bytes)
    }
    func add(_ intent: S3UploadIntent) async throws -> Reservation { try await perform { try await records.add(intent) } }
    func pending(account: Data) async throws -> [S3UploadReview] {
        try await perform { try await records.pending(account: account).map { .init(intent: $0) } }
    }
    func reserve(_ review: S3UploadReview) async throws -> Reservation { try await perform { try await records.reserve(review.intent) } }
    func retire(_ reservation: Reservation) async throws { try await perform { try await records.retire(reservation) } }

    private func perform<Value>(_ work: () async throws -> Value) async throws -> Value {
        do { return try await work() }
        catch PrivateProviderIntentFailure.overlapping { throw S3Failure.uploadNeedsReview }
        catch is CancellationError { throw CancellationError() }
        catch { throw S3Failure.activityUnavailable }
    }
}
