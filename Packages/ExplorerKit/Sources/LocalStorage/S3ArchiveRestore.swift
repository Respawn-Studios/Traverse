import Foundation

@_spi(ApplicationOwnership)
public enum S3ArchiveRestoreOutcome: Sendable, Equatable {
    case accepted
    case needsReview
    case notSubmittedWithLocalRecord
}

struct S3ArchiveRestoreIntent: PrivateProviderIntent {
    static let maximumBytes = 4 << 10
    let formatVersion: Int
    let id: UUID
    let account: Data
    let parentComponents: [Data]
    let objectName: Data
    let objectVersion: String
    let etag: String
    let size: Int64
    let storageClass: String

    var recordName: String { "restore-" + id.uuidString + ".json" }
    var parent: [String] { parentComponents.map { String(decoding: $0, as: UTF8.self) } }
    var name: String { String(decoding: objectName, as: UTF8.self) }

    func validate() throws {
        guard formatVersion == 1, account.count == 32, parentComponents.count <= 32,
              parentComponents.allSatisfy({ String(data: $0, encoding: .utf8).map(S3BucketTarget.validComponent) == true }),
              String(data: objectName, encoding: .utf8).map(S3UploadIntent.acceptsName) == true,
              S3BucketTarget.prefix(parent).utf8.count + objectName.count <= 1_024,
              S3VersionListing.validVersion(objectVersion), objectVersion != "null",
              WebDAVETag(etag)?.isStrong == true, (0...Int64(S3BucketSession.maximumAmazonDownloadBytes)).contains(size),
              ["GLACIER", "DEEP_ARCHIVE"].contains(storageClass) else { throw S3Failure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool {
        parentComponents == other.parentComponents && objectName == other.objectName && objectVersion == other.objectVersion
    }

    func isVisible(under prefix: [String]) -> Bool {
        parentComponents.starts(with: prefix.map { Data($0.utf8) })
    }
}

@_spi(ApplicationOwnership)
public struct S3ArchiveRestoreRecord: Identifiable, Sendable, CustomReflectable {
    let intent: S3ArchiveRestoreIntent
    public var id: UUID { intent.id }
    public var displayName: String { (intent.parent + [intent.name]).joined(separator: " › ") }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3ArchiveRestoreHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<S3ArchiveRestoreIntent>
    private static let namespace = PrivateProviderRecords.Namespace(leaf: "s3-archive-activity",
        marker: ".traverse-s3-archive-v1", markerBytes: Data("Traverse S3 archive requests v1\n".utf8))
    private let records: PrivateProviderIntents<S3ArchiveRestoreIntent>

    public init(stateDirectory: URL) { records = .init(stateDirectory: stateDirectory, namespace: Self.namespace) }

    func add(_ intent: S3ArchiveRestoreIntent) async throws -> Reservation { try await perform { try await records.add(intent) } }
    func pending(account: Data) async throws -> [S3ArchiveRestoreRecord] {
        try await perform { try await records.pending(account: account).map { .init(intent: $0) } }
    }
    func reserve(_ record: S3ArchiveRestoreRecord) async throws -> Reservation {
        try await perform { try await records.reserve(record.intent) }
    }
    func retire(_ reservation: Reservation) async throws { try await perform { try await records.retire(reservation) } }

    private func perform<Value>(_ work: () async throws -> Value) async throws -> Value {
        do { return try await work() }
        catch PrivateProviderIntentFailure.overlapping { throw S3Failure.archiveRestoreNeedsReview }
        catch is CancellationError { throw CancellationError() }
        catch { throw S3Failure.activityUnavailable }
    }
}
