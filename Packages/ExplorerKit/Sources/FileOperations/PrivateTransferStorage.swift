import Darwin
import Foundation

extension RecoverableFileOperations {
    /// Path for inventory only. This does not create storage or authorize its contents.
    @_spi(ApplicationOwnership)
    public static func privatePayloadDirectory(forJournal directory: URL) -> URL {
        PrivateTransferStorage.url(for: directory)
    }
}

/// A private sibling of the catalog, on the same local APFS volume as the
/// destination. A catalog writer holds the owner lock through staging.
struct PrivateTransferStorage {
    enum Entry {
        case payload, displaced, retainedSource, mergedSource, newFolder, localFile, authoredArchive, diskImage, publicProduction
        case archiveOriginal, archiveReplacement

        var name: String {
            switch self {
            case .payload, .newFolder, .localFile, .authoredArchive, .diskImage, .publicProduction, .archiveReplacement: "payload"
            case .displaced, .archiveOriginal: "displaced"
            case .retainedSource: "source"
            case .mergedSource: "merged-source"
            }
        }

        var leavesStorage: Bool {
            switch self {
            case .payload, .newFolder, .localFile, .authoredArchive, .diskImage, .publicProduction, .archiveReplacement: true
            case .displaced, .retainedSource, .mergedSource, .archiveOriginal: false
            }
        }

        var requiresRecordedRoot: Bool {
            switch self {
            case .publicProduction, .archiveOriginal, .archiveReplacement: true
            default: false
            }
        }

        func permits(_ record: JournalRecord, transferring: Bool, hasTree: Bool) -> Bool {
            if requiresRecordedRoot {
                let permittedVersion = self == .publicProduction ? [14, 15, 16, 17].contains(record.version)
                    : ArchiveUpdateProfile.isNativeUpdate(record.version)
                return permittedVersion && hasTree && !transferring
            }
            guard record.version == 3 else { return false }
            let operation = record.operation
            switch self {
            case .payload: return ["Copy", "Move"].contains(operation) && transferring && hasTree
            case .displaced: return ["Copy", "Move"].contains(operation)
            case .retainedSource, .mergedSource: return operation == "Move" && hasTree
            case .newFolder: return operation == "New Folder"
            case .localFile: return hasTree && (operation == ReceivedItemOrigin.textSaveAs.fileHistoryTitle
                || operation == ReceivedItemOrigin.syncedTextCopy.fileHistoryTitle
                || operation == ReceivedItemOrigin.syncedMediaCopy.fileHistoryTitle)
            case .authoredArchive: return hasTree && AuthoredArchiveFormat.allCases.contains { $0.creationLabel.title == operation }
            case .diskImage: return operation == ReceivedItemOrigin.diskImageCreation.fileHistoryTitle && hasTree
            case .publicProduction, .archiveOriginal, .archiveReplacement: return false
            }
        }
    }

    struct Rename {
        let storage: PrivateTransferStorage
        let entry: Entry

        func requireEntry(from: DirectoryAnchor, sourceName: String, to: DirectoryAnchor, destinationName: String,
                          record: JournalEditSession) throws {
            guard from.device == to.device else { throw FileOperationFailure.unsupported }
            let parent = entry.leavesStorage ? from : to
            let name = entry.leavesStorage ? sourceName : destinationName
            try storage.requireEntry(entry, parent: parent, name: name, record: record)
        }
    }

    let root: DirectoryAnchor
    let owner: UUID
    let externalRegistration: ExternalCopyStorage.Registration?
    private var localBinding: LocalBinding?
    private static let marker = ".traverse-operation-payloads-owner"

    private struct LocalBinding {
        let parent: DirectoryAnchor
        let volume: PersistentVolumeBinding
    }

    init(root: DirectoryAnchor, owner: UUID, externalRegistration: ExternalCopyStorage.Registration? = nil) {
        self.root = root
        self.owner = owner
        self.externalRegistration = externalRegistration
    }

    static func url(for journal: URL) -> URL {
        journal.deletingLastPathComponent()
            .appendingPathComponent("." + journal.lastPathComponent + "-payloads", isDirectory: true)
    }

