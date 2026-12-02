import Darwin
import ExplorerCore
import Foundation

@_spi(ApplicationOwnership)
public enum PrivateCopyStorageStatus: Sendable {
    case notConfigured, ready, registeredUnavailable
}

extension RecoverableFileOperations {
    /// Inspect only the selected volume and any existing registration.
    @_spi(ApplicationOwnership)
    public func privateCopyStorageStatus(on mountPoint: URL, volumeID: UUID,
                                          excluding chosenCloudRoots: [URL]) async throws -> PrivateCopyStorageStatus {
        guard prefersPrivateTransferStorage else { throw FileOperationFailure.unsupported }
        return try await worker(preventingMaterialization: true) { cancellation in
            let mount = try DirectoryAnchor(mountPoint, resolve: false)
            let cloud = OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots)
            try cloud.requireDirectory(mount)
            let volume = try ExternalCopyStorage.requireMount(mount, volumeID: volumeID)
            let status = try ExternalCopyStorage.status(mount, volume: volume, journalDirectory: self.directory, cloud: cloud)
            try cancellation.check()
            return status
        }
    }

    /// Called after explicit confirmation for a selected mounted APFS volume.
    @_spi(ApplicationOwnership)
    public func configurePrivateCopyStorage(on mountPoint: URL, volumeID: UUID,
                                            excluding chosenCloudRoots: [URL]) async throws {
        guard prefersPrivateTransferStorage else { throw FileOperationFailure.unsupported }
        try await worker(preventingMaterialization: true) { cancellation in
            let mount = try DirectoryAnchor(mountPoint, resolve: false)
            let cloud = OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots)
            try cloud.requireDirectory(mount)
            let volume = try ExternalCopyStorage.requireMount(mount, volumeID: volumeID)
            let history = try OperationJournal(self.directory, hooks: self.hooks.journalHooks, cancellation: cancellation)
            try ExternalCopyStorage.configure(mount, volume: volume, journal: history, cloud: cloud, cancellation: cancellation)
        }
    }
}

/// An approved APFS volume can keep one private staging directory per history
/// owner. The approval is in local state, so a missing directory on a drive
/// that was approved cannot silently fall back to adjacent staging.
enum ExternalCopyStorage {
    static let rootPrefix = ExternalCopyStorageNames.rootPrefix
    static let reservationPrefix = ExternalCopyStorageNames.reservationPrefix

    static func contains(_ url: URL) -> Bool {
        ExternalCopyStorageNames.isReservedPath(url)
    }

    struct Registration: Codable {
        let owner: UUID
        let volumeID: UUID
        let mountIdentity: EntrySnapshot
        let rootIdentity: EntrySnapshot

        func requireRoot(_ root: DirectoryAnchor, cloud: OrdinaryCloudAccess?) throws {
            let mount = try DirectoryAnchor(root.url.deletingLastPathComponent(), resolve: false)
            _ = try requireMount(mount, volumeID: volumeID)
            guard root.url.lastPathComponent == rootPrefix + owner.uuidString,
                  root.device == mount.device, samePersistentObject(mountIdentity, mount.identity),
                  samePersistentObject(rootIdentity, root.identity) else { throw FileOperationFailure.copyStorageUnavailable }
            try cloud?.requireDirectory(root)
            try mount.validate()
            try root.validate()
        }

        private func samePersistentObject(_ recorded: EntrySnapshot, _ actual: EntrySnapshot) -> Bool {
            recorded.isDirectory && actual.isDirectory && recorded.inode == actual.inode
                && recorded.birthSeconds == actual.birthSeconds && recorded.birthNanos == actual.birthNanos
        }
    }

