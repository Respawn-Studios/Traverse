import Foundation

@_spi(ApplicationOwnership)
public enum PCloudRESTFolderRenameFailure: Error, Equatable, Sendable {
    case unavailable, invalidName, notEmpty, nameInUse, awaitingReview, activityUnavailable
}

struct PCloudFolderRenameIntent: PrivateProviderIntent {
    static let maximumBytes = 4_096
    let version: Int
    let id: UUID
    let account: Data
    let parent: PCloudFolderCreateParent
    let folderID: UInt64
    let oldNameBytes: Data
    let newNameBytes: Data
    let modified: String

    var recordName: String { "rename-folder-" + id.uuidString + ".json" }
    var oldName: String { String(decoding: oldNameBytes, as: UTF8.self) }
    var newName: String { String(decoding: newNameBytes, as: UTF8.self) }

    func validate() throws {
        guard version == 1, account.count == 32, parent.isValid, folderID > 0, folderID != parent.id,
              String(data: oldNameBytes, encoding: .utf8).map(PCloudFolderCreationRules.validName) == true,
              String(data: newNameBytes, encoding: .utf8).map(PCloudFolderCreationRules.validName) == true,
              PCloudFileUploadName.alias(oldName) != PCloudFileUploadName.alias(newName),
              (1...96).contains(modified.utf8.count),
              !modified.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw PCloudRESTFolderRenameFailure.activityUnavailable }
    }

    func matches(_ item: PCloudRESTListedItem, named name: String) -> Bool {
        item.folderID == folderID && item.parentFolderID == parent.id && item.name.utf8.elementsEqual(name.utf8)
    }

    func overlaps(_ other: Self) -> Bool {
        if folderID == other.folderID { return true }
        guard parent.id == other.parent.id else { return false }
        let names = [oldName, newName].map(PCloudFileUploadName.alias)
        return [other.oldName, other.newName].map(PCloudFileUploadName.alias).contains(where: names.contains)
    }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFolderRenameOffer: Sendable, CustomReflectable {
    let pageID: UUID
    let intent: PCloudFolderRenameIntent
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFolderRenameReview: Identifiable, Sendable, CustomReflectable {
    let intent: PCloudFolderRenameIntent
    public var id: UUID { intent.id }
    public var oldName: String { intent.oldName }
    public var newName: String { intent.newName }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum PCloudRESTFolderRenameOutcome: Sendable {
    case renamed(PCloudRESTListedItem, pendingReview: PCloudRESTFolderRenameReview?)
    case nameInUse(PCloudRESTFolderRenameReview?)
    case notSubmitted(PCloudRESTFolderRenameReview?)
    case needsReview(PCloudRESTFolderRenameReview)
}

@_spi(ApplicationOwnership)
public enum PCloudRESTFolderRenameStatus: Equatable, Sendable {
    case newName, originalName, unconfirmed
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFolderRenameHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<PCloudFolderRenameIntent>
    let journal: ProviderIntentJournal<PCloudFolderRenameIntent, PCloudRESTFolderRenameFailure>

    public init(stateDirectory: URL) {
        journal = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "pcloud-folder-renames",
            marker: ".traverse-pcloud-folder-rename-v1", markerBytes: Data("Traverse pCloud folder rename v1\n".utf8)),
            overlapping: .awaitingReview, unavailable: .activityUnavailable)
    }

    func add(_ intent: PCloudFolderRenameIntent) async throws -> Reservation { try await journal.add(intent) }
    func pending(account: Data) async throws -> [PCloudRESTFolderRenameReview] {
        try await journal.pending(account: account).map { .init(intent: $0) }
    }
    func reserve(_ review: PCloudRESTFolderRenameReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func revalidate(_ reservation: Reservation) async throws { try await journal.revalidate(reservation) }
    func retire(_ reservation: Reservation) async throws { try await journal.retire(reservation) }
    func retireIfPossible(_ reservation: Reservation) async -> PCloudRESTFolderRenameReview? {
        await journal.retireSettled(reservation) ? nil : PCloudRESTFolderRenameReview(intent: reservation.intent)
    }
}
