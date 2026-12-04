import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum S3AWSOriginalTextSaveFailure: Error, Equatable, Sendable {
    case unavailable, changed, unchanged, historyLimit, receiptUnavailable, awaitingReview, capacityReached

    public var userMessage: String {
        switch self {
        case .unavailable: "This object or bucket does not meet the requirements for saving a version in place."
        case .changed: "The current S3 version or its protections changed. Your local draft is still here."
        case .unchanged: "The current S3 version already contains this text."
        case .historyLimit: "This object has more versions than Traverse can check for Save Version. You can keep editing your local draft."
        case .receiptUnavailable: "Traverse could not access its private S3 save record."
        case .awaitingReview: "Review this object’s pending save in the S3 connection that submitted it before saving another version."
        case .capacityReached: "S3 Save Activity storage is full. Review the existing records before saving again."
        }
    }
}

struct S3AWSOriginalTextVersion: Codable, Equatable, Sendable {
    let id: String
    let tag: String
    let size: Int64

    var isValid: Bool {
        S3EarlierTextPromotionVersion.numbered(id) && WebDAVETag(tag)?.isStrong == true && size >= 0
    }
}

@_spi(ApplicationOwnership)
public struct S3AWSOriginalTextDraft: Sendable, CustomReflectable {
    let origin: S3EditorDraft
    let page: UUID
    let account: Data
    let key: Data
    let owner: String
    let mime: String
    let previous: S3EarlierTextPromotionVersion
    let previousMarker: String?
    let priorVersions: [S3AWSOriginalTextVersion]
    public var name: String { origin.name }
    public var originalVersionID: String { previous.id }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct S3AWSOriginalTextSaveIntent: PrivateProviderIntent {
    static let maximumBytes = 104 << 10
    static let maximumPriorVersions = 4
    static let markerHeader = "x-amz-meta-traverse-save-id"

    let version: Int
    let id: UUID
    let account: Data
    let bucketBinding: Data
    let root: [Data]
    let parent: [Data]
    let name: Data
    let previous: S3EarlierTextPromotionVersion
    let previousMarker: String?
    let priorVersions: [S3AWSOriginalTextVersion]
    let owner: String
    let mime: String
    let original: Data
    let submittedBytes: Int
    let submittedDigest: Data
    let submittedTag: String

    var recordName: String { "aws-text-save-" + id.uuidString + ".json" }
    var marker: String { id.uuidString.lowercased() }
    var key: String { (root + parent + [name]).map { String(decoding: $0, as: UTF8.self) }.joined(separator: "/") }
    var displayName: String { (parent + [name]).map { String(decoding: $0, as: UTF8.self) }.joined(separator: " › ") }

    func validate() throws {
        let components = root + parent + [name]
        guard version == 1, account.count == 32, bucketBinding.count == 32, components.count <= 33, key.utf8.count <= 1_024,
              components.allSatisfy({ String(data: $0, encoding: .utf8).map(S3BucketTarget.validComponent) == true }),
              previous.isValid, previousMarker.map(Self.isMarker) != false, previousMarker != marker,
              previous.matches(original), (try? TextDocumentValue.original(original))?.format.encoding == .utf8,
              (1...Self.maximumPriorVersions).contains(priorVersions.count), priorVersions.allSatisfy(\.isValid),
              Set(priorVersions.map(\.id)).count == priorVersions.count,
              priorVersions.contains(.init(id: previous.id, tag: previous.tag, size: Int64(previous.count))),
              S3EarlierTextPromotionEligibility.acceptsMIME(mime), S3EarlierTextPromotionEligibility.canonicalOwner(owner),
              (0...S3BucketSession.maximumTextBytes).contains(submittedBytes), submittedDigest.count == 32,
              submittedDigest != previous.digest, submittedTag != previous.tag,
              submittedTag.utf8.count == 34, WebDAVETag(submittedTag)?.isStrong == true
        else { throw S3AWSOriginalTextSaveFailure.receiptUnavailable }
    }

    static func isMarker(_ value: String) -> Bool { UUID(uuidString: value)?.uuidString.lowercased() == value }

    func visible(from root: [String], under parent: [String]) -> Bool {
        self.root == root.map { Data($0.utf8) } && self.parent.starts(with: parent.map { Data($0.utf8) })
    }

    func overlaps(_ other: Self) -> Bool { key.utf8.elementsEqual(other.key.utf8) }

    func matchesSubmitted(_ bytes: Data) -> Bool {
        bytes.count == submittedBytes && S3EarlierTextPromotionVersion.sha256(bytes) == submittedDigest
            && S3EarlierTextPromotionVersion.dataTag(bytes) == submittedTag
    }
}

@_spi(ApplicationOwnership)
public struct S3AWSOriginalTextSaveReview: Sendable, Identifiable, CustomReflectable {
    let intent: S3AWSOriginalTextSaveIntent
    public var id: UUID { intent.id }
    public var displayName: String { intent.displayName }
    public var originalVersionID: String { intent.previous.id }
    public var filename: String { String(decoding: intent.name, as: UTF8.self) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum S3AWSOriginalTextSaveState: Equatable, Sendable {
    case verifiedCurrentVersion(String), priorVersionStillCurrent, needsReview
}

@_spi(ApplicationOwnership)
public struct S3AWSOriginalTextSaveReceipt: Sendable, CustomReflectable {
    public let versionID: String
    public let canSaveAnotherVersion: Bool
    let account: Data
    let key: Data
    let folder: S3BucketLocation
    let tag: String
    let contents: TextDocumentValue
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum S3AWSOriginalTextSaveOutcome: Sendable {
    case verified(S3AWSOriginalTextSaveReceipt, localRecordRetained: Bool)
    case refused
    case stoppedWithLocalRecord
    case needsReview
}

@_spi(ApplicationOwnership)
public struct S3AWSOriginalTextSaveHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<S3AWSOriginalTextSaveIntent>
    private let journal: ProviderIntentJournal<S3AWSOriginalTextSaveIntent, S3AWSOriginalTextSaveFailure>

    public init(stateDirectory: URL) {
        journal = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "s3-original-text-saves",
            marker: ".traverse-s3-original-text-v1", markerBytes: Data("Traverse S3 original text save v1\n".utf8)),
            overlapping: .awaitingReview, capacityReached: .capacityReached, unavailable: .receiptUnavailable)
    }

    func add(_ intent: S3AWSOriginalTextSaveIntent) async throws -> Reservation {
        try await journal.add(intent) { reserved, candidate in
            reserved.bucketBinding == candidate.bucketBinding && reserved.overlaps(candidate)
        }
    }
    func pending(account: Data) async throws -> [S3AWSOriginalTextSaveReview] {
        try await journal.pending(account: account, allowingMissingState: false).map { .init(intent: $0) }
    }
    func reserve(_ review: S3AWSOriginalTextSaveReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func revalidate(_ reservation: Reservation) async throws { try await journal.revalidate(reservation) }
    func retire(_ reservation: Reservation) async throws { try await journal.retire(reservation) }
}