    static func status(_ mount: DirectoryAnchor, volume: PersistentVolumeBinding, journalDirectory: URL,
                       cloud: OrdinaryCloudAccess) throws -> PrivateCopyStorageStatus {
        let root = PrivateTransferStorage.url(for: journalDirectory)
        let parent: DirectoryAnchor
        do { parent = try DirectoryAnchor(journalDirectory.deletingLastPathComponent(), resolve: false) }
        catch FileOperationFailure.notFound { return try notConfigured(on: mount) }
        guard parent.device != mount.device else { throw FileOperationFailure.copyStorageUnavailable }
        let journal: DirectoryAnchor
        do { journal = try parent.openDescendant(journalDirectory) }
        catch FileOperationFailure.notFound {
            do { _ = try EntrySnapshot(parent: parent.fd, name: root.lastPathComponent) }
            catch FileOperationFailure.notFound { try parent.validate(); return try notConfigured(on: mount) }
            throw FileOperationFailure.copyStorageUnavailable
        }
        try textRequirePrivateDirectory(journal)
        let marker = OperationJournal.ownerMarker
        let savedMarker = try EntrySnapshot(parent: journal.fd, name: marker)
        let value = try OperationJournal.readPrivateRecord(name: marker, anchor: journal, maximumBytes: 36)
        guard let name = String(data: value, encoding: .utf8), let owner = UUID(uuidString: name) else {
            throw FileOperationFailure.copyStorageUnavailable
        }
        let hasRegistry: Bool
        do { _ = try EntrySnapshot(parent: parent.fd, name: root.lastPathComponent); hasRegistry = true }
        catch FileOperationFailure.notFound { hasRegistry = false }
        if hasRegistry {
            let directory = try parent.openDescendant(root, requiringResident: true)
            try PrivateTransferStorage(root: directory, owner: owner).validateRoot()
        }
        let status: PrivateCopyStorageStatus
        if let approval = try registered(volume.uuidValue, journalDirectory: journalDirectory, owner: owner) {
            do {
                _ = try openStorage(approval, on: mount, cloud: cloud)
                status = .ready
            } catch {
                // Preserve the registration and its recorded recovery locations.
                // A disappeared or replaced root is never a fresh setup offer.
                status = .registeredUnavailable
            }
        } else {
            status = try notConfigured(on: mount)
        }
        try parent.validate()
        try journal.validate()
        try mount.validate()
        guard try EntrySnapshot(parent: journal.fd, name: marker) == savedMarker else {
            throw FileOperationFailure.copyStorageUnavailable
        }
        return status
    }

    private static func notConfigured(on mount: DirectoryAnchor) throws -> PrivateCopyStorageStatus {
        // Configuration can add its one private name only at the mount root.
        guard faccessat(mount.fd, ".", W_OK | X_OK, AT_EACCESS) == 0 else {
            throw FileOperationFailure.copyStorageUnavailable
        }
        try mount.validate()
        return .notConfigured
    }

    static func configure(_ mount: DirectoryAnchor, volume: PersistentVolumeBinding, journal: OperationJournal,
                          cloud: OrdinaryCloudAccess, cancellation: OperationCancellation) throws {
        guard mount.device != journal.anchor.device,
              let registry = PrivateTransferStorage.prepare(for: journal.anchor, journal: journal, cloud: cloud)
        else { throw FileOperationFailure.copyStorageUnavailable }
        if let existing = try registration(volume.uuidValue, in: registry) {
            _ = try openStorage(existing, on: mount, cloud: cloud)
            return
        }
        try cancellation.check()
        let storage = try PrivateTransferStorage.openOrProvisionRoot(in: mount, named: rootPrefix + journal.owner.uuidString,
            owner: journal.owner, cloud: cloud, reservationPrefix: reservationPrefix)
        let approval = Registration(owner: journal.owner, volumeID: volume.uuidValue,
            mountIdentity: mount.identity, rootIdentity: storage.root.identity)
        try approval.requireRoot(storage.root, cloud: cloud)
        try OperationJournal.writeExclusive(JSONEncoder().encode(approval), name: registryName(approval.volumeID), anchor: registry.root)
        _ = try openStorage(approval, on: mount, cloud: cloud)
    }

    static func prepare(for destination: DirectoryAnchor, journal: OperationJournal,
                        cloud: OrdinaryCloudAccess) throws -> PrivateTransferStorage? {
        guard destination.device != journal.anchor.device else { return nil }
        return try openRegistered(for: destination, journalDirectory: journal.anchor.url, owner: journal.owner, cloud: cloud)
    }

