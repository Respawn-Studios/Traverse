import Foundation

struct GoogleDriveStoredFileRevision: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let mimeType: String
    let headRevisionID: String
    let version: Int64

    var isValid: Bool {
        GoogleDriveDesktopPicker.validFileID(id) && GoogleDriveDesktopPicker.validFileID(headRevisionID)
            && GoogleDriveCopyHistory.validName(name) && version > 0 && (1...255).contains(mimeType.utf8.count)
            && mimeType.contains("/") && !mimeType.hasPrefix("application/vnd.google-apps.")
            && !mimeType.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    func hasSameStoredRevision(as other: Self) -> Bool {
        id == other.id && headRevisionID == other.headRevisionID && mimeType == other.mimeType
    }
}

struct GoogleDriveItemRevision: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let mimeType: String
    let headRevisionID: String?
    let version: Int64

    var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }

    var isValid: Bool {
        if isFolder {
            return headRevisionID == nil && GoogleDriveDesktopPicker.validFileID(id)
                && GoogleDriveCopyHistory.validName(name) && version > 0
        }
        guard let headRevisionID else { return false }
        return GoogleDriveStoredFileRevision(id: id, name: name, mimeType: mimeType, headRevisionID: headRevisionID,
            version: version).isValid
    }

    func identifiesSameItem(as other: Self) -> Bool {
        id == other.id && headRevisionID == other.headRevisionID && mimeType == other.mimeType
    }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveRenameSelection: Sendable {
    let item: GoogleDriveItemRevision
    let folderID: String
    let sharedDriveID: String?
    let accountBinding: Data
    let page: UUID
    let session: UUID

    public var name: String { item.name }
    public var isFolder: Bool { item.isFolder }
}

struct GoogleDriveRenameIntent: GoogleDriveFileActivityIntent {
    let version: Int
    let id: UUID
    let accountBinding: Data
    let folderID: String
    let item: GoogleDriveItemRevision
    let name: String
    let sharedDriveID: String?

    static let outstandingFailure = GoogleDriveFailure.renameNeedsReview
    var recordName: String { "rename-" + id.uuidString + ".json" }

    private enum CodingKeys: String, CodingKey {
        case version, id, accountBinding, folderID, name, sharedDriveID
        case item = "file"
    }

    init(id: UUID, accountBinding: Data, folderID: String, item: GoogleDriveItemRevision, name: String, sharedDriveID: String?) {
        version = item.isFolder ? 3 : sharedDriveID == nil ? 1 : 2
        self.id = id
        self.accountBinding = accountBinding
        self.folderID = folderID
        self.item = item
        self.name = name
        self.sharedDriveID = sharedDriveID
    }

    func conflicts(with other: Self) -> Bool { item.id == other.item.id || (folderID == other.folderID && name == other.name) }

    func validate() throws {
        let validDrive = sharedDriveID.map { $0 != item.id && GoogleDriveDesktopPicker.validFileID($0) } ?? true
        let expectedVersion = item.isFolder ? 3 : sharedDriveID == nil ? 1 : 2
        guard version == expectedVersion, validDrive, accountBinding.count == 32, item.isValid,
              GoogleDriveDesktopPicker.validFileID(folderID), folderID != item.id,
              GoogleDriveCopyHistory.validName(name), !name.utf8.elementsEqual(item.name.utf8) else {
            throw GoogleDriveFailure.receiptUnavailable
        }
    }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveRenameReview: Identifiable, Sendable {
    let intent: GoogleDriveRenameIntent
    public var id: UUID { intent.id }
    public var itemID: String { intent.item.id }
    public var originalName: String { intent.item.name }
    public var requestedName: String { intent.name }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveRenameActivity: Sendable {
    public let review: GoogleDriveRenameReview
    public let isInCurrentFolder: Bool
}

@_spi(ApplicationOwnership)
public enum GoogleDriveRenameOutcome: Sendable {
    case requestedNameVisible(privateRecordPending: Bool)
    case notSubmittedWithPendingRecord
    case needsReview
}

@_spi(ApplicationOwnership)
public enum GoogleDriveRenameReviewOutcome: Sendable {
    case requestedNameVisible(privateRecordPending: Bool)
    case originalNameVisible
    case needsReview
}

@_spi(ApplicationOwnership)
public struct GoogleDriveRenameHistory: Sendable {
    typealias Reservation = GoogleDriveFileActivityRecords<GoogleDriveRenameIntent>.Reservation
    private let records: GoogleDriveFileActivityRecords<GoogleDriveRenameIntent>

    public init(stateDirectory: URL) { records = .init(stateDirectory: stateDirectory, namespace: .renames) }

    func add(_ intent: GoogleDriveRenameIntent) async throws -> Reservation { try await records.add(intent) }

    func pending(in account: Data) async throws -> [GoogleDriveRenameReview] {
        try await records.pending(in: account).map { .init(intent: $0) }
    }

    func reserveReview(_ review: GoogleDriveRenameReview) async throws -> Reservation {
        try await records.reserveReview(review.intent)
    }

    func retire(_ receipt: Reservation) async throws { try await records.retire(receipt) }
}
