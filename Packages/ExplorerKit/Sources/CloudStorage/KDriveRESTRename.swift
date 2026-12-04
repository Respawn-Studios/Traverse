import Foundation

@_spi(ApplicationOwnership)
public enum KDriveRESTRenameFailure: Error, Equatable, Sendable {
    case unavailable, changed, invalidName, awaitingReview, activityUnavailable
    case folderUnavailable, folderNotEmpty

    public var userMessage: String {
        switch self {
        case .unavailable: "kDrive hasn’t confirmed rename access and a content revision for this file."
        case .changed: "The selected kDrive item or folder changed. Refresh and select it again."
        case .invalidName: "Enter a different, valid kDrive name. Names that differ only in capitalization are unavailable."
        case .awaitingReview: "Check the earlier kDrive change for this item, folder, or name before trying again."
        case .activityUnavailable: "Traverse couldn’t access local kDrive Rename & Move Activity."
        case .folderUnavailable: "Traverse couldn’t verify that this kDrive folder can be renamed."
        case .folderNotEmpty: "Choose a kDrive folder with no items in it."
        }
    }
}

struct KDriveRESTRenameRevision: Codable, Equatable, Sendable {
    let byteCount: Int64
    let revisedAt: Int64
    let hash: String

    var isValid: Bool {
        byteCount >= 0 && revisedAt > 0 && (16...128).contains(hash.utf8.count)
            && hash.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || [45, 58, 95].contains($0) }
    }
}

struct KDriveRESTRenameFolderStamp: Codable, Equatable, Sendable {
    let createdBy: Int64
    let createdAt: Int64

    var isValid: Bool { createdBy > 0 && createdAt > 0 }
}

struct KDriveRESTPaneMoveBinding: Codable, Equatable, Sendable {
    let destination: [KDriveRESTTextFolder]
    let sourceParent: KDriveRESTRenameFolderStamp
    let destinationParent: KDriveRESTRenameFolderStamp
    let file: KDriveRESTRenameFolderStamp

    var trail: [KDriveRESTDirectory] { destination.map(\.directory) }

    func isValid(relativeTo source: [KDriveRESTDirectory], fileID: Int64) -> Bool {
        destination.allSatisfy(\.isValid) && Self.samePrivateSpace(source, trail)
            && !trail.contains(where: { $0.id == fileID })
            && sourceParent.isValid && destinationParent.isValid && file.isValid
    }

    static func samePrivateSpace(_ source: [KDriveRESTDirectory], _ target: [KDriveRESTDirectory]) -> Bool {
        KDriveRESTTextRules.privateTrail(source) && KDriveRESTTextRules.privateTrail(target)
            && source[1].id == target[1].id && source.last?.id != target.last?.id
    }
}

enum KDriveRESTRenameWitness: Equatable, Sendable {
    case file(KDriveRESTRenameRevision)
    case emptyFolder(KDriveRESTRenameFolderStamp)
}

struct KDriveRESTRenameIntent: PrivateProviderIntent {
    static let maximumBytes = 16 << 10
    let version: Int
    let id: UUID
    let account: Data
    let storedTrail: [KDriveRESTTextFolder]
    let fileID: Int64
    private let oldNameBytes: Data
    private let newNameBytes: Data
    let revision: KDriveRESTRenameRevision?
    let emptyFolder: KDriveRESTRenameFolderStamp?
    let move: KDriveRESTPaneMoveBinding?

    init(account: KDriveRESTAccount, trail: [KDriveRESTDirectory], item: KDriveRESTItem, name: String,
         witness: KDriveRESTRenameWitness) {
        switch witness {
        case .file(let file):
            version = 1
            revision = file
            emptyFolder = nil
        case .emptyFolder(let folder):
            version = 2
            revision = nil
            emptyFolder = folder
        }
        id = UUID()
        self.account = KDriveRESTTextRules.accountBinding(account)
        storedTrail = trail.map(KDriveRESTTextFolder.init)
        fileID = item.id
        oldNameBytes = Data(item.name.utf8)
        newNameBytes = Data(name.utf8)
        move = nil
    }

    init(moving item: KDriveRESTItem, from source: KDriveRESTPage, to target: KDriveRESTPage,
         sourceParent: KDriveRESTRenameFolderStamp, targetParent: KDriveRESTRenameFolderStamp,
         file: KDriveNamespaceFileRevision) {
        version = 3
        id = UUID()
        account = KDriveRESTTextRules.accountBinding(source.account)
        storedTrail = source.trail.map(KDriveRESTTextFolder.init)
        fileID = item.id
        oldNameBytes = Data(item.name.utf8)
        newNameBytes = oldNameBytes
        revision = file.content
        emptyFolder = nil
        move = .init(destination: target.trail.map(KDriveRESTTextFolder.init), sourceParent: sourceParent,
            destinationParent: targetParent, file: file.creation)
    }

    var recordName: String { "kdrive-rename-" + id.uuidString + ".json" }
    var oldName: String { String(decoding: oldNameBytes, as: UTF8.self) }
    var newName: String { String(decoding: newNameBytes, as: UTF8.self) }
    var trail: [KDriveRESTDirectory] { storedTrail.map(\.directory) }
    var parentID: Int64? { storedTrail.last?.id }
    var isFolder: Bool { version == 2 }
    var witness: KDriveRESTRenameWitness? {
        if let revision { return .file(revision) }
        return emptyFolder.map(KDriveRESTRenameWitness.emptyFolder)
    }