    static func openRecordedRoot(_ url: URL, identity: EntrySnapshot, journalDirectory: URL,
                                 owner: UUID, protecting: [URL]) throws -> DirectoryAnchor {
        guard OperationJournal.sameURLRepresentation(Self.url(for: journalDirectory), url),
              protecting.contains(where: { OperationJournal.sameURLRepresentation($0, journalDirectory.deletingLastPathComponent()) })
        else { throw FileOperationFailure.recoveryUncertain }
        let root = try DirectoryAnchor(url, resolve: false)
        guard root.identity.sameObject(as: identity) else { throw FileOperationFailure.sourceChanged }
        try Self(root: root, owner: owner).validateRoot()
        try root.validate()
        return root
    }

    static func recordedProductionRoot(for area: JournalArea, journalDirectory: URL, protecting: [URL]) throws -> URL? {
        guard area.privateProductionRoot != nil else { return nil }
        guard let expected = applicationRoot(for: area, journalDirectory: journalDirectory, protecting: protecting) else {
            throw FileOperationFailure.recoveryUncertain
        }
        return expected
    }

    static func validateRecordedProductionArea(_ record: JournalRecord, journalDirectory: URL, protecting: [URL]) throws {
        guard let area = record.areas.first, let savedRoot = area.privateProductionRoot,
              let url = try recordedProductionRoot(for: area, journalDirectory: journalDirectory, protecting: protecting) else { return }
        try validateRecordedArea(area, in: url, matchingRoot: savedRoot, record: record)
    }

    static func applicationRoot(for area: JournalArea, journalDirectory: URL, protecting: [URL]) -> URL? {
        let expected = url(for: journalDirectory)
        guard OperationJournal.sameURLRepresentation(expected, area.url.deletingLastPathComponent()),
              protecting.contains(where: { OperationJournal.sameURLRepresentation($0, journalDirectory.deletingLastPathComponent()) })
        else { return nil }
        return expected
    }

    /// The checked v3 stage retains the child identity and the job marker.
    /// The caller supplies the root bound to the protected application state.
    static func validateRecordedV3Area(_ area: JournalArea, root: URL, record: JournalRecord) throws {
        try validateRecordedArea(area, in: root, matchingRoot: nil, record: record)
    }

    private static func validateRecordedArea(_ area: JournalArea, in url: URL, matchingRoot savedRoot: EntrySnapshot?,
                                             record: JournalRecord) throws {
        let root = try DirectoryAnchor(url, resolve: false)
        let storage = Self(root: root, owner: record.owner)
        try storage.validateRoot()
        let child = try root.openDescendant(area.url, requiringResident: true)
        try textRequirePrivateDirectory(child)
        guard try savedRoot.map({ try record.matchesPersisted($0, root.identity, in: root) }) ?? true,
              try record.matchesPersisted(area.identity, child.identity, in: child),
              try OperationJournal.readPrivateRecord(name: recoveryMarkerName, anchor: child,
                  maximumBytes: recoveryMarker(for: record.id).count) == recoveryMarker(for: record.id) else {
            throw FileOperationFailure.recoveryUncertain
        }
        try root.validate(); try child.validate()
    }

    /// Loss of this optional location leaves the established destination-side
    /// route available. No item has been staged or recorded at this point.
    static func prepare(for destination: DirectoryAnchor, journal: OperationJournal,
                        cloud: OrdinaryCloudAccess, expectedRoot: EntrySnapshot? = nil,
                        afterReserve: (() throws -> Void)? = nil) -> Self? {
        guard destination.device == journal.anchor.device else { return nil }
        do {
            guard let volume = try PersistentVolumeBinding.qualified(in: destination),
                  try PersistentVolumeBinding.qualified(in: journal.anchor) == volume else { return nil }
            let target = url(for: journal.anchor.url)
            let parent = try DirectoryAnchor(target.deletingLastPathComponent(), resolve: false)
            try requireLocalParent(parent, volume: volume, cloud: cloud)
            var location = try openOrProvisionRoot(in: parent, named: target.lastPathComponent,
                owner: journal.owner, cloud: cloud, expectedRoot: expectedRoot, afterReserve: afterReserve)
            try journal.anchor.validate()
            location.localBinding = .init(parent: parent, volume: volume)
            return location
        } catch { return nil }
    }

