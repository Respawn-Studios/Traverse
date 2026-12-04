import ExplorerCore
import Foundation

struct OneDriveItemRevision: Codable, Sendable, Equatable {
    enum Kind: String, Codable, Sendable { case folder }
    let itemID: String
    let originalName: String
    let itemTag: String
    let contentFingerprint: Data
    // Existing file receipts encode no kind.
    let kind: Kind?
    var isFolder: Bool { kind == .folder }

    init(itemID: String, originalName: String, itemTag: String, contentFingerprint: Data, kind: Kind? = nil) {
        self.itemID = itemID
        self.originalName = originalName
        self.itemTag = itemTag
        self.contentFingerprint = contentFingerprint
        self.kind = kind
    }

    var isValid: Bool {
        OneDrivePublicationIntent.validItemID(itemID) && OneDrivePublicationIntent.validName(originalName)
            && WebDAVETag(itemTag)?.isStrong == true && contentFingerprint.count == 32
    }
}

struct OneDrivePublicationIntent: PrivateProviderIntent {
    struct FolderComponent: Codable, Sendable, Equatable {
        let id: String
        let name: String
    }

    struct Move: Codable, Sendable, Equatable {
        let source: OneDriveItemRevision
        let destination: [FolderComponent]
        var visibleState: OneDrivePublicationState { source.isFolder ? .movedFolderVisible : .movedFileVisible }
    }

    struct DraftReplacement: Codable, Sendable, Equatable {
        let original: OneDriveItemRevision
        let prepared: OneDriveItemRevision
        let originalContents: OneDriveUploadFingerprint
        let editedContents: OneDriveUploadFingerprint

        var isValid: Bool {
            original.isValid && prepared.isValid && !original.isFolder && !prepared.isFolder
                && original.itemID != prepared.itemID
                && !OneDrivePublicationIntent.matches(original.originalName, prepared.originalName)
                && originalContents.isValid && editedContents.isValid
                && originalContents.length <= OneDriveSession.maximumTextBytes
                && editedContents.length <= OneDriveSession.maximumTextBytes
                && originalContents.sha256 != editedContents.sha256
        }
    }

    static let maximumBytes = 4_096
    private static let maximumFolderDepth = 6
    let version: Int
    let id: UUID
    let account: Data
    let name: String
    let upload: OneDriveUploadFingerprint?
    let rename: OneDriveItemRevision?
    let trash: OneDriveItemRevision?
    let move: Move?
    let versionRestore: OneDriveVersionRestoration?
    let draftReplacement: DraftReplacement?
    let folderTrail: [FolderComponent]?
    var isStagedUpload: Bool { version == 10 }
    var isEmptyTextFile: Bool { version == 16 }
    static func draftReplacementRecordName(_ id: UUID) -> String { "replace-draft-" + id.uuidString + ".json" }

    var recordName: String {
        if draftReplacement != nil { return Self.draftReplacementRecordName(id) }
        let prefix = if isEmptyTextFile { "new-text-" }
            else if versionRestore != nil { "restore-version-" }
            else if move != nil { "move-" } else if trash != nil { "trash-" }
            else if rename != nil { "rename-" } else { upload == nil ? "folder-" : "file-" }
        return prefix + id.uuidString + ".json"
    }

    init(version: Int, id: UUID, account: Data, name: String, upload: OneDriveUploadFingerprint?,
         rename: OneDriveItemRevision? = nil, trash: OneDriveItemRevision? = nil, move: Move? = nil,
         folderTrail: [FolderComponent]? = nil, versionRestore: OneDriveVersionRestoration? = nil,
         draftReplacement: DraftReplacement? = nil) {
        self.version = version
        self.id = id
        self.account = account
        self.name = name
        self.upload = upload
        self.rename = rename
        self.trash = trash
        self.move = move
        self.folderTrail = folderTrail
        self.versionRestore = versionRestore
        self.draftReplacement = draftReplacement
    }

    init(account: Data, name: String, upload: OneDriveUploadFingerprint?, folder: OneDriveFolderLocation) {
        self.init(version: folder.isRoot ? (upload == nil ? 1 : 2) : 4, id: UUID(), account: account,
            name: name, upload: upload, folderTrail: folder.isRoot ? nil : Self.trail(for: folder))
    }

