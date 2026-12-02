import ExplorerCore
import FileOperations
import Foundation

/// Private metadata for a new-file request. The draft and all OAuth material
/// stay in memory. A receipt identifies one Drive ID, even after a restart.
struct GoogleDriveCopyIntent: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable {
        case text, folder, file, largeFile

        var isUploadedFile: Bool { self == .file || self == .largeFile }

        var mimeType: String {
            switch self {
            case .text: "text/plain"
            case .file, .largeFile: "application/octet-stream"
            case .folder: "application/vnd.google-apps.folder"
            }
        }

        var range: ClosedRange<Int> {
            switch self {
            case .text: 0...TextDocumentValue.maximumBytes
            case .file: 0...GoogleDriveLocalUpload.maximumBytes
            case .largeFile: (GoogleDriveLocalUpload.maximumBytes + 1)...GoogleDriveLocalUpload.maximumSingleFileBytes
            case .folder: 0...0
            }
        }
    }
    let version: Int
    let id: UUID
    let accountBinding: Data
    let sharedDriveID: String?
    let folderID: String
    let fileID: String
    let name: String
    let byteCount: Int
    let digest: Data
    // An older new-copy receipt did not need to state that it was text.
    private let recordedKind: Kind?
    var kind: Kind { recordedKind ?? .text }

    init(version: Int, id: UUID, accountBinding: Data, folderID: String, fileID: String,
         name: String, byteCount: Int, digest: Data, kind: Kind = .text, sharedDriveID: String? = nil) {
        self.version = version
        self.id = id
        self.accountBinding = accountBinding
        self.sharedDriveID = sharedDriveID
        self.folderID = folderID
        self.fileID = fileID
        self.name = name
        self.byteCount = byteCount
        self.digest = digest
        recordedKind = kind == .text && version == 1 ? nil : kind
    }

    func validate() throws {
        let sharedText = recordedKind == .text && byteCount <= GoogleDriveSession.maximumTextBytes
        let sharedItemKind = kind == .folder || kind == .file || sharedText
        let supportedScope = if let sharedDriveID {
            version == 2 && sharedItemKind
                && sharedDriveID != fileID && GoogleDriveDesktopPicker.validFileID(sharedDriveID)
        } else { version == 1 }
        guard supportedScope, accountBinding.count == 32, digest.count == 32,
              GoogleDriveDesktopPicker.validFileID(folderID), GoogleDriveDesktopPicker.validFileID(fileID),
              folderID != fileID, GoogleDriveCopyHistory.validName(name),
              kind.range.contains(byteCount) else { throw GoogleDriveFailure.receiptUnavailable }
    }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveCopyReview: Identifiable, Sendable {
    let intent: GoogleDriveCopyIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var isFolder: Bool { intent.kind == .folder }
    public var isUploadedFile: Bool { intent.kind.isUploadedFile }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveCopyActivity: Sendable {
    public let review: GoogleDriveCopyReview
    public let isInCurrentFolder: Bool
}

@_spi(ApplicationOwnership)
public enum GoogleDrivePickerCopyScope: Sendable {
    case currentPage(GoogleDriveFolderPage)
    case selectedFolder(GoogleDriveCopyDestination)
}

@_spi(ApplicationOwnership)
public struct GoogleDriveCopyHistory: Sendable {
    private static let maximumRecords = 32
    private static let maximumEntries = 64
    private static let maximumReceiptBytes = 4_096
    private let records: GoogleDriveRecordStorage

    public init(stateDirectory: URL) { records = .init(stateDirectory: stateDirectory, namespace: .copies) }
    var stateDirectory: URL { records.stateDirectory }

    public static func validName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...255).contains(name.utf8.count) && trimmed == name && !name.contains("/") && !name.contains("\\")
            && name != "." && name != ".." && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    typealias Reservation = ProviderRecordReservation<GoogleDriveCopyIntent>

    @discardableResult
    func add(_ intent: GoogleDriveCopyIntent) async throws -> Reservation {
        try intent.validate()
        return try await records.locked(create: true) { directory in
            guard let directory else { throw GoogleDriveFailure.receiptUnavailable }
            let entries = try OperationJournal.privateDirectoryEntries(in: directory, limit: Self.maximumEntries)
            let pending = try Self.activeEntries(entries, in: directory)
            guard pending.count < Self.maximumRecords, entries.count < Self.maximumEntries else {
                throw GoogleDriveFailure.receiptUnavailable
            }
            let name = intent.name.precomposedStringWithCanonicalMapping
            guard !pending.contains(where: {
                $0.accountBinding == intent.accountBinding && ($0.fileID == intent.fileID ||
                    ($0.sharedDriveID == intent.sharedDriveID && $0.folderID == intent.folderID
                        && $0.name.precomposedStringWithCanonicalMapping == name))
            }) else { throw GoogleDriveFailure.copyNeedsReview }
            let data = try JSONEncoder().encode(intent)
            guard data.count <= Self.maximumReceiptBytes else { throw GoogleDriveFailure.receiptUnavailable }
            let recordName = Self.filename(intent.id)
            try OperationJournal.writePrivateRecord(data, name: recordName, anchor: directory)
            guard let reservation = try Self.reserve(recordName, in: directory), reservation.intent == intent else {
                throw GoogleDriveFailure.receiptUnavailable
            }
            return reservation
        }
    }

    public func pendingCopies() async throws -> [GoogleDriveCopyReview] {
        try await records.locked(create: false) { directory in
            guard let directory else { return [] }
            let entries = try OperationJournal.privateDirectoryEntries(in: directory, limit: Self.maximumEntries)
            return try entries.sorted().compactMap { name in
                guard !GoogleDriveRecordStorage.Namespace.copies.isInfrastructure(name),
                      let record = try Self.reserve(name, in: directory) else { return nil }
                return GoogleDriveCopyReview(intent: record.intent)
            }
        }
    }

    func reserveReview(_ review: GoogleDriveCopyReview) async throws -> Reservation {
        try await records.locked(create: false) { directory in
            guard let directory, let reservation = try Self.reserve(Self.filename(review.id), in: directory),
                  reservation.intent == review.intent else { throw GoogleDriveFailure.receiptUnavailable }
            return reservation
        }
    }

    func retire(_ reservation: Reservation) async throws {
        try await records.locked(create: false) { directory in
            guard let directory else { throw GoogleDriveFailure.receiptUnavailable }
            let name = Self.filename(reservation.intent.id)
            try reservation.retire(name, in: directory) { try Self.read(name, in: directory) }
        }
    }

    private static func reserve(_ name: String, in directory: DirectoryAnchor) throws -> Reservation? {
        try Reservation.open(name, in: directory) { try Self.read(name, in: directory) }
    }

    private static func filename(_ id: UUID) -> String { "copy-" + id.uuidString + ".json" }

    private static func activeEntries(_ entries: [String], in directory: DirectoryAnchor) throws -> [GoogleDriveCopyIntent] {
        try entries.sorted().compactMap { name in
            if GoogleDriveRecordStorage.Namespace.copies.isInfrastructure(name) { return nil }
            return try read(name, in: directory)
        }
    }

    private static func read(_ name: String, in directory: DirectoryAnchor) throws -> GoogleDriveCopyIntent {
        guard name.hasPrefix("copy-"), name.hasSuffix(".json") else { throw GoogleDriveFailure.receiptUnavailable }
        let bytes = try OperationJournal.readPrivateRecord(name: name, anchor: directory, maximumBytes: maximumReceiptBytes)
        let intent = try JSONDecoder().decode(GoogleDriveCopyIntent.self, from: bytes)
        try intent.validate()
        guard filename(intent.id) == name else { throw GoogleDriveFailure.receiptUnavailable }
        return intent
    }
}