    static func openRegistered(for destination: DirectoryAnchor, journalDirectory: URL, owner: UUID,
                               cloud: OrdinaryCloudAccess) throws -> PrivateTransferStorage? {
        do {
            guard let volume = try PersistentVolumeBinding.qualified(in: destination),
                  let approval = try registered(volume.uuidValue, journalDirectory: journalDirectory, owner: owner)
            else { return nil }
            let mount = try DirectoryAnchor(reportedMount(of: destination), resolve: false)
            guard mount.contains(destination) else { throw FileOperationFailure.copyStorageUnavailable }
            let storage = try openStorage(approval, on: mount, cloud: cloud)
            try destination.validate()
            return storage
        } catch { throw FileOperationFailure.copyStorageUnavailable }
    }

    /// Cold review and Undo bind every stage to its original area and volume.
    /// A refused item can retain a verified stage without a publication step.
    @discardableResult
    static func validateRecordedAreas(_ record: JournalRecord, journalDirectory: URL) throws -> [URL: JournalArea] {
        guard record.areas.contains(where: { contains($0.url) }) else { return [:] }
        guard record.version == 3, record.operation == "Copy", record.trashIntents.isEmpty,
              let first = record.areas.first, record.steps.count <= record.areas.count else {
            throw FileOperationFailure.recoveryUncertain
        }
        let root = first.url.deletingLastPathComponent()
        var indexed: [URL: JournalArea] = [:]
        for area in record.areas {
            guard contains(area.url), area.url.deletingLastPathComponent() == root,
                  area.identity.device == first.identity.device, area.privateProductionRoot == nil,
                  area.stagingProof.map({ proof in
                      proof.payload.identity.type == S_IFREG
                          || record.areas.count == 1 && proof.version == 2 && proof.payload.identity.isDirectory
                  }) != false,
                  indexed.updateValue(area, forKey: area.url.appendingPathComponent("payload")) == nil
            else { throw FileOperationFailure.recoveryUncertain }
        }
        let destination = record.steps.first?.destinationParent
        var stagedPaths = Set<URL>(), outputPaths = Set<URL>()
        for step in record.steps {
            guard let area = indexed[step.source], stagedPaths.insert(step.source).inserted,
                  outputPaths.insert(step.destination).inserted, let destination,
                  record.matchesRecorded(step.sourceParent, area.identity),
                  record.matchesRecorded(step.destinationParent, destination), step.destinationParent.device == area.identity.device,
                  !contains(step.destination) else {
                throw FileOperationFailure.recoveryUncertain
            }
            // A directory publication must have the APFS proof of the same
            // complete tree in its one approved area. Older file records keep
            // their existing shape and inverse checks.
            guard step.before.identity.type == S_IFREG || record.areas.count == 1 && step.before.identity.isDirectory
                && area.stagingProof?.payload.matches(step.before) == true else {
                throw FileOperationFailure.recoveryUncertain
            }
        }
        for area in record.areas { try validateOwnedArea(area, record: record, journalDirectory: journalDirectory) }
        return indexed
    }

    static func validateOwnedArea(_ area: JournalArea, record: JournalRecord, journalDirectory: URL) throws {
        guard contains(area.url) else { return }
        guard record.version == 3, record.operation == "Copy", record.trashIntents.isEmpty,
              area.privateProductionRoot == nil,
              let volume = record.persistentVolumes?.binding(for: area.identity.device),
              let approval = try registered(volume.uuidValue, journalDirectory: journalDirectory, owner: record.owner)
        else { throw FileOperationFailure.copyStorageUnavailable }
        let rootURL = area.url.deletingLastPathComponent()
        do {
            let mount = try DirectoryAnchor(rootURL.deletingLastPathComponent(), resolve: false)
            let storage = try openStorage(approval, on: mount, cloud: .init(chosenCloudRoots: []))
            guard storage.root.url == rootURL, recoveryAreaID(for: area.url.lastPathComponent) != nil
            else { throw FileOperationFailure.recoveryUncertain }
            try PrivateTransferStorage.validateRecordedV3Area(area, root: rootURL, record: record)
        } catch { throw FileOperationFailure.copyStorageUnavailable }
    }