    init(account: Data, name: String, stagedUpload: OneDriveUploadFingerprint, folder: OneDriveFolderLocation) {
        self.init(version: 10, id: UUID(), account: account, name: name, upload: stagedUpload,
            folderTrail: folder.isRoot ? nil : Self.trail(for: folder))
    }

    init(account: Data, name: String, rename: OneDriveItemRevision, folder: OneDriveFolderLocation) {
        let version = rename.isFolder ? (folder.isRoot ? 8 : 9) : (folder.isRoot ? 3 : 6)
        self.init(version: version, id: UUID(), account: account, name: name, upload: nil,
            rename: rename, folderTrail: folder.isRoot ? nil : Self.trail(for: folder))
    }

    init(account: Data, trash: OneDriveItemRevision, folder: OneDriveFolderLocation) {
        let version = trash.isFolder ? (folder.isRoot ? 12 : 13) : (folder.isRoot ? 5 : 7)
        self.init(version: version, id: UUID(), account: account, name: trash.originalName,
            upload: nil, trash: trash, folderTrail: folder.isRoot ? nil : Self.trail(for: folder))
    }

    init(account: Data, moving source: OneDriveItemRevision, from origin: OneDriveFolderLocation, to destination: OneDriveFolderLocation) {
        self.init(version: source.isFolder ? 14 : 11, id: UUID(), account: account, name: source.originalName, upload: nil,
            move: .init(source: source, destination: Self.trail(for: destination)),
            folderTrail: origin.isRoot ? nil : Self.trail(for: origin))
    }

    init(account: Data, restoring version: OneDriveVersionRestoration, in folder: OneDriveFolderLocation) {
        self.init(version: version.recordVersion, id: UUID(), account: account, name: version.source.originalName, upload: nil,
            folderTrail: folder.isRoot ? nil : Self.trail(for: folder), versionRestore: version)
    }

    init(account: Data, newTextFile name: String, in folder: OneDriveFolderLocation) {
        self.init(version: 16, id: UUID(), account: account, name: name, upload: .emptyText,
            folderTrail: folder.isRoot ? nil : Self.trail(for: folder))
    }

    init(account: Data, replacing draft: DraftReplacement, in folder: OneDriveFolderLocation) {
        self.init(version: 18, id: UUID(), account: account, name: draft.original.originalName, upload: nil,
            folderTrail: folder.isRoot ? nil : Self.trail(for: folder), draftReplacement: draft)
    }