/// Drive actions use the same protected directory and process lock.
/// Their record formats and admission decisions remain with each action.
struct GoogleDriveRecordStorage: Sendable {
    enum Namespace: Sendable {
        case copies, renames, restores, moves, documentEdits, downloadSpools

        var leaf: String {
            switch self {
            case .copies: "google-drive-copy-records"
            case .renames: "google-drive-rename-records"
            case .restores: "google-drive-restore-records"
            case .moves: "google-drive-move-records"
            case .documentEdits: "google-docs-edit-records"
            case .downloadSpools: "google-drive-download-staging"
            }
        }
        var marker: String {
            switch self {
            case .copies: ".traverse-drive-copy-v1"
            case .renames: ".traverse-drive-rename-v1"
            case .restores: ".traverse-drive-restore-v1"
            case .moves: ".traverse-drive-move-v1"
            case .documentEdits: ".traverse-docs-edit-v1"
            case .downloadSpools: ".traverse-drive-download-v1"
            }
        }
        var markerBytes: Data {
            let label = switch self {
            case .copies: "Traverse Google Drive copy records v1\n"
            case .renames: "Traverse Google Drive rename records v1\n"
            case .restores: "Traverse Google Drive restore records v1\n"
            case .moves: "Traverse Google Drive move records v1\n"
            case .documentEdits: "Traverse Google Docs edit records v1\n"
            case .downloadSpools: "Traverse Google Drive download staging v1\n"
            }
            return Data(label.utf8)
        }
        func isInfrastructure(_ name: String) -> Bool {
            name == marker || name == PrivateProviderRecords.mutex || name.hasPrefix(".pending-")
        }
    }

    let stateDirectory: URL
    let namespace: Namespace

    func locked<Output: Sendable>(create: Bool,
        work: @escaping @Sendable (DirectoryAnchor?) throws -> Output) async throws -> Output {
        let storage = PrivateProviderRecords(stateDirectory: stateDirectory,
            namespace: .init(leaf: namespace.leaf, marker: namespace.marker, markerBytes: namespace.markerBytes))
        do { return try await storage.locked(create: create, work: work) }
        catch let failure as GoogleDriveFailure { throw failure }
        catch is CancellationError { throw CancellationError() }
        catch { throw GoogleDriveFailure.receiptUnavailable }
    }
}
