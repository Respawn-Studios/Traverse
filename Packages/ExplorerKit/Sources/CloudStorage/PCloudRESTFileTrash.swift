import Foundation

@_spi(ApplicationOwnership)
public enum PCloudRESTFileTrashFailure: Error, Equatable, Sendable {
    case unavailable, awaitingReview, activityUnavailable
}

struct PCloudFileTrashIntent: PrivateProviderIntent {
    static let maximumBytes = 16 << 10

    let version: Int
    let id: UUID
    let account: Data
    let parent: PCloudRecordedFolder
    let fileID: UInt64
    let literalName: Data
    let byteCount: UInt64
    let contentHash: UInt64
    let modified: String

    var recordName: String { "trash-file-" + id.uuidString + ".json" }
    var name: String { String(decoding: literalName, as: UTF8.self) }

    func validate() throws {
        guard version == 1, account.count == 32, parent.isValid, fileID > 0,
              String(data: literalName, encoding: .utf8).map(PCloudFolderCreationRules.validName) == true,
              (1...96).contains(modified.utf8.count),
              !modified.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw PCloudRESTFileTrashFailure.activityUnavailable }
    }

    func matches(_ file: PCloudRESTListedItem, at parent: UInt64) -> Bool {
        file.fileID == fileID && file.parentFolderID == parent && file.name.utf8.elementsEqual(literalName)
            && file.byteCount == byteCount && file.contentHash == contentHash && file.modified == modified
    }

    func overlaps(_ other: Self) -> Bool { fileID == other.fileID }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFileTrashOffer: Sendable, CustomReflectable {
    let pageID: UUID
    let intent: PCloudFileTrashIntent
    public var name: String { intent.name }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFileTrashReview: Identifiable, Sendable, CustomReflectable {
    let intent: PCloudFileTrashIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum PCloudRESTFileTrashOutcome: Sendable {
    case moved(pendingReview: PCloudRESTFileTrashReview?)
    case declined(PCloudRESTFileTrashReview?)
    case notSubmitted(PCloudRESTFileTrashReview?)
    case needsReview(PCloudRESTFileTrashReview)
}

@_spi(ApplicationOwnership)
public enum PCloudRESTFileTrashStatus: Equatable, Sendable {
    case inTrash, inOriginalFolder, unconfirmed
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFileTrashHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<PCloudFileTrashIntent>
    let journal: ProviderIntentJournal<PCloudFileTrashIntent, PCloudRESTFileTrashFailure>

    public init(stateDirectory: URL) {
        journal = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "pcloud-file-trash",
            marker: ".traverse-pcloud-file-trash-v1", markerBytes: Data("Traverse pCloud file Trash v1\n".utf8)),
            overlapping: .awaitingReview, unavailable: .activityUnavailable)
    }

    func checkForPreviousRequest(_ intent: PCloudFileTrashIntent) async throws {
        guard try await !journal.contains(account: intent.account, matching: intent.overlaps) else {
            throw PCloudRESTFileTrashFailure.awaitingReview
        }
    }

    func add(_ intent: PCloudFileTrashIntent) async throws -> Reservation { try await journal.add(intent) }
    func pending(account: Data) async throws -> [PCloudRESTFileTrashReview] {
        try await journal.pending(account: account).map { .init(intent: $0) }
    }
    func reserve(_ review: PCloudRESTFileTrashReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func revalidate(_ reservation: Reservation) async throws { try await journal.revalidate(reservation) }
    func retire(_ reservation: Reservation) async throws { try await journal.retire(reservation) }

    func retireIfPossible(_ reservation: Reservation) async -> PCloudRESTFileTrashReview? {
        await journal.retireSettled(reservation) ? nil : PCloudRESTFileTrashReview(intent: reservation.intent)
    }
}
