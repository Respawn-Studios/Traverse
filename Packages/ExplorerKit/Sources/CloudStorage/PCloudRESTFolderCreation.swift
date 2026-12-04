import CryptoKit
import ExplorerCore
import Foundation

@_spi(ApplicationOwnership)
public enum PCloudRESTFolderCreateFailure: Error, Equatable, Sendable {
    case unavailable, invalidName, nameInUse, changed, activityUnavailable, awaitingReview
}

enum PCloudFolderCreationRules {
    static func validName(_ name: String) -> Bool {
        (1...255).contains(name.utf8.count) && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\")
            && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func account(region: PCloudRESTRegion, userID: UInt64) -> Data {
        let location = region == .europe ? "2" : "1"
        return Data(SHA256.hash(data: Data("Traverse pCloud folder create v1\n\(location)\n\(userID)\n".utf8)))
    }
}

enum PCloudFolderRoute {
    static let maximumDepth = 16

    static func isValid(_ trail: [PCloudFolderLocation.Directory]) -> Bool {
        guard (1...maximumDepth).contains(trail.count), trail.first == .init(id: 0, name: "/"),
              Set(trail.map(\.id)).count == trail.count else { return false }
        return trail.dropFirst().allSatisfy { PCloudFolderCreationRules.validName($0.name) }
    }
}

struct PCloudFolderCreateParent: Codable, Equatable, Sendable {
    let id: UInt64
    let parentID: UInt64?
    let name: Data

    init?(_ item: PCloudRESTListedItem) {
        guard let id = item.folderID else { return nil }
        self.id = id
        parentID = item.parentFolderID
        name = Data(item.name.utf8)
        guard isValid else { return nil }
    }

    var isValid: Bool {
        if id == 0 { return (parentID == nil || parentID == 0) && name == Data("/".utf8) }
        return parentID == 0 && String(data: name, encoding: .utf8).map(PCloudFolderCreationRules.validName) == true
    }

    func matches(_ item: PCloudRESTListedItem) -> Bool {
        item.folderID == id && item.parentFolderID == parentID && name == Data(item.name.utf8)
    }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFolderCreateOffer: Sendable, CustomReflectable {
    let id: UUID
    let pageID: UUID
    let account: Data
    let parent: PCloudFolderCreateParent
    public let name: String
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct PCloudFolderCreateIntent: PrivateProviderIntent {
    static let maximumBytes = 4096
    let version: Int
    let id: UUID
    let account: Data
    let parent: PCloudFolderCreateParent
    let nameBytes: Data

    var recordName: String { "create-folder-" + id.uuidString + ".json" }
    var name: String { String(decoding: nameBytes, as: UTF8.self) }

    func validate() throws {
        guard version == 1, account.count == 32, parent.isValid,
              String(data: nameBytes, encoding: .utf8).map(PCloudFolderCreationRules.validName) == true
        else { throw PCloudRESTFolderCreateFailure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool { parent.id == other.parent.id && nameBytes == other.nameBytes }
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFolderCreateReview: Identifiable, Sendable, CustomReflectable {
    let intent: PCloudFolderCreateIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var parentName: String { String(decoding: intent.parent.name, as: UTF8.self) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum PCloudRESTFolderCreateOutcome: Sendable {
    case verified(PCloudRESTListedItem, pendingReview: PCloudRESTFolderCreateReview?)
    case nameInUse(PCloudRESTFolderCreateReview?)
    case notSubmitted(PCloudRESTFolderCreateReview?)
    case needsReview(PCloudRESTFolderCreateReview)
}

/// A cold intent without a returned ID can only report present observations.
@_spi(ApplicationOwnership)
public enum PCloudRESTFolderCreateStatus: Equatable, Sendable {
    case namePresent, nameNotObserved
}

@_spi(ApplicationOwnership)
public struct PCloudRESTFolderCreateHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<PCloudFolderCreateIntent>
    let journal: ProviderIntentJournal<PCloudFolderCreateIntent, PCloudRESTFolderCreateFailure>

    public init(stateDirectory: URL) {
        journal = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "pcloud-folder-creates",
            marker: ".traverse-pcloud-folder-create-v1", markerBytes: Data("Traverse pCloud folder creation v1\n".utf8)),
            overlapping: .awaitingReview, unavailable: .activityUnavailable)
    }

    func add(_ intent: PCloudFolderCreateIntent) async throws -> Reservation { try await journal.add(intent) }
    func pending(account: Data) async throws -> [PCloudRESTFolderCreateReview] {
        try await journal.pending(account: account).map { .init(intent: $0) }
    }
    func reserve(_ review: PCloudRESTFolderCreateReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func revalidate(_ reservation: Reservation) async throws { try await journal.revalidate(reservation) }
    func retire(_ reservation: Reservation) async throws { try await journal.retire(reservation) }
    func retireIfPossible(_ reservation: Reservation) async -> PCloudRESTFolderCreateReview? {
        await journal.retireSettled(reservation) ? nil : PCloudRESTFolderCreateReview(intent: reservation.intent)
    }
}
