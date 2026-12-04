import CryptoKit
import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum KDriveRESTTextSaveFailure: Error, Equatable, Sendable {
    case unavailable, changed, invalidText, unchanged, backupUnavailable, awaitingReview
}

enum KDriveRESTTextRules {
    static let maximumBytes = 64 << 10

    static func validName(_ name: String) -> Bool {
        (1...255).contains(name.utf8.count) && !name.contains("/")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func textName(_ name: String) -> Bool { validName(name) && name.lowercased().hasSuffix(".txt") }

    static func privateTrail(_ trail: [KDriveRESTDirectory]) -> Bool {
        guard (2...8).contains(trail.count), let root = trail.first, root.id == 1, root.parentID == nil,
              root.visibility == "is_root", trail[1].visibility == "is_private_space",
              trail.dropFirst(2).allSatisfy({ $0.visibility == "is_in_private_space" }),
              Set(trail.map(\.id)).count == trail.count, trail.allSatisfy({ $0.id > 0 && validName($0.name) })
        else { return false }
        return zip(trail, trail.dropFirst()).allSatisfy { $0.0.id == $0.1.parentID }
    }

    static func validator(_ value: String) -> Bool {
        (16...32).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    static func textMIME(_ value: String) -> Bool {
        ["text/plain", "text/plain; charset=utf-8", "text/plain;charset=utf-8"].contains(value)
    }

    static func digest(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func accountBinding(_ account: KDriveRESTAccount) -> Data {
        digest(Data("Traverse kDrive REST original text save v1\n\(account.userID)\n\(account.organizationID)\n\(account.driveID)\n".utf8))
    }
}

struct KDriveRESTTextFile: Codable, Equatable, Sendable {
    let id: Int64
    let parentID: Int64
    let nameBytes: Data

    var name: String { String(decoding: nameBytes, as: UTF8.self) }
    var isValid: Bool {
        id > 1 && parentID > 1 && id != parentID
            && String(data: nameBytes, encoding: .utf8).map(KDriveRESTTextRules.textName) == true
    }
}

struct KDriveRESTTextFolder: Codable, Equatable, Sendable {
    let id: Int64
    let parentID: Int64?
    let nameBytes: Data
    let visibility: String

    init(_ directory: KDriveRESTDirectory) {
        id = directory.id
        parentID = directory.parentID
        nameBytes = Data(directory.name.utf8)
        visibility = directory.visibility
    }

    var directory: KDriveRESTDirectory {
        .init(id: id, name: String(decoding: nameBytes, as: UTF8.self), parentID: parentID, visibility: visibility)
    }

    var isValid: Bool { String(data: nameBytes, encoding: .utf8) != nil }
}

struct KDriveRESTTextRevision: Codable, Equatable, Sendable {
    let etag: String
    let byteCount: Int
    let mimeType: String

    var isValid: Bool {
        KDriveRESTTextRules.validator(etag) && (0...KDriveRESTTextRules.maximumBytes).contains(byteCount)
            && KDriveRESTTextRules.textMIME(mimeType)
    }
}

struct KDriveRESTTextObservation: Equatable, Sendable {
    let revision: KDriveRESTTextRevision
    let contents: TextDocumentValue
}

@_spi(ApplicationOwnership)
public struct KDriveRESTTextDraft: Sendable, CustomReflectable {
    let id: UUID
    let account: KDriveRESTAccount
    let connectionID: UUID
    let pageID: UUID
    let file: KDriveRESTTextFile
    let original: KDriveRESTTextObservation

    public var name: String { file.name }
    public var contents: TextDocumentValue { original.contents }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct KDriveRESTTextSaveIntent: PrivateProviderIntent {
    static let maximumBytes = 112 << 10
    let version: Int
    let id: UUID
    let account: Data
    let driveID: Int64
    let storedTrail: [KDriveRESTTextFolder]
    let file: KDriveRESTTextFile
    let originalRevision: KDriveRESTTextRevision
    let original: Data
    let originalDigest: Data
    let submittedSize: Int
    let submittedDigest: Data

    var recordName: String { "original-text-save-" + id.uuidString + ".json" }
    var trail: [KDriveRESTDirectory] { storedTrail.map(\.directory) }
    var displayName: String { (trail.dropFirst().map(\.name) + [file.name]).joined(separator: " › ") }

    func validate() throws {
        let trail = self.trail
        guard version == 1, account.count == 32, driveID > 0, storedTrail.allSatisfy(\.isValid),
              KDriveRESTTextRules.privateTrail(trail),
              file.isValid, trail.last?.id == file.parentID, !trail.contains(where: { $0.id == file.id }),
              originalRevision.isValid, original.count == originalRevision.byteCount,
              originalDigest == KDriveRESTTextRules.digest(original), (try? TextDocumentValue.original(original)) != nil,
              (0...KDriveRESTTextRules.maximumBytes).contains(submittedSize), submittedDigest.count == 32,
              submittedDigest != originalDigest else { throw KDriveRESTTextSaveFailure.backupUnavailable }
    }

    func overlaps(_ other: Self) -> Bool { driveID == other.driveID && file.id == other.file.id }

    func check(_ observed: KDriveRESTTextObservation) -> KDriveRESTTextSaveStatus {
        let encoded = observed.contents.encoded
        if observed.revision == originalRevision && encoded == original { return .matchingOriginal }
        if observed.revision.etag != originalRevision.etag, observed.revision.mimeType == originalRevision.mimeType,
           encoded.count == submittedSize, KDriveRESTTextRules.digest(encoded) == submittedDigest {
            return .matchingSubmission
        }
        return .differentObject
    }
}

struct KDriveRESTVerifiedTextBackup: PrivateProviderIntent {
    static let maximumBytes = KDriveRESTTextSaveIntent.maximumBytes + (4 << 10)
    let version: Int
    let intent: KDriveRESTTextSaveIntent
    let verifiedRevision: KDriveRESTTextRevision
    let verifiedAt: Date

    var account: Data { intent.account }
    var recordName: String { "verified-text-save-" + intent.id.uuidString + ".json" }

    func validate() throws {
        try intent.validate()
        guard version == 1, verifiedRevision.isValid, verifiedRevision.etag != intent.originalRevision.etag,
              verifiedRevision.mimeType == intent.originalRevision.mimeType,
              verifiedRevision.byteCount == intent.submittedSize,
              verifiedAt.timeIntervalSinceReferenceDate.isFinite else { throw KDriveRESTTextSaveFailure.backupUnavailable }
    }

    func overlaps(_ other: Self) -> Bool { intent.id == other.intent.id }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTTextSaveReview: Identifiable, Sendable, CustomReflectable {
    let intent: KDriveRESTTextSaveIntent
    let verifiedBackup: KDriveRESTVerifiedTextBackup?

    init(intent: KDriveRESTTextSaveIntent) {
        self.intent = intent
        verifiedBackup = nil
    }

    init(verifiedBackup: KDriveRESTVerifiedTextBackup) {
        intent = verifiedBackup.intent
        self.verifiedBackup = verifiedBackup
    }

    public var id: UUID { intent.id }
    public var displayName: String { intent.displayName }
    public var filename: String { intent.file.name }
    public var backupByteCount: Int { intent.original.count }
    public var verifiedAt: Date? { verifiedBackup?.verifiedAt }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTVerifiedTextSave: Sendable {
    public let review: KDriveRESTTextSaveReview
    public let nextDraft: KDriveRESTTextDraft?
    public let backupSettled: Bool
}

@_spi(ApplicationOwnership)
public enum KDriveRESTTextSaveOutcome: Sendable {
    case verified(KDriveRESTVerifiedTextSave)
    case notSubmitted(KDriveRESTTextSaveReview)
    case sawPreconditionFailure(KDriveRESTTextSaveReview)
    case needsReview(KDriveRESTTextSaveReview)
}

/// These are checked current observations. Matching submitted bytes does
/// not establish which request produced the observed revision.
@_spi(ApplicationOwnership)
public enum KDriveRESTTextSaveStatus: Equatable, Sendable {
    case matchingSubmission, matchingOriginal, differentObject
}

@_spi(ApplicationOwnership)
public struct KDriveRESTTextSaveActivity: Sendable {
    public let reviews: [KDriveRESTTextSaveReview]
    public let hasUnavailableRecords: Bool
}

@_spi(ApplicationOwnership)
public struct KDriveRESTTextSaveHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<KDriveRESTTextSaveIntent>

    enum ReviewReservation: Sendable {
        case active(Reservation)
        case verified(ProviderRecordReservation<KDriveRESTVerifiedTextBackup>)

        var review: KDriveRESTTextSaveReview {
            switch self {
            case .active(let held): .init(intent: held.intent)
            case .verified(let held): .init(verifiedBackup: held.intent)
            }
        }

        var intent: KDriveRESTTextSaveIntent { review.intent }
    }

    static let verifiedNamespace = PrivateProviderRecords.Namespace(leaf: "kdrive-verified-text-backups",
        marker: ".traverse-kdrive-verified-text-v1", markerBytes: Data("Traverse kDrive REST verified text backups v1\n".utf8))

    private let records: ProviderIntentJournal<KDriveRESTTextSaveIntent, KDriveRESTTextSaveFailure>
    private let backups: ProviderIntentJournal<KDriveRESTVerifiedTextBackup, KDriveRESTTextSaveFailure>
    let stateDirectory: URL

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        records = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "kdrive-original-text-saves",
            marker: ".traverse-kdrive-original-text-v1", markerBytes: Data("Traverse kDrive REST original text backups v1\n".utf8)),
            overlapping: .awaitingReview, unavailable: .backupUnavailable)
        backups = .init(stateDirectory: stateDirectory, namespace: Self.verifiedNamespace,
            overlapping: .awaitingReview, unavailable: .backupUnavailable)
    }

    func add(_ intent: KDriveRESTTextSaveIntent) async throws -> Reservation { try await records.add(intent) }

    func overlaps(_ rename: KDriveRESTRenameIntent) async throws -> Bool {
        try await records.contains(account: rename.account) {
            $0.file.id == rename.fileID || rename.touches($0.file.name, in: $0.trail)
        }
    }

    func overlaps(_ trash: KDriveFileTrashIntent) async throws -> Bool {
        try await records.contains(account: trash.account) { $0.file.id == trash.fileID || trash.touches($0.file.name, in: $0.trail) }
    }

    func retireUnsubmitted(_ reservation: Reservation) async -> Bool {
        await records.retireSettled(reservation)
    }

    func activity(account: Data) async throws -> KDriveRESTTextSaveActivity {
        let active: [KDriveRESTTextSaveIntent]?
        do { active = try await records.pending(account: account, allowingMissingState: false) }
        catch KDriveRESTTextSaveFailure.backupUnavailable { active = nil }
        let verified: [KDriveRESTVerifiedTextBackup]?
        do { verified = try await backups.pending(account: account, allowingMissingState: false) }
        catch KDriveRESTTextSaveFailure.backupUnavailable { verified = nil }
        guard active != nil || verified != nil else { throw KDriveRESTTextSaveFailure.backupUnavailable }
        let visibleActive = active ?? []
        let activeIDs = Set(visibleActive.map(\.id))
        let older = (verified ?? []).filter { !activeIDs.contains($0.intent.id) }.sorted {
            if $0.verifiedAt == $1.verifiedAt { return $0.intent.id.uuidString < $1.intent.id.uuidString }
            return $0.verifiedAt > $1.verifiedAt
        }
        return .init(reviews: visibleActive.map { .init(intent: $0) } + older.map { .init(verifiedBackup: $0) },
                     hasUnavailableRecords: active == nil || verified == nil)
    }

    func reserve(_ review: KDriveRESTTextSaveReview) async throws -> ReviewReservation {
        if let verified = review.verifiedBackup { return .verified(try await backups.reserve(verified)) }
        return .active(try await records.reserve(review.intent))
    }

    func revalidate(_ reservation: Reservation) async throws { try await records.revalidate(reservation) }

    func revalidate(_ reservation: ReviewReservation) async throws {
        switch reservation {
        case .active(let held): try await records.revalidate(held)
        case .verified(let held): try await backups.revalidate(held)
        }
    }

    func retire(_ reservation: ReviewReservation) async throws {
        switch reservation {
        case .active(let held): try await records.retire(held)
        case .verified(let held): try await backups.retire(held)
        }
    }

    func settle(_ active: Reservation, after observed: KDriveRESTTextObservation) async throws -> ReviewReservation {
        guard active.intent.check(observed) == .matchingSubmission else { throw KDriveRESTTextSaveFailure.changed }
        try await records.revalidate(active)
        let verified = KDriveRESTVerifiedTextBackup(version: 1, intent: active.intent,
            verifiedRevision: observed.revision, verifiedAt: Date())
        let backup = try await backups.add(verified)
        try await backups.revalidate(backup)
        // Keep the durable backup reserved before removing the exact active name.
        try await records.retire(active)
        try await backups.revalidate(backup)
        return .verified(backup)
    }
}
