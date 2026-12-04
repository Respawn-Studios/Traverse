import Foundation

@_spi(ApplicationOwnership)
public enum KDriveRESTFileTrashFailure: Error, Equatable, Sendable {
    case unavailable, awaitingReview, activityUnavailable

    public var userMessage: String {
        switch self {
        case .unavailable: "kDrive hasn’t confirmed that you can move this file to Trash."
        case .awaitingReview: "Check the earlier kDrive change for this file before trying again."
        case .activityUnavailable: "Traverse couldn’t access its local kDrive Trash Activity."
        }
    }
}

struct KDriveNamespaceFileRevision: Codable, Equatable, Sendable {
    let creation: KDriveRESTRenameFolderStamp
    let content: KDriveRESTRenameRevision
    let etag: String

    var isValid: Bool { creation.isValid && content.isValid && KDriveRESTTextRules.validator(etag) }
}

struct KDriveFileTrashIntent: PrivateProviderIntent {
    static let maximumBytes = 16 << 10

    let version: Int
    let id: UUID
    let account: Data
    let storedTrail: [KDriveRESTTextFolder]
    let fileID: Int64
    let nameBytes: Data
    let revision: KDriveNamespaceFileRevision

    var recordName: String { "kdrive-trash-file-" + id.uuidString + ".json" }
    var name: String { String(decoding: nameBytes, as: UTF8.self) }
    var trail: [KDriveRESTDirectory] { storedTrail.map(\.directory) }
    var parentID: Int64? { storedTrail.last?.id }

    func validate() throws {
        guard version == 1, account.count == 32, storedTrail.allSatisfy(\.isValid),
              KDriveRESTTextRules.privateTrail(trail), fileID > 1, !storedTrail.contains(where: { $0.id == fileID }),
              String(data: nameBytes, encoding: .utf8).map(KDriveRESTFileCopyIntent.validName) == true,
              revision.isValid else { throw KDriveRESTFileTrashFailure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool {
        fileID == other.fileID || touches(other.name, in: other.trail)
    }

    func touches(_ name: String, in trail: [KDriveRESTDirectory]) -> Bool {
        parentID == trail.last?.id
            && KDriveRESTFileCopyIntent.comparisonName(self.name) == KDriveRESTFileCopyIntent.comparisonName(name)
    }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTFileTrashOffer: Sendable, CustomReflectable {
    let pageID: UUID
    let intent: KDriveFileTrashIntent
    public var name: String { intent.name }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTFileTrashReview: Identifiable, Sendable, CustomReflectable {
    let intent: KDriveFileTrashIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var folderName: String { intent.trail.last?.name ?? "" }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum KDriveRESTFileTrashOutcome: Equatable, Sendable {
    case moved(localRecordRetained: Bool)
    case notSubmitted(localRecordRetained: Bool)
    case needsReview
}

@_spi(ApplicationOwnership)
public enum KDriveRESTFileTrashStatus: Equatable, Sendable {
    case inTrash, inOriginalFolder, unconfirmed
}

@_spi(ApplicationOwnership)
public struct KDriveRESTFileTrashHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<KDriveFileTrashIntent>
    let stateDirectory: URL
    let journal: ProviderIntentJournal<KDriveFileTrashIntent, KDriveRESTFileTrashFailure>

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        journal = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "kdrive-file-trash",
            marker: ".traverse-kdrive-file-trash-v1", markerBytes: Data("Traverse kDrive file Trash v1\n".utf8)),
            overlapping: .awaitingReview, unavailable: .activityUnavailable)
    }

    func overlaps(account: Data, fileID: Int64? = nil, name: String, in trail: [KDriveRESTDirectory]) async throws -> Bool {
        try await journal.contains(account: account) { $0.fileID == fileID || $0.touches(name, in: trail) }
    }

    func overlaps(_ rename: KDriveRESTRenameIntent) async throws -> Bool {
        try await journal.contains(account: rename.account) { $0.fileID == rename.fileID || rename.touches($0.name, in: $0.trail) }
    }

    func add(_ intent: KDriveFileTrashIntent) async throws -> Reservation { try await journal.add(intent) }
    func pending(account: Data) async throws -> [KDriveRESTFileTrashReview] {
        try await journal.pending(account: account).map { .init(intent: $0) }
    }
    func reserve(_ review: KDriveRESTFileTrashReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func revalidate(_ held: Reservation) async throws { try await journal.revalidate(held) }
    func retire(_ held: Reservation) async throws { try await journal.retire(held) }
    func retireSettled(_ held: Reservation) async -> Bool { await journal.retireSettled(held) }
}
