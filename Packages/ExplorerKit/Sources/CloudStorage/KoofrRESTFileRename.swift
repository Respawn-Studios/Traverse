import CryptoKit
import Foundation

@_spi(ApplicationOwnership)
public enum KoofrRESTFileRenameFailure: Error, Equatable, Sendable {
    case unavailable, changed, invalidName, nameInUse, awaitingReview, activityUnavailable

    public var userMessage: String {
        switch self {
        case .unavailable: "The selected Koofr file can’t be renamed or moved here."
        case .changed: "The checked Koofr file changed. Refresh and select it again."
        case .invalidName: "Enter a different, valid Koofr filename."
        case .nameInUse: "A Koofr item already uses that name."
        case .awaitingReview: "Check the earlier request for this name in Koofr Activity."
        case .activityUnavailable: "Traverse couldn’t store or read the local Koofr rename or move record."
        }
    }
}

struct KoofrRESTFileRenameRevision: Codable, Equatable, Sendable {
    let size: Int64
    let modified: Int64
    let md5: String

    var isValid: Bool {
        (0...Int64(KoofrRESTSession.maximumDownloadBytes)).contains(size) && modified > 0 && md5.utf8.count == 32
            && md5.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

struct KoofrRESTFileRenameIntent: PrivateProviderIntent {
    static let maximumBytes = 4 << 10
    let version: Int
    let id: UUID
    let account: Data
    let folder: [String]?
    let destinationFolder: [String]?
    let original: String
    let destination: String
    let revision: KoofrRESTFileRenameRevision
    let sha256: Data

    init(account: Data, beneath folder: [String] = [], original: String, destination: String, movingTo target: [String]? = nil,
         revision: KoofrRESTFileRenameRevision, bytes: Data) {
        version = target != nil ? 3 : (folder.isEmpty ? 1 : 2)
        id = UUID()
        self.account = account
        self.folder = folder.isEmpty ? nil : folder
        destinationFolder = target
        self.original = original
        self.destination = destination
        self.revision = revision
        sha256 = Data(SHA256.hash(data: bytes))
    }

    var recordName: String { "rename-file-" + id.uuidString + ".json" }
    var folderNames: [String] { folder ?? [] }
    var targetFolderNames: [String] { destinationFolder ?? folderNames }
    var originalPath: String { KoofrRESTPath.absolute(folderNames + [original]) }
    var destinationPath: String { KoofrRESTPath.absolute(targetFolderNames + [destination]) }

    static func comparableTrail(_ folder: [String]) -> [String] {
        folder.map(KoofrRESTFileCopyIntent.comparisonName)
    }

    func validate() throws {
        let validChange = if let destinationFolder {
            version == 3 && KoofrRESTPath.validFolderNames(destinationFolder)
                && Self.comparableTrail(folderNames) != Self.comparableTrail(destinationFolder)
                && original.utf8.elementsEqual(destination.utf8)
        } else {
            ((version == 1 && folder == nil) || (version == 2 && !folderNames.isEmpty))
                && KoofrRESTSession.acceptsTextCopyName(destination, differingFrom: original)
        }
        guard validChange, KoofrRESTPath.validFolderNames(folderNames), account.count == 32, sha256.count == 32,
              KoofrRESTFileCopyIntent.validName(original), revision.isValid,
              originalPath.utf8.count <= KoofrRESTPath.maximumBytes, destinationPath.utf8.count <= KoofrRESTPath.maximumBytes
        else { throw KoofrRESTFileRenameFailure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool {
        touches(other.original, beneath: other.folderNames) || touches(other.destination, beneath: other.targetFolderNames)
    }

    func touches(_ name: String, beneath folder: [String]) -> Bool {
        let trail = Self.comparableTrail(folder)
        let equivalent = KoofrRESTFileCopyIntent.comparisonName(name)
        return (trail == Self.comparableTrail(folderNames) && equivalent == KoofrRESTFileCopyIntent.comparisonName(original))
            || (trail == Self.comparableTrail(targetFolderNames) && equivalent == KoofrRESTFileCopyIntent.comparisonName(destination))
    }

    func matches(_ data: Data) -> Bool { Int64(data.count) == revision.size && Data(SHA256.hash(data: data)) == sha256 }
}

@_spi(ApplicationOwnership)
public struct KoofrRESTFileRenameReview: Identifiable, Sendable, CustomReflectable {
    let intent: KoofrRESTFileRenameIntent
    public var id: UUID { intent.id }
    public var originalName: String { intent.original }
    public var newName: String { intent.destination }
    public var folderNames: [String] { intent.folderNames }
    public var moveDestination: [String]? { intent.destinationFolder }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum KoofrRESTFileRenameOutcome: Equatable, Sendable {
    case verified(localRecordRetained: Bool), conflict(localRecordRetained: Bool), notSubmitted, needsReview
}

@_spi(ApplicationOwnership)
public enum KoofrRESTFileRenameState: Equatable, Sendable {
    case originalName, newName, different
}

@_spi(ApplicationOwnership)
public struct KoofrRESTFileRenameHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<KoofrRESTFileRenameIntent>
    let stateDirectory: URL
    let journal: ProviderIntentJournal<KoofrRESTFileRenameIntent, KoofrRESTFileRenameFailure>

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        journal = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "koofr-file-renames",
            marker: ".traverse-koofr-rename-v1", markerBytes: Data("Traverse Koofr file rename v1\n".utf8)),
            overlapping: .awaitingReview, unavailable: .activityUnavailable)
    }

    func add(_ intent: KoofrRESTFileRenameIntent) async throws -> Reservation { try await journal.add(intent) }
    func pending(_ account: Data) async throws -> [KoofrRESTFileRenameReview] {
        try await journal.pending(account: account).map { .init(intent: $0) }
    }
    func contains(account: Data, name: String, beneath folder: [String]) async throws -> Bool {
        try await journal.contains(account: account) { $0.touches(name, beneath: folder) }
    }
    func reserve(_ review: KoofrRESTFileRenameReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func revalidate(_ held: Reservation) async throws { try await journal.revalidate(held) }
    func retire(_ held: Reservation) async throws { try await journal.retire(held) }
    func retireSettled(_ held: Reservation) async -> Bool { await journal.retireSettled(held) }
}