    func validate() throws {
        guard account.count == 32, Self.validName(name) else { throw OneDriveFailure.activityUnavailable }
        if let draftReplacement {
            let trail = folderTrail ?? []
            guard version == 18, upload == nil, rename == nil, trash == nil, move == nil, versionRestore == nil,
                  draftReplacement.isValid, name.utf8.elementsEqual(draftReplacement.original.originalName.utf8),
                  folderTrail?.isEmpty != true, Self.validTrail(trail),
                  !trail.contains(where: { $0.id == draftReplacement.original.itemID || $0.id == draftReplacement.prepared.itemID })
            else { throw OneDriveFailure.activityUnavailable }
            return
        }
        if let versionRestore {
            let trail = folderTrail ?? []
            guard version == versionRestore.recordVersion, upload == nil, rename == nil, trash == nil, move == nil, versionRestore.isValid,
                  name.utf8.elementsEqual(versionRestore.source.originalName.utf8), folderTrail?.isEmpty != true,
                  Self.validTrail(trail), !trail.contains(where: { $0.id == versionRestore.source.itemID }) else {
                throw OneDriveFailure.activityUnavailable
            }
            return
        }
        if let move {
            let origin = folderTrail ?? []
            guard version == (move.source.isFolder ? 14 : 11), upload == nil, rename == nil, trash == nil,
                  folderTrail?.isEmpty != true, move.source.isValid, name.utf8.elementsEqual(move.source.originalName.utf8),
                  Self.validTrail(origin), Self.validTrail(move.destination),
                  origin.count + move.destination.count <= Self.maximumFolderDepth,
                  origin.last?.id != move.destination.last?.id,
                  !(origin + move.destination).contains(where: { $0.id == move.source.itemID }) else {
                throw OneDriveFailure.activityUnavailable
            }
            return
        }
        if let trash {
            guard trash.isValid, trash.originalName.utf8.elementsEqual(name.utf8),
                  upload == nil, rename == nil else { throw OneDriveFailure.activityUnavailable }
            switch (version, trash.isFolder, folderTrail) {
            case (5, false, nil), (12, true, nil): return
            case (7, false, .some(let trail)), (13, true, .some(let trail)):
                guard !trail.isEmpty, Self.validTrail(trail), !trail.contains(where: { $0.id == trash.itemID })
                else { throw OneDriveFailure.activityUnavailable }
                return
            default: throw OneDriveFailure.activityUnavailable
            }
        }
        if let rename {
            guard upload == nil, rename.isValid, !Self.matches(name, rename.originalName) else {
                throw OneDriveFailure.activityUnavailable
            }
            switch (version, rename.isFolder, folderTrail) {
            case (3, false, nil), (8, true, nil): return
            case (6, false, .some(let trail)), (9, true, .some(let trail)):
                guard !trail.isEmpty, Self.validTrail(trail), !trail.contains(where: { $0.id == rename.itemID }) else {
                    throw OneDriveFailure.activityUnavailable
                }
                return
            default: throw OneDriveFailure.activityUnavailable
            }
        }
        switch (version, upload, folderTrail) {
        case (1, nil, nil): break
        case (2, .some(let upload), nil) where upload.isValid: break
        case (4, _, .some(let folder)) where !folder.isEmpty && Self.validTrail(folder) && (upload?.isValid ?? true): break
        case (10, .some(let upload), _) where upload.isValidStaged
            && (folderTrail.map { !$0.isEmpty && Self.validTrail($0) } ?? true): break
        case (16, .some(let upload), _) where upload == .emptyText && Self.validName(name)
            && (folderTrail.map { !$0.isEmpty && Self.validTrail($0) } ?? true): break
        default: throw OneDriveFailure.activityUnavailable
        }
    }

    func overlaps(_ other: Self) -> Bool {
        if changedItemIDs.contains(where: other.changedItemIDs.contains) { return true }
        if let detachedFolderID, other.usesFolder(detachedFolderID) { return true }
        if let folderID = other.detachedFolderID, usesFolder(folderID) { return true }
        let otherSlots = other.nameSlots
        return nameSlots.contains { slot in
            otherSlots.contains { $0.parent == slot.parent && Self.matches($0.name, slot.name) }
        }
    }

    private func usesFolder(_ id: String) -> Bool {
        folderTrail?.contains(where: { $0.id == id }) == true
            || move?.destination.contains(where: { $0.id == id }) == true
    }

    private var changedItemIDs: [String] {
        if let draftReplacement { return [draftReplacement.original.itemID, draftReplacement.prepared.itemID] }
        return (rename?.itemID ?? trash?.itemID ?? move?.source.itemID ?? versionRestore?.source.itemID).map { [$0] } ?? []
    }
    private var detachedFolderID: String? {
        let detached = trash ?? move?.source
        return detached?.isFolder == true ? detached?.itemID : nil
    }

    private var nameSlots: [(parent: String?, name: String)] {
        let parent = folderTrail?.last?.id
        var slots = [(parent: parent, name: name)]
        if let rename { slots.append((parent, rename.originalName)) }
        if let move { slots.append((move.destination.last?.id, name)) }
        if let draftReplacement {
            slots.append((parent, draftReplacement.prepared.originalName))
        }
        return slots
    }

    func location(in connectionID: UUID) -> OneDriveFolderLocation {
        .init(connectionID: connectionID, segments: (folderTrail ?? []).map { .init(id: $0.id, name: $0.name) })
    }

    func matches(_ folder: OneDriveFolderLocation) -> Bool {
        let stored = folderTrail ?? []
        return stored.count == folder.segments.count && zip(stored, folder.segments).allSatisfy {
            $0.id == $1.id && $0.name.utf8.elementsEqual($1.name.utf8)
        }
    }

    func moveDestination(in connectionID: UUID) -> OneDriveFolderLocation? {
        move.map { move in .init(connectionID: connectionID, segments: move.destination.map { .init(id: $0.id, name: $0.name) }) }
    }

