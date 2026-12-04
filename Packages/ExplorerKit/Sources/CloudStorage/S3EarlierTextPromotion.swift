import CryptoKit
import FileOperations
import Foundation

struct S3EarlierTextPromotionVersion: Codable, Equatable, Sendable {
    let id: String
    let tag: String
    let count: Int
    let digest: Data

    init(id: String, tag: String, bytes: Data) throws {
        self.id = id
        self.tag = tag
        count = bytes.count
        digest = Self.sha256(bytes)
        guard isValid, Self.dataTag(bytes) == tag else { throw S3EarlierTextPromotionFailure.unsupportedTag }
    }

    var isValid: Bool {
        Self.numbered(id) && (0...S3BucketSession.maximumTextBytes).contains(count) && digest.count == 32
            && tag.utf8.count == 34 && tag.first == "\"" && tag.last == "\""
            && tag.utf8.dropFirst().dropLast().allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func matches(_ data: Data) -> Bool { data.count == count && Self.sha256(data) == digest && Self.dataTag(data) == tag }

    static func numbered(_ id: String) -> Bool { id != "null" && S3VersionListing.validVersion(id) }
    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
    static func dataTag(_ data: Data) -> String {
        "\"" + Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\""
    }
}

struct S3EarlierTextPromotionIntent: PrivateProviderIntent {
    static let maximumBytes = 128 << 10
    static let markerHeader = "x-amz-meta-traverse-promotion-id"

    let version: Int
    let id: UUID
    let account: Data
    let root: [Data]
    let parent: [Data]
    let name: Data
    let before: S3EarlierTextPromotionVersion
    let source: S3EarlierTextPromotionVersion
    let owner: String
    let mime: String
    let backup: Data

    var recordName: String { "earlier-text-" + id.uuidString + ".json" }
    var marker: String { id.uuidString.lowercased() }
    var key: String { (root + parent + [name]).map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/") }
    var displayName: String { (parent + [name]).map { String(decoding: $0, as: UTF8.self) }.joined(separator: " › ") }

    func validate() throws {
        let components = root + parent + [name]
        guard version == 1, account.count == 32, components.count <= 33, key.utf8.count <= 1_024,
              components.allSatisfy({ String(data: $0, encoding: .utf8).map(S3BucketTarget.validComponent) == true }),
              before.isValid, source.isValid, before.id != source.id, before.tag != source.tag, before.digest != source.digest,
              before.matches(backup), (try? TextDocumentValue.original(backup)) != nil,
              S3EarlierTextPromotionEligibility.acceptsMIME(mime), S3EarlierTextPromotionEligibility.canonicalOwner(owner)
        else { throw S3EarlierTextPromotionFailure.receiptUnavailable }
    }

    func overlaps(_ other: Self) -> Bool { key.utf8.elementsEqual(other.key.utf8) }

    func visible(from root: [String], under parent: [String]) -> Bool {
        self.root == root.map { Data($0.utf8) } && self.parent.starts(with: parent.map { Data($0.utf8) })
    }
}

@_spi(ApplicationOwnership)
public struct S3EarlierTextPromotionPlan: Sendable, CustomReflectable {
    let history: S3VersionHistory
    let selection: UUID
    let page: UUID
    let intent: S3EarlierTextPromotionIntent
    public var displayName: String { intent.displayName }
    public var filename: String { String(decoding: intent.name, as: UTF8.self) }
    public var priorVersionID: String { intent.before.id }
    public var earlierVersionID: String { intent.source.id }
    public var currentByteCount: Int { intent.before.count }
    public var earlierByteCount: Int { intent.source.count }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct S3EarlierTextPromotionReview: Identifiable, Sendable, CustomReflectable {
    let intent: S3EarlierTextPromotionIntent
    public var id: UUID { intent.id }
    public var displayName: String { intent.displayName }
    public var filename: String { String(decoding: intent.name, as: UTF8.self) }
    public var backupByteCount: Int { intent.backup.count }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum S3EarlierTextPromotionOutcome: Sendable {
    case verified(S3EarlierTextPromotionReview, versionID: String)
    case notSubmitted(S3EarlierTextPromotionReview)
    case sawPreconditionFailure(S3EarlierTextPromotionReview)
    case needsReview(S3EarlierTextPromotionReview)
}

@_spi(ApplicationOwnership)
public enum S3EarlierTextPromotionStatus: Equatable, Sendable {
    case matchingCurrentVersion(String)
    case previousVersionStillCurrent
    case needsReview
}

@_spi(ApplicationOwnership)
public struct S3EarlierTextPromotionActivity: Sendable {
    public let entries: [S3EarlierTextPromotionReview]
    public let isAtCapacity: Bool
}

@_spi(ApplicationOwnership)
public struct S3EarlierTextPromotionHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<S3EarlierTextPromotionIntent>
    private let journal: ProviderIntentJournal<S3EarlierTextPromotionIntent, S3EarlierTextPromotionFailure>

    public init(stateDirectory: URL) {
        journal = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "s3-earlier-text-promotions",
            marker: ".traverse-s3-earlier-text-v1", markerBytes: Data("Traverse S3 earlier text promotion v1\n".utf8)),
            overlapping: .awaitingReview, capacityReached: .capacityReached, unavailable: .receiptUnavailable)
    }

    func add(_ intent: S3EarlierTextPromotionIntent) async throws -> Reservation { try await journal.add(intent) }
    func activity(account: Data) async throws -> S3EarlierTextPromotionActivity {
        let report = try await journal.pendingWithCapacity(account: account, allowingMissingState: false)
        return .init(entries: report.entries.map { .init(intent: $0) }, isAtCapacity: report.isAtCapacity)
    }
    func reserve(_ review: S3EarlierTextPromotionReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func revalidate(_ reservation: Reservation) async throws { try await journal.revalidate(reservation) }
    func retire(_ reservation: Reservation) async throws { try await journal.retire(reservation) }
}
