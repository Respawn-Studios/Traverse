import CryptoKit
import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum R2OriginalTextSaveFailure: Error, Equatable, Sendable {
    case unavailable, unsupportedMetadata, changed, unchanged, backupUnavailable, backupCapacity, awaitingReview
}

struct R2OriginalTextMetadata: Codable, Equatable, Sendable {
    static let writeIDHeader = "x-amz-meta-traverse-write-id"
    private static let objectHeaders: Set<String> = ["x-amz-id-2", "x-amz-request-id", "x-amz-storage-class",
        S3UploadIntent.markerHeader, writeIDHeader]
    private static let excludedHTTPFields: Set<String> = ["cache-control", "content-disposition", "content-language", "expires"]

    let contentType: String
    let contentEncoding: String?
    let lastModified: String
    let publication: String?
    let writeID: String?

    init(_ reply: BoundedProviderHTTPS.Reply) throws {
        guard let names = reply.observedHeaderNames, names.isDisjoint(with: Self.excludedHTTPFields),
              names.allSatisfy({ !$0.hasPrefix("x-amz-") || Self.objectHeaders.contains($0) }),
              let mime = reply.headers["Content-Type"], let date = reply.headers["Last-Modified"],
              reply.headers["x-amz-storage-class"].map({ $0 == "STANDARD" }) != false
        else { throw R2OriginalTextSaveFailure.unsupportedMetadata }
        contentType = mime; contentEncoding = reply.headers["Content-Encoding"]; lastModified = date
        publication = reply.headers[S3UploadIntent.markerHeader]; writeID = reply.headers[Self.writeIDHeader]
        guard names.contains(Self.writeIDHeader) == (writeID != nil),
              names.contains(S3UploadIntent.markerHeader) == (publication != nil),
              names.contains("content-encoding") == (contentEncoding != nil),
              names.contains("x-amz-storage-class") == (reply.headers["x-amz-storage-class"] != nil),
              isSupported else { throw R2OriginalTextSaveFailure.unsupportedMetadata }
    }

    var isSupported: Bool {
        ["text/plain", "text/plain;charset=utf-8", "text/plain; charset=utf-8"].contains(contentType)
            && contentEncoding.map { $0 == "identity" } != false
            && S3HTTPDate.parse(lastModified[...]) != nil
            && publication.map(Self.isMarker) != false && writeID.map(Self.isMarker) != false
    }

    func replacementHeaders(writeID: String, bytes: Data) -> [String: String] {
        var headers = ["content-type": contentType, "x-amz-storage-class": "STANDARD", Self.writeIDHeader: writeID,
                       "content-md5": Data(Insecure.MD5.hash(data: bytes)).base64EncodedString()]
        headers["content-encoding"] = contentEncoding
        headers[S3UploadIntent.markerHeader] = publication
        return headers
    }

    func matchesReplacement(of before: Self, writeID: String) -> Bool {
        self.writeID == writeID && contentType == before.contentType && contentEncoding == before.contentEncoding
            && publication == before.publication
    }

    private static func isMarker(_ value: String) -> Bool {
        value.utf8.count == 36 && UUID(uuidString: value)?.uuidString.lowercased() == value
    }
}

struct R2OriginalTextObservation: Equatable, Sendable {
    let tag: WebDAVETag
    let metadata: R2OriginalTextMetadata
    let contents: TextDocumentValue

    static func strongTag(_ value: String) -> WebDAVETag? {
        guard value.utf8.count == 34, let tag = WebDAVETag(value), tag.isStrong,
              value.utf8.dropFirst().dropLast().allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { return nil }
        return tag
    }
}