    /// Reuse only in the transfer that settled this root's directory entry.
    /// Each new area still requires the current volume, private root and owner.
    func requireReusable(for destination: DirectoryAnchor, journal: OperationJournal, cloud: OrdinaryCloudAccess) throws {
        guard let localBinding, owner == journal.owner,
              OperationJournal.sameURLRepresentation(root.url, Self.url(for: journal.anchor.url)),
              try PersistentVolumeBinding.qualified(in: destination) == localBinding.volume,
              try PersistentVolumeBinding.qualified(in: journal.anchor) == localBinding.volume else {
            throw FileOperationFailure.copyStorageUnavailable
        }
        try Self.requireLocalParent(localBinding.parent, volume: localBinding.volume, cloud: cloud)
        try validateRoot()
        try cloud.requireDirectory(root)
    }

    private static func requireLocalParent(_ parent: DirectoryAnchor, volume: PersistentVolumeBinding,
                                           cloud: OrdinaryCloudAccess) throws {
        try cloud.requireDirectory(parent)
        var metadata = stat()
        guard parent.device == volume.device, fstat(parent.fd, &metadata) == 0,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o022 == 0 else {
            throw FileOperationFailure.copyStorageUnavailable
        }
    }

    static func openOrProvisionRoot(in parent: DirectoryAnchor, named name: String, owner: UUID,
                                    cloud: OrdinaryCloudAccess, reservationPrefix: String = ".traverse-private-root-",
                                    expectedRoot: EntrySnapshot? = nil,
                                    afterReserve: (() throws -> Void)? = nil) throws -> Self {
        try validateName(name)
        try cloud.requireDirectory(parent)
        let target = parent.url.appendingPathComponent(name, isDirectory: true)
        let installed: DirectoryAnchor
        do {
            _ = try EntrySnapshot(parent: parent.fd, name: name)
            installed = try parent.openDescendant(target, requiringResident: true)
        } catch FileOperationFailure.notFound {
            guard expectedRoot == nil else { throw FileOperationFailure.copyStorageUnavailable }
            // The published name must never refer to an unsealed directory.
            // An interrupted reservation remains in protected app storage.
            let temporary = reservationPrefix + UUID().uuidString
            guard mkdirat(parent.fd, temporary, 0o700) == 0 else { throw posixFailure() }
            let candidate = try parent.openDescendant(parent.url.appendingPathComponent(temporary, isDirectory: true),
                requiringResident: true)
            try textRequirePrivateDirectory(candidate)
            try afterReserve?()
            try OperationJournal.writeExclusive(Data(owner.uuidString.utf8), name: marker, anchor: candidate)
            try Self(root: candidate, owner: owner).validateRoot()
            try cloud.requireDirectory(parent)
            try candidate.validate()
            try exclusiveRename(from: parent.fd, name: temporary, to: parent.fd, name: name)
            installed = try parent.openDescendant(target, requiringResident: true)
            guard installed.identity.sameObject(as: candidate.identity) else { throw FileOperationFailure.destinationChanged }
        }
        if let expectedRoot, !installed.identity.sameObject(as: expectedRoot) {
            throw FileOperationFailure.copyStorageUnavailable
        }
        let storage = Self(root: installed, owner: owner)
        try storage.validateRoot()
        try cloud.requireDirectory(installed)
        // Also settle a root published by a process that exited before syncing the parent.
        try syncDirectory(parent)
        try installed.validate()
        return storage
    }

    func validateRoot() throws {
        try textRequirePrivateDirectory(root)
        let identity = Data(owner.uuidString.utf8)
        guard try OperationJournal.readPrivateRecord(name: Self.marker, anchor: root, maximumBytes: identity.count) == identity
        else { throw FileOperationFailure.recoveryUncertain }
    }