    func validate() throws {
        let validWitness = switch version {
        case 1: revision?.isValid == true && emptyFolder == nil && move == nil
        case 2: revision == nil && emptyFolder?.isValid == true && move == nil && Self.acceptsEmptyFolderParent(trail)
        case 3: revision?.isValid == true && emptyFolder == nil && oldNameBytes == newNameBytes
            && move?.isValid(relativeTo: trail, fileID: fileID) == true
        default: false
        }
        guard validWitness, account.count == 32, storedTrail.allSatisfy(\.isValid),
              KDriveRESTTextRules.privateTrail(trail), fileID > 1, !storedTrail.contains(where: { $0.id == fileID }),
              String(data: oldNameBytes, encoding: .utf8).map(KDriveRESTFileCopyIntent.validName) == true,
              let name = String(data: newNameBytes, encoding: .utf8), move != nil || Self.accepts(name, differingFrom: oldName)
        else { throw KDriveRESTRenameFailure.activityUnavailable }
    }

    func overlaps(_ other: Self) -> Bool {
        let destination = move?.trail ?? trail
        return fileID == other.fileID || touches(other.oldName, in: other.trail)
            || touches(other.newName, in: other.move?.trail ?? other.trail)
            || other.contains(trail) || other.contains(destination)
    }

    private func contains(_ route: [KDriveRESTDirectory]) -> Bool {
        isFolder && route.contains(where: { $0.id == fileID })
    }

    func touches(_ name: String, in route: [KDriveRESTDirectory]) -> Bool {
        if contains(route) { return true }
        let key = KDriveRESTFileCopyIntent.comparisonName(name)
        return (parentID == route.last?.id && key == KDriveRESTFileCopyIntent.comparisonName(oldName))
            || ((move?.destination.last?.id ?? parentID) == route.last?.id
                && key == KDriveRESTFileCopyIntent.comparisonName(newName))
    }

    func belongs(to page: KDriveRESTPage) -> Bool {
        account == KDriveRESTTextRules.accountBinding(page.account)
    }

    static func accepts(_ name: String, differingFrom source: String) -> Bool {
        KDriveRESTFileCopyIntent.validName(name)
            && KDriveRESTFileCopyIntent.comparisonName(name) != KDriveRESTFileCopyIntent.comparisonName(source)
    }

    static func acceptsEmptyFolderParent(_ trail: [KDriveRESTDirectory]) -> Bool {
        trail.count == 2 && KDriveRESTTextRules.privateTrail(trail)
    }
}

@_spi(ApplicationOwnership)
public struct KDriveRESTRenameReview: Identifiable, Sendable, CustomReflectable {
    let intent: KDriveRESTRenameIntent
    public var id: UUID { intent.id }
    public var oldName: String { intent.oldName }
    public var newName: String { intent.newName }
    public var folderName: String { intent.trail.last?.name ?? "" }
    public var destinationFolderName: String? { intent.move?.destination.last?.directory.name }
    public var isFolder: Bool { intent.isFolder }

    public func canCheck(in page: KDriveRESTPage) -> Bool {
        let shown = page.trail.map(KDriveRESTTextFolder.init)
        return intent.belongs(to: page) && page.canOfferFileDownload
            && (shown == intent.storedTrail || shown == intent.move?.destination)
    }

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum KDriveRESTRenameOutcome: Equatable, Sendable {
    case verified(localRecordRetained: Bool)
    case nameInUse(localRecordRetained: Bool)
    case notSubmitted(localRecordRetained: Bool)
    case needsReview
}

@_spi(ApplicationOwnership)
public enum KDriveRESTRenameState: Equatable, Sendable {
    case originalName, requestedName, originalFolder, destinationFolder, different
}

@_spi(ApplicationOwnership)
public struct KDriveRESTRenameHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<KDriveRESTRenameIntent>
    let stateDirectory: URL
    let journal: ProviderIntentJournal<KDriveRESTRenameIntent, KDriveRESTRenameFailure>

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        journal = .init(stateDirectory: stateDirectory, namespace: .init(leaf: "kdrive-file-renames",
            marker: ".traverse-kdrive-rename-v1", markerBytes: Data("Traverse kDrive REST file rename v1\n".utf8)),
            overlapping: .awaitingReview, unavailable: .activityUnavailable)
    }

    func add(_ intent: KDriveRESTRenameIntent) async throws -> Reservation { try await journal.add(intent) }

    func pending(in page: KDriveRESTPage) async throws -> [KDriveRESTRenameReview] {
        try await journal.pending(account: KDriveRESTTextRules.accountBinding(page.account)).map { .init(intent: $0) }
    }

    func overlaps(account: Data, name: String, in trail: [KDriveRESTDirectory], fileID: Int64? = nil) async throws -> Bool {
        try await journal.contains(account: account) { $0.fileID == fileID || $0.touches(name, in: trail) }
    }

    func reserve(_ review: KDriveRESTRenameReview) async throws -> Reservation { try await journal.reserve(review.intent) }
    func revalidate(_ held: Reservation) async throws { try await journal.revalidate(held) }
    func retire(_ held: Reservation) async throws { try await journal.retire(held) }
    func retireSettled(_ held: Reservation) async -> Bool { await journal.retireSettled(held) }

    func requireNoOtherFileActivity(_ intent: KDriveRESTRenameIntent) async throws {
        let copies = KDriveRESTFileCopyHistory(stateDirectory: stateDirectory)
        let saves = KDriveRESTTextSaveHistory(stateDirectory: stateDirectory)
        guard try await !copies.overlaps(intent), try await !saves.overlaps(intent) else {
            throw KDriveRESTRenameFailure.awaitingReview
        }
        let trash = KDriveRESTFileTrashHistory(stateDirectory: stateDirectory)
        guard try await !trash.overlaps(intent) else { throw KDriveRESTFileTrashFailure.awaitingReview }
    }
}