    static func supportsMove(from source: OneDriveFolderLocation, to destination: OneDriveFolderLocation) -> Bool {
        source.nameSearch == nil && destination.nameSearch == nil
            && source.segments.last?.id != destination.segments.last?.id
            && source.segments.count + destination.segments.count <= maximumFolderDepth
            && supports(source) && supports(destination)
    }

    static func supports(_ folder: OneDriveFolderLocation) -> Bool { validTrail(trail(for: folder)) }
    static func supportsFolderUpload(_ folder: OneDriveFolderLocation, creatingLevels: Int = 1) -> Bool {
        (1...2).contains(creatingLevels) && supports(folder) && folder.segments.count <= maximumFolderDepth - creatingLevels
    }

    private static func trail(for folder: OneDriveFolderLocation) -> [FolderComponent] {
        folder.segments.map { .init(id: $0.id, name: $0.name) }
    }

    private static func validTrail(_ trail: [FolderComponent]) -> Bool {
        trail.count <= maximumFolderDepth && Set(trail.map(\.id)).count == trail.count
            && trail.allSatisfy { validItemID($0.id) && validName($0.name) }
    }

    static func validItemID(_ value: String) -> Bool {
        (1...256).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [33, 45, 95].contains($0)
        }
    }

    static func matches(_ first: String, _ second: String) -> Bool {
        first.compare(second, options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
    }

    static func validName(_ value: String) -> Bool {
        guard (1...255).contains(value.utf8.count), value == value.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.hasPrefix("~$"), !value.hasSuffix("."),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || "\"*:<>?/\\|".unicodeScalars.contains($0) }) else {
            return false
        }
        let lower = value.lowercased()
        let reserved = ["con", "prn", "aux", "nul"]
        let base = String(lower.prefix { $0 != "." })
        let digit = base.utf8.last.map { (48...57).contains($0) } == true
        let numberedDevice = (base.hasPrefix("com") || base.hasPrefix("lpt")) && base.utf8.count == 4 && digit
        return !lower.contains("_vti_") && lower != "desktop.ini" && lower != ".lock" && !reserved.contains(base) && !numberedDevice
    }
}

