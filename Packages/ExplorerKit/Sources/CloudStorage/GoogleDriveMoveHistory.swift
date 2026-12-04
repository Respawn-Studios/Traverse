import CryptoKit
import Foundation

struct GoogleDriveMoveIntent: GoogleDriveFileActivityIntent {
    struct FolderContents: Codable, Equatable, Sendable {
        static let maximumFiles = 8
        let count: Int
        let revisionsDigest: Data
        let contentsDigest: Data

        init(members: [GoogleDriveItemRevision]) throws {
            guard (1...Self.maximumFiles).contains(members.count),
                  members.allSatisfy({ $0.isValid && !$0.isFolder }),
                  Set(members.map(\.id)).count == members.count else { throw GoogleDriveFailure.moveFolderNotEmpty }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let ordered = members.sorted { $0.id < $1.id }
            count = members.count
            revisionsDigest = Data(SHA256.hash(data: try encoder.encode(ordered)))
            // Drive can change a child's metadata version while reapplying
            // permissions. The result still has to retain the same file heads.
            let contents = ordered.map { Member(id: $0.id, name: $0.name, mimeType: $0.mimeType,
                headRevisionID: $0.headRevisionID) }
            contentsDigest = Data(SHA256.hash(data: try encoder.encode(contents)))
        }

        private struct Member: Encodable {
            let id: String
            let name: String
            let mimeType: String
            let headRevisionID: String?
        }

        var isValid: Bool { (1...Self.maximumFiles).contains(count) && revisionsDigest.count == 32 && contentsDigest.count == 32 }
    }

    let version: Int
    let id: UUID
    let accountBinding: Data
    let item: GoogleDriveItemRevision
    let sourceTrail: [String]
    let destinationTrail: [String]
    let folderContents: FolderContents?

    static let maximumRecordBytes = 8_192
    static let outstandingFailure = GoogleDriveFailure.moveNeedsReview
    var recordName: String { "move-" + id.uuidString + ".json" }

    private enum CodingKeys: String, CodingKey {
        case version, id, accountBinding, sourceTrail, destinationTrail, folderContents
        case item = "file"
    }

    init(id: UUID, accountBinding: Data, item: GoogleDriveItemRevision, sourceTrail: [String],
         destinationTrail: [String], folderContents: FolderContents? = nil) {
        self.version = item.isFolder ? (folderContents == nil ? 2 : 3) : 1
        self.id = id
        self.accountBinding = accountBinding
        self.item = item
        self.sourceTrail = sourceTrail
        self.destinationTrail = destinationTrail
        self.folderContents = folderContents
    }

    func conflicts(with other: Self) -> Bool {
        item.id == other.item.id || (destinationTrail.last == other.destinationTrail.last && item.name == other.item.name)
    }

    func validate() throws {
        func validTrail(_ trail: [String]) -> Bool {
            (1...8).contains(trail.count) && Set(trail).count == trail.count
                && trail.allSatisfy { $0 != item.id && GoogleDriveDesktopPicker.validFileID($0) }
        }
        let expectedVersion = item.isFolder ? (folderContents == nil ? 2 : 3) : 1
        guard version == expectedVersion, folderContents.map({ item.isFolder && $0.isValid }) != false,
              accountBinding.count == 32, item.isValid,
              validTrail(sourceTrail), validTrail(destinationTrail), sourceTrail.first == destinationTrail.first,
              sourceTrail.last != destinationTrail.last else { throw GoogleDriveFailure.receiptUnavailable }
    }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveMoveSelection: Sendable {
    let intent: GoogleDriveMoveIntent
    let sourceVersion: String
    let destinationVersion: String
    let sourcePage: UUID
    let destinationPage: UUID
    let session: UUID

    public var name: String { intent.item.name }
    public var isFolder: Bool { intent.item.isFolder }
    public var filesInFolder: Int { intent.folderContents?.count ?? 0 }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveMoveReview: Identifiable, Sendable {
    let intent: GoogleDriveMoveIntent
    public var id: UUID { intent.id }
    public var name: String { intent.item.name }
    public var isFolder: Bool { intent.item.isFolder }
    public var itemID: String { intent.item.id }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveMoveActivity: Sendable {
    public let review: GoogleDriveMoveReview
    public let canVerify: Bool
}

@_spi(ApplicationOwnership)
public enum GoogleDriveMoveOutcome: Sendable {
    case destinationVisible(privateRecordPending: Bool)
    case originalFolderVisible
    case notSubmittedWithPendingRecord
    case needsReview
}

@_spi(ApplicationOwnership)
public struct GoogleDriveMoveHistory: Sendable {
    typealias Reservation = GoogleDriveFileActivityRecords<GoogleDriveMoveIntent>.Reservation
    private let records: GoogleDriveFileActivityRecords<GoogleDriveMoveIntent>

    public init(stateDirectory: URL) { records = .init(stateDirectory: stateDirectory, namespace: .moves) }

    func add(_ intent: GoogleDriveMoveIntent) async throws -> Reservation { try await records.add(intent) }

    func pending(in account: Data) async throws -> [GoogleDriveMoveReview] {
        try await records.pending(in: account).map { .init(intent: $0) }
    }

    func reserveReview(_ review: GoogleDriveMoveReview) async throws -> Reservation {
        try await records.reserveReview(review.intent)
    }

    func retire(_ receipt: Reservation) async throws { try await records.retire(receipt) }
}