@_spi(ApplicationOwnership)
public struct R2OriginalTextDraft: Sendable, CustomReflectable {
    public let name: String
    public var contents: TextDocumentValue { observed.contents }
    let account: Data
    let page: UUID
    let item: UUID
    let key: Data
    let observed: R2OriginalTextObservation
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct R2OriginalTextSaveIntent: PrivateProviderIntent {
    static let maximumBytes = 96 << 10
    let version: Int
    let id: UUID
    let account: Data
    let root: [Data]
    let parent: [Data]
    let name: Data
    let originalTag: String
    let originalMetadata: R2OriginalTextMetadata
    let original: Data
    let originalDigest: Data
    let submittedSize: Int
    let submittedDigest: Data

    var recordName: String { "original-text-save-" + id.uuidString + ".json" }
    var writeID: String { id.uuidString.lowercased() }
    var displayName: String { (parent + [name]).map { String(decoding: $0, as: UTF8.self) }.joined(separator: " › ") }
    var key: String { (root + parent + [name]).map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/") }

    static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    func validate() throws {
        let components = root + parent + [name]
        guard version == 1, account.count == 32, components.count <= 33, key.utf8.count <= 1_024,
              components.allSatisfy({ String(data: $0, encoding: .utf8).map(S3BucketTarget.validComponent) == true }),
              R2OriginalTextObservation.strongTag(originalTag) != nil, originalMetadata.isSupported,
              originalMetadata.writeID != writeID, original.count <= S3BucketSession.maximumTextBytes,
              originalDigest == Self.digest(original), (try? TextDocumentValue.original(original)) != nil,
              (0...S3BucketSession.maximumTextBytes).contains(submittedSize), submittedDigest.count == 32,
              submittedDigest != originalDigest else { throw R2OriginalTextSaveFailure.backupUnavailable }
    }

    func overlaps(_ other: Self) -> Bool { key.utf8.elementsEqual(other.key.utf8) }

    func visible(from root: [String], under parent: [String]) -> Bool {
        self.root == root.map { Data($0.utf8) } && self.parent.starts(with: parent.map { Data($0.utf8) })
    }

    func matchesSubmission(_ observed: R2OriginalTextObservation) -> Bool {
        observed.metadata.matchesReplacement(of: originalMetadata, writeID: writeID)
            && observed.contents.encoded.count == submittedSize && Self.digest(observed.contents.encoded) == submittedDigest
    }

    func matchesOriginal(_ observed: R2OriginalTextObservation) -> Bool {
        observed.tag.value == originalTag && observed.metadata == originalMetadata && observed.contents.encoded == original
    }
}

@_spi(ApplicationOwnership)
public struct R2OriginalTextSaveReview: Identifiable, Sendable, CustomReflectable {
    let intent: R2OriginalTextSaveIntent
    let verified: R2VerifiedOriginalTextBackup?
    let continuation: Continuation?

    struct Continuation: Sendable {
        let folder: S3BucketLocation
        let observed: R2OriginalTextObservation
    }

    init(intent: R2OriginalTextSaveIntent, verified: R2VerifiedOriginalTextBackup? = nil, continuation: Continuation? = nil) {
        self.intent = intent
        self.verified = verified
        self.continuation = continuation
    }

    public var id: UUID { intent.id }
    public var displayName: String { intent.displayName }
    public var filename: String { String(decoding: intent.name, as: UTF8.self) }
    public var backupByteCount: Int { intent.original.count }
    public var verifiedAt: Date? { verified?.verifiedAt }
    public var canContinueEditing: Bool { continuation != nil }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct R2VerifiedOriginalTextBackup: PrivateProviderIntent {
    static let maximumBytes = R2OriginalTextSaveIntent.maximumBytes + 2_048
    let version: Int
    let intent: R2OriginalTextSaveIntent
    let tag: String
    let verifiedAt: Date

    var id: UUID { intent.id }
    var account: Data { intent.account }
    var recordName: String { "verified-" + id.uuidString + ".json" }

    func validate() throws {
        try intent.validate()
        guard version == 1, R2OriginalTextObservation.strongTag(tag) != nil, verifiedAt.timeIntervalSinceReferenceDate.isFinite
        else { throw R2OriginalTextSaveFailure.backupUnavailable }
    }

    func overlaps(_ other: Self) -> Bool { id == other.id }
}

@_spi(ApplicationOwnership)
public struct R2OriginalTextSaveActivity: Sendable {
    public let entries: [R2OriginalTextSaveReview]
    public let verifiedBackupsUnavailable: Bool
}

@_spi(ApplicationOwnership)
public enum R2OriginalTextSaveOutcome: Sendable {
    case verified(R2OriginalTextSaveReview)
    case notSubmitted(R2OriginalTextSaveReview)
    case sawPreconditionFailure(R2OriginalTextSaveReview)
    case needsReview(R2OriginalTextSaveReview)
}

@_spi(ApplicationOwnership)
public enum R2OriginalTextSaveStatus: Equatable, Sendable {
    case matchingSubmission, matchingOriginal, missingObject, differentObject
}

/// One unresolved save can reserve a key. Verified saves keep their local
/// before-images separately, so the next check can reserve the same key.
@_spi(ApplicationOwnership)
public struct R2OriginalTextSaveHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<R2OriginalTextSaveIntent>
    typealias VerifiedReservation = ProviderRecordReservation<R2VerifiedOriginalTextBackup>
    enum ReviewReservation: Sendable {
        case pending(Reservation)
        case verified(VerifiedReservation)

        var intent: R2OriginalTextSaveIntent {
            switch self {
            case .pending(let record): record.intent
            case .verified(let record): record.intent.intent
            }
        }
    }

    private let records: ProviderIntentJournal<R2OriginalTextSaveIntent, R2OriginalTextSaveFailure>
    private let backups: ProviderIntentJournal<R2VerifiedOriginalTextBackup, R2OriginalTextSaveFailure>

    public init(stateDirectory: URL) {
        records = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "r2-original-text-saves",
            marker: ".traverse-r2-original-text-v1", markerBytes: Data("Traverse R2 original text backups v1\n".utf8)),
            overlapping: .awaitingReview, capacityReached: .backupCapacity, unavailable: .backupUnavailable)
        backups = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "r2-verified-text-backups",
            marker: ".traverse-r2-verified-text-backups-v1", markerBytes: Data("Traverse R2 verified text backups v1\n".utf8)),
            overlapping: .awaitingReview, capacityReached: .backupCapacity, unavailable: .backupUnavailable)
    }

    func add(_ intent: R2OriginalTextSaveIntent) async throws -> Reservation {
        try await backups.requireAvailableCapacity()
        return try await records.add(intent)
    }
    func activity(account: Data) async throws -> R2OriginalTextSaveActivity {
        let pending = try await records.pending(account: account, allowingMissingState: false)
        let saved: [R2VerifiedOriginalTextBackup]
        do { saved = try await backups.pending(account: account, allowingMissingState: false) }
        catch is CancellationError { throw CancellationError() }
        catch { return .init(entries: pending.map { .init(intent: $0) }, verifiedBackupsUnavailable: true) }
        let pendingIDs = Set(pending.map(\.id))
        let verified = saved.filter { !pendingIDs.contains($0.id) }.sorted { $0.verifiedAt > $1.verifiedAt }
        return .init(entries: pending.map { .init(intent: $0) } + verified.map { .init(intent: $0.intent, verified: $0) },
                     verifiedBackupsUnavailable: false)
    }

    func archive(_ reservation: Reservation, verified observation: R2OriginalTextObservation, in folder: S3BucketLocation) async throws
        -> R2OriginalTextSaveReview {
        let intent = reservation.intent
        guard intent.matchesSubmission(observation) else { throw R2OriginalTextSaveFailure.changed }
        try await records.revalidate(reservation)
        let backup = R2VerifiedOriginalTextBackup(version: 1, intent: intent, tag: observation.tag.value, verifiedAt: .now)
        let saved = try await backups.add(backup)
        defer { withExtendedLifetime(saved) {} }
        // Never release the active reservation before the before-image is
        // durable in the verified store. A partial transition stays safe.
        try await backups.revalidate(saved)
        try await records.retire(reservation)
        return .init(intent: intent, verified: backup, continuation: .init(folder: folder, observed: observation))
    }

    func reserve(_ review: R2OriginalTextSaveReview) async throws -> ReviewReservation {
        if let backup = review.verified { return .verified(try await backups.reserve(backup)) }
        return .pending(try await records.reserve(review.intent))
    }
    func revalidate(_ reservation: Reservation) async throws { try await records.revalidate(reservation) }

    func revalidate(_ reservation: ReviewReservation) async throws {
        switch reservation {
        case .pending(let record): try await records.revalidate(record)
        case .verified(let record): try await backups.revalidate(record)
        }
    }

    func retire(_ reservation: ReviewReservation) async throws {
        switch reservation {
        case .pending(let record):
            // A stop during archive retirement can leave both exact records.
            if let saved = try? await backups.pending(account: record.intent.account, allowingMissingState: false),
               let duplicate = saved.first(where: { $0.id == record.intent.id && $0.intent == record.intent }) {
                let held = try await backups.reserve(duplicate)
                try await backups.retire(held)
            }
            try await records.retire(record)
        case .verified(let record): try await backups.retire(record)
        }
    }

    /// This read can outlive the authorized connection which opened the opaque review.
    public func readBackup(_ review: R2OriginalTextSaveReview) async throws -> TextDocumentValue {
        let held = try await reserve(review)
        defer { withExtendedLifetime(held) {} }
        try await revalidate(held)
        try Task.checkCancellation()
        return try TextDocumentValue.original(held.intent.original)
    }
}
