import Foundation

@_spi(ApplicationOwnership)
public enum GoogleDriveTrashAction: String, Codable, Sendable {
    case moveToTrash, restore

    var requestsTrash: Bool { self == .moveToTrash }
}

struct GoogleDriveTrashFolder: Equatable, Sendable {
    let id: String
    let name: String
    let version: String?
}

struct GoogleDriveTrashFolderRevision: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let version: Int64

    var isValid: Bool {
        GoogleDriveDesktopPicker.validFileID(id) && GoogleDriveCopyHistory.validName(name) && version > 0
    }
}

enum GoogleDriveTrashWitness: Equatable, Sendable {
    case file(GoogleDriveStoredFileRevision)
    case folder(GoogleDriveTrashFolderRevision)

    var id: String { switch self { case .file(let value): value.id; case .folder(let value): value.id } }
    var name: String { switch self { case .file(let value): value.name; case .folder(let value): value.name } }
    var version: Int64 { switch self { case .file(let value): value.version; case .folder(let value): value.version } }
    var isValid: Bool { switch self { case .file(let value): value.isValid; case .folder(let value): value.isValid } }
    var isFolder: Bool { if case .folder = self { true } else { false } }

    func identifiesSameItem(as previous: Self) -> Bool {
        switch (self, previous) {
        case (.file(let current), .file(let prior)): current.hasSameStoredRevision(as: prior)
        case (.folder(let current), .folder(let prior)): current.id == prior.id
        default: false
        }
    }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveTrashSelection: Sendable {
    let item: GoogleDriveTrashWitness
    let folder: GoogleDriveTrashFolder
    let accountBinding: Data
    let page: UUID
    let session: UUID
    let id: UUID
    let sharedDriveID: String?
    public let action: GoogleDriveTrashAction

    init(item: GoogleDriveTrashWitness, folder: GoogleDriveTrashFolder, accountBinding: Data, page: UUID, session: UUID,
         id: UUID, action: GoogleDriveTrashAction, sharedDriveID: String? = nil) {
        self.item = item; self.folder = folder; self.accountBinding = accountBinding; self.page = page
        self.session = session; self.id = id; self.action = action; self.sharedDriveID = sharedDriveID
    }

    public var name: String { item.name }
    public var isFolder: Bool { item.isFolder }
    public var folderName: String { folder.name }
}

struct GoogleDriveTrashIntent: GoogleDriveFileActivityIntent {
    private enum CodingKeys: String, CodingKey { case version, id, accountBinding, folderID, file, folder, requestedAction, sharedDriveID }
    let version: Int
    let id: UUID
    let accountBinding: Data
    let folderID: String
    let item: GoogleDriveTrashWitness
    let requestedAction: GoogleDriveTrashAction?
    let sharedDriveID: String?

    var action: GoogleDriveTrashAction { requestedAction ?? .restore }
    static let outstandingFailure = GoogleDriveFailure.trashChangeNeedsReview
    var recordName: String { (action == .restore ? "restore-" : "trash-") + id.uuidString + ".json" }

    init(version: Int, id: UUID, accountBinding: Data, folderID: String,
         item: GoogleDriveTrashWitness, requestedAction: GoogleDriveTrashAction?, sharedDriveID: String? = nil) {
        self.version = version; self.id = id; self.accountBinding = accountBinding
        self.folderID = folderID; self.item = item; self.requestedAction = requestedAction; self.sharedDriveID = sharedDriveID
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let file = try values.decodeIfPresent(GoogleDriveStoredFileRevision.self, forKey: .file)
        let folder = try values.decodeIfPresent(GoogleDriveTrashFolderRevision.self, forKey: .folder)
        let item: GoogleDriveTrashWitness
        switch (file, folder) {
        case (.some(let file), nil): item = .file(file)
        case (nil, .some(let folder)): item = .folder(folder)
        default: throw GoogleDriveFailure.receiptUnavailable
        }
        self.init(version: try values.decode(Int.self, forKey: .version), id: try values.decode(UUID.self, forKey: .id),
            accountBinding: try values.decode(Data.self, forKey: .accountBinding), folderID: try values.decode(String.self, forKey: .folderID),
            item: item, requestedAction: try values.decodeIfPresent(GoogleDriveTrashAction.self, forKey: .requestedAction),
            sharedDriveID: try values.decodeIfPresent(String.self, forKey: .sharedDriveID))
        try validate()
    }