    /// For History presentation only. The journal's sealed stage and absent
    /// forward intent describe what was submitted. A live mount is unnecessary
    /// to read that record and its private drive registration.
    static func registeredAreaLocation(_ area: JournalArea, owner: UUID, volume: PersistentVolumeBinding,
                                        journalDirectory: URL) -> Bool {
        let root = area.url.deletingLastPathComponent()
        guard root.lastPathComponent == rootPrefix + owner.uuidString,
              root.deletingLastPathComponent().path != "/", area.identity.isDirectory else { return false }
        return (try? withoutMaterialization {
            guard let approval = try registered(volume.uuidValue, journalDirectory: journalDirectory, owner: owner) else { return false }
            return approval.mountIdentity.isDirectory && approval.rootIdentity.isDirectory
                && approval.mountIdentity.device == approval.rootIdentity.device
                && !approval.mountIdentity.sameObject(as: approval.rootIdentity)
        }) == true
    }

    static func requireMount(_ mount: DirectoryAnchor, volumeID: UUID) throws -> PersistentVolumeBinding {
        var metadata = stat(), filesystem = statfs()
        guard fstat(mount.fd, &metadata) == 0, fstatfs(mount.fd, &filesystem) == 0,
              metadata.st_uid == geteuid(), metadata.st_mode & 0o022 == 0,
              filesystem.f_flags & UInt32(MNT_RDONLY | MNT_IGNORE_OWNERSHIP) == 0,
              try reportedMount(of: mount).path.utf8.elementsEqual(mount.url.path.utf8),
              let volume = try PersistentVolumeBinding.qualified(in: mount), volume.uuidValue == volumeID
        else { throw FileOperationFailure.copyStorageUnavailable }
        return volume
    }

    private static func reportedMount(of directory: DirectoryAnchor) throws -> URL {
        var filesystem = statfs()
        guard fstatfs(directory.fd, &filesystem) == 0 else { throw posixFailure() }
        let name = withUnsafeBytes(of: &filesystem.f_mntonname) { String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) }
        guard let name, name.hasPrefix("/"), name != "/" else { throw FileOperationFailure.copyStorageUnavailable }
        return URL(fileURLWithPath: name, isDirectory: true)
    }

    private static func openStorage(_ approval: Registration, on mount: DirectoryAnchor,
                                    cloud: OrdinaryCloudAccess) throws -> PrivateTransferStorage {
        let url = mount.url.appendingPathComponent(rootPrefix + approval.owner.uuidString, isDirectory: true)
        let root = try mount.openDescendant(url, requiringResident: true)
        let storage = PrivateTransferStorage(root: root, owner: approval.owner, externalRegistration: approval)
        try storage.validateRoot()
        try approval.requireRoot(root, cloud: cloud)
        return storage
    }

    private static func registryName(_ id: UUID) -> String { "drive-\(id.uuidString).json" }

    private static func registered(_ id: UUID, journalDirectory: URL, owner: UUID) throws -> Registration? {
        let root: DirectoryAnchor
        do { root = try DirectoryAnchor(PrivateTransferStorage.url(for: journalDirectory), resolve: false) }
        catch FileOperationFailure.notFound { return nil }
        return try registration(id, in: .init(root: root, owner: owner))
    }

    private static func registration(_ id: UUID, in registry: PrivateTransferStorage) throws -> Registration? {
        let name = registryName(id)
        do { _ = try EntrySnapshot(parent: registry.root.fd, name: name) }
        catch FileOperationFailure.notFound { return nil }
        try registry.validateRoot()
        let data = try OperationJournal.readPrivateRecord(name: name, anchor: registry.root, maximumBytes: 4_096)
        let approval = try JSONDecoder().decode(Registration.self, from: data)
        guard approval.owner == registry.owner, approval.volumeID == id else { throw FileOperationFailure.copyStorageUnavailable }
        try registry.root.validate()
        return approval
    }
}