    /// Discard an incomplete regular file created by this call in the private
    /// local stage. Any unfamiliar object or namespace stays available for review.
    func discardIncompleteCopy(in area: DirectoryAnchor, descriptor: Int32, created: EntrySnapshot,
        record: JournalEditSession, cloud: OrdinaryCloudAccess) throws {
        guard localBinding != nil, externalRegistration == nil, record.snapshot.version == 3,
              record.snapshot.operation == "Copy", record.changed.allSatisfy(\.isEmpty),
              let saved = record.areas.last, saved.url == area.url, saved.stagingProof == nil else {
            throw FileOperationFailure.recoveryUncertain
        }
        let name = Entry.payload.name
        try requireEntry(.payload, parent: area, name: name, record: record)
        try cloud.requireDirectory(area)
        try Self.discardHeldIncompleteFile(in: area, descriptor: descriptor, created: created, keeping: [recoveryMarkerName])
    }

    /// The caller has already verified the private area and its journal binding.
    static func discardHeldIncompleteFile(in area: DirectoryAnchor, descriptor: Int32, created: EntrySnapshot,
                                          keeping entries: Set<String>) throws {
        guard created.type == S_IFREG, created.size == 0, created.device == area.device else {
            throw FileOperationFailure.recoveryUncertain
        }
        let name = Entry.payload.name
        func requireFile(named name: String) throws {
            var facts = stat()
            guard fstat(descriptor, &facts) == 0, facts.st_uid == geteuid(), facts.st_nlink == 1,
                  facts.st_flags == 0, facts.st_mode & 0o7777 == 0o600 else { throw FileOperationFailure.sourceChanged }
            let held = EntrySnapshot(facts)
            guard held.sameObject(as: created), try EntrySnapshot(parent: area.fd, name: name) == held
            else { throw FileOperationFailure.sourceChanged }
        }
        let expected = entries.union([name])
        guard try Set(OperationJournal.privateDirectoryEntries(in: area, limit: expected.count)) == expected
        else { throw FileOperationFailure.recoveryUncertain }
        try requireFile(named: name)
        try area.validate()
        let discarded = "incomplete-" + UUID().uuidString
        // A substitution before the exclusive rename remains in the owned
        // directory. Only the originally created and still held object is removed.
        try exclusiveRename(from: area.fd, name: name, to: area.fd, name: discarded)
        try requireAbsent(name, in: area.fd)
        try area.validate()
        try requireFile(named: discarded)
        guard unlinkat(area.fd, discarded, 0) == 0 else { throw posixFailure() }
        var removed = stat()
        guard fstat(descriptor, &removed) == 0, removed.st_nlink == 0 else { throw FileOperationFailure.recoveryUncertain }
        try syncDirectory(area)
        try area.validate()
        guard try Set(OperationJournal.privateDirectoryEntries(in: area, limit: expected.count)) == entries
        else { throw FileOperationFailure.recoveryUncertain }
    }

    /// This exception is confined to a particular leaf of this job's checked area.
    private func requireEntry(_ entry: Entry, parent: DirectoryAnchor, name: String, record: JournalEditSession) throws {
        try validateRoot()
        if let externalRegistration {
            guard case .payload = entry, record.snapshot.operation == "Copy" else { throw FileOperationFailure.invalidRequest }
            try externalRegistration.requireRoot(root, cloud: nil)
        }
        guard name == entry.name, parent.url.deletingLastPathComponent().path.utf8.elementsEqual(root.url.path.utf8),
              parent.device == root.device, recoveryAreaID(for: parent.url.lastPathComponent) != nil,
              let area = record.area(at: parent.url, matching: parent.identity)
        else { throw FileOperationFailure.operationHistoryProtected }
        if entry.requiresRecordedRoot {
            guard area.privateProductionRoot?.sameObject(as: root.identity) == true else {
                throw FileOperationFailure.operationHistoryProtected
            }
        }
        let checked = try root.openDescendant(parent.url, requiringResident: true)
        guard checked.identity.sameObject(as: parent.identity) else { throw FileOperationFailure.sourceChanged }
        try textRequirePrivateDirectory(parent)
        let marker = recoveryMarker(for: record.id)
        guard try OperationJournal.readPrivateRecord(name: recoveryMarkerName, anchor: parent, maximumBytes: marker.count) == marker
        else { throw FileOperationFailure.recoveryUncertain }
    }
}

let recoveryMarkerName = ".mac-explorer-recovery-v1"

func recoveryMarker(for job: UUID) -> Data {
    Data("MacExplorer recovery v1\n\(job.uuidString)\nRetained until explicit cleanup.\n".utf8)
}