    func encode(to encoder: any Encoder) throws {
        try validate()
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(id, forKey: .id)
        try values.encode(accountBinding, forKey: .accountBinding)
        try values.encode(folderID, forKey: .folderID)
        try values.encodeIfPresent(requestedAction, forKey: .requestedAction)
        try values.encodeIfPresent(sharedDriveID, forKey: .sharedDriveID)
        switch item {
        case .file(let file): try values.encode(file, forKey: .file)
        case .folder(let folder): try values.encode(folder, forKey: .folder)
        }
    }

    func conflicts(with other: Self) -> Bool {
        // A folder changes inherited Trash state throughout its subtree.
        // Older receipts do not record full ancestry, so settle this
        // account's other Trash requests before admitting a folder change.
        item.id == other.item.id || (sharedDriveID == other.sharedDriveID
            && (item.isFolder || other.item.isFolder
                || (action == .restore && other.action == .restore && folderID == other.folderID && item.name == other.item.name)))
    }

    func validate() throws {
        let validVersion = switch version {
        case 1: sharedDriveID == nil && !item.isFolder && requestedAction == nil
        case 2: sharedDriveID == nil && !item.isFolder && requestedAction != nil
        case 3: sharedDriveID == nil && item.isFolder && requestedAction != nil
        case 4: sharedDriveID == folderID && !item.isFolder && requestedAction == .restore
        case 5: sharedDriveID.map { GoogleDriveDesktopPicker.validFileID($0) && $0 != folderID && $0 != item.id } == true
            && !item.isFolder && requestedAction == .restore
        default: false
        }
        guard validVersion, accountBinding.count == 32, item.isValid, folderID != item.id,
              GoogleDriveDesktopPicker.validFileID(folderID) else { throw GoogleDriveFailure.receiptUnavailable }
    }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveTrashReview: Identifiable, Sendable {
    let intent: GoogleDriveTrashIntent
    public var id: UUID { intent.id }
    public var name: String { intent.item.name }
    public var isFolder: Bool { intent.item.isFolder }
    public var action: GoogleDriveTrashAction { intent.action }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveTrashActivity: Sendable {
    public let review: GoogleDriveTrashReview
    public let canVerify: Bool
}

@_spi(ApplicationOwnership)
public enum GoogleDriveTrashOutcome: Sendable {
    case requestedStateVisible(privateRecordPending: Bool)
    case earlierStateVisible
    case notSubmittedWithPendingRecord
    case needsReview
}

@_spi(ApplicationOwnership)
public struct GoogleDriveTrashHistory: Sendable {
    typealias Reservation = GoogleDriveFileActivityRecords<GoogleDriveTrashIntent>.Reservation
    private let records: GoogleDriveFileActivityRecords<GoogleDriveTrashIntent>

    public init(stateDirectory: URL) { records = .init(stateDirectory: stateDirectory, namespace: .restores) }

    func add(_ intent: GoogleDriveTrashIntent) async throws -> Reservation { try await records.add(intent) }

    func pending(in account: Data) async throws -> [GoogleDriveTrashReview] {
        try await records.pending(in: account).map { .init(intent: $0) }
    }

    func reserveReview(_ review: GoogleDriveTrashReview) async throws -> Reservation {
        try await records.reserveReview(review.intent)
    }

    func retire(_ receipt: Reservation) async throws { try await records.retire(receipt) }
}