@_spi(ApplicationOwnership)
public struct OneDrivePublicationReview: Identifiable, Sendable, CustomReflectable {
    let intent: OneDrivePublicationIntent
    public var id: UUID { intent.id }
    public var name: String { intent.name }
    public var editedCopyName: String? { intent.draftReplacement?.prepared.originalName }
    public var title: String {
        if let rename = intent.rename {
            let original = ((intent.folderTrail ?? []).map(\.name) + [rename.originalName]).joined(separator: " / ")
            return (rename.isFolder ? "Rename Folder" : "Rename") + " · \(original) → \(name)"
        }
        let path = ((intent.folderTrail ?? []).map(\.name) + [name]).joined(separator: " / ")
        if intent.draftReplacement != nil { return "Publish Replacement · " + path }
        if intent.isEmptyTextFile { return "New File · " + path }
        if intent.versionRestore != nil { return "Restore Earlier Version · " + path }
        if let trash = intent.trash {
            return (trash.isFolder ? "Move Folder to Recycle Bin" : "Move to Recycle Bin") + " · " + path
        }
        if let move = intent.move {
            let destination = (["OneDrive"] + move.destination.map(\.name)).joined(separator: " / ")
            return (move.source.isFolder ? "Move Empty Folder" : "Move") + " · \(path) → \(destination)"
        }
        return intent.upload == nil ? "New folder · \(path)" : "Upload copy · \(path)"
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum OneDrivePublicationOutcome: Sendable, Equatable {
    case created, createdWithLocalRecord, nameInUse, needsReview, stoppedWithLocalRecord
}

@_spi(ApplicationOwnership)
public enum OneDrivePublicationState: Sendable, Equatable {
    case folderVisible, matchingFileVisible, differentItemVisible, nameVacant
    case originalFileVisible, renamedFileVisible, originalFolderVisible, renamedFolderVisible
    case renameUncertain, trashSourceAbsent, trashReportedDeleted, trashUnconfirmed
    case moveSourceVisible, movedFileVisible, movedFolderVisible, moveUnconfirmed
    case earlierVersionRestored, preRestoreVersionVisible, versionRestoreUnconfirmed
    case originalAndDraftVisible, editedDraftVisible, replacementContentsVisible, draftReplacementNameOccupied
    case draftReplacementUnconfirmed
}

@_spi(ApplicationOwnership)
public enum OneDriveDraftReplacementOutcome: Sendable, Equatable {
    case unchanged, published, publishedWithLocalRecord, verifiedDraftLeft, editedCopyUnavailable, draftCopyUnconfirmed, needsReview
}

@_spi(ApplicationOwnership)
public enum OneDriveVersionRestoreOutcome: Sendable, Equatable {
    case restored, restoredWithLocalRecord, needsReview, stoppedWithLocalRecord
}

@_spi(ApplicationOwnership)
public enum OneDriveRenameOutcome: Sendable, Equatable {
    case renamed, renamedWithLocalRecord, changed, nameInUse, needsReview, stoppedWithLocalRecord
}

@_spi(ApplicationOwnership)
public enum OneDriveMoveOutcome: Sendable, Equatable {
    case moved, movedWithLocalRecord, changed, nameInUse, needsReview, stoppedWithLocalRecord
}

@_spi(ApplicationOwnership)
public struct OneDrivePublicationHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<OneDrivePublicationIntent>
    // Reopen the same private namespace so existing folder records remain visible.
    private static let namespace = PrivateProviderRecords.Namespace(leaf: "onedrive-folder-activity",
        marker: ".traverse-onedrive-folders-v1", markerBytes: Data("Traverse OneDrive folder records v1\n".utf8))
    private let stateDirectory: URL
    private let journal: ProviderIntentJournal<OneDrivePublicationIntent, OneDriveFailure>

    public init(stateDirectory: URL) {
        self.stateDirectory = stateDirectory
        journal = .init(stateDirectory: stateDirectory, namespace: Self.namespace,
            overlapping: .publicationNeedsReview, unavailable: .activityUnavailable)
    }

    func stage(_ selection: OneDriveUploadSelection, excluding roots: [URL]) async throws -> OneDriveStagedUpload {
        let spool = try await ProviderTransferSpool.openOneDriveUpload(in: stateDirectory, expectedBytes: selection.byteCount)
        do { return try await selection.stage(excluding: roots, into: spool) }
        catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    func stageCopy(length: Int, receiving read: (ProviderTransferSpool) async throws -> Void) async throws -> OneDriveStagedUpload {
        let spool = try await ProviderTransferSpool.openOneDriveUpload(in: stateDirectory, expectedBytes: length)
        do {
            try await read(spool)
            return try await OneDriveStagedUpload.seal(spool)
        } catch {
            await spool.closeAndDrain()
            throw error
        }
    }

    func add(_ intent: OneDrivePublicationIntent) async throws -> Reservation { try await journal.add(intent) }

    func pending(account: Data) async throws -> [OneDrivePublicationReview] {
        try await journal.pending(account: account, allowingMissingState: false).map { .init(intent: $0) }
    }

    func reserve(_ review: OneDrivePublicationReview) async throws -> Reservation { try await journal.reserve(review.intent) }

    func revalidate(_ reservation: Reservation) async throws { try await journal.revalidate(reservation) }

    func retire(_ reservation: Reservation) async throws { try await journal.retire(reservation) }

    func reserveDraftSubmission(_ reservation: Reservation) async throws {
        try await journal.withReservedDirectory(reservation) { try OneDriveDraftSubmission.reserve(reservation, in: $0) }
    }

    func markDraftSubmissionReady(_ reservation: Reservation) async throws {
        try await journal.withReservedDirectory(reservation) { try OneDriveDraftSubmission.markReady(reservation, in: $0) }
    }

    func hasUnusedDraftSubmission(_ reservation: Reservation) async throws -> Bool {
        try await journal.withReservedDirectory(reservation) { try OneDriveDraftSubmission.hasUnusedSubmission(reservation, in: $0) }
    }

    func claimDraftSubmission(_ reservation: Reservation) async throws {
        try await journal.withReservedDirectory(reservation) { try OneDriveDraftSubmission.claim(reservation, in: $0) }
    }

    func restoreUnsentDraftClaim(_ reservation: Reservation) async throws {
        try await journal.withReservedDirectory(reservation) { try OneDriveDraftSubmission.restoreUnsentClaim(reservation, in: $0) }
    }
}
