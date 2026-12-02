import CryptoKit
import Darwin
import Foundation

/// Observations, never authority to create seals or mutate filesystem entries.
internal enum GroupedCopyObservationFailure: String, Codable, Sendable {
    case changed, denied, unavailable, unsupported, invalidInventory
}
internal enum GroupedCopyObservedParent: Codable, Sendable {
    case matched(EntrySnapshot, NativeRenameVolume)
    case unavailable(GroupedCopyObservationFailure)
}
internal enum GroupedCopyObservedSlot: Codable, Sendable {
    case absent
    case verified(VerifiedTree, identityDigest: String)
    case occupied(EntrySnapshot)
    case unavailable(GroupedCopyObservationFailure)
}
internal enum GroupedCopyObservedArea: Codable, Sendable {
    case absent
    case present(EntrySnapshot, children: [Data])
    case unavailable(GroupedCopyObservationFailure)
}
internal enum GroupedCopyObservedMarker: String, Codable, Sendable {
    case matched, missing, changed, unavailable, notInspected
}
internal struct GroupedCopyGroupObservation: Codable, Sendable {
    let ordinal: Int
    let area: GroupedCopyObservedArea
    let marker: GroupedCopyObservedMarker
}
internal struct GroupedCopyMemberObservation: Codable, Sendable {
    let ordinal: Int
    /// Nil only for a never-declared member.
    let area: GroupedCopyObservedArea?
    let privateSlot: GroupedCopyObservedSlot?
    let publicSlot: GroupedCopyObservedSlot
}
internal struct GroupedCopyFilesystemSnapshot: Sendable {
    let owner: UUID
    let job: UUID
    let revision: Int
    let destinationParent: GroupedCopyObservedParent
    let groups: [GroupedCopyGroupObservation]
    let members: [GroupedCopyMemberObservation]
    /// Actual observations only; excludes revision and mutable journal state.
    let inventoryDigest: String
    var liveVolume: NativeRenameVolume? = nil
}

internal enum GroupedCopyFilesystemEvidence {
    /// Only registered private external stages may reopen on a changed mount.
    /// Journal comparisons stay in the original device namespace. Syscalls
    /// and descriptor guards continue to use the actual current mount.
    struct RecoveryNamespace {
        let destination: DirectoryAnchor
        let liveVolume: NativeRenameVolume
        fileprivate let recordedVolume: NativeRenameVolume
        fileprivate let storage: PrivateTransferStorage?
        var stagingParent: DirectoryAnchor { storage?.root ?? destination }

        func recordedIdentity(_ current: EntrySnapshot) throws -> EntrySnapshot {
            guard current.device == liveVolume.device else { throw FileOperationFailure.sourceChanged }
            return .init(current, recordedDevice: recordedVolume.device)
        }

        func matches(_ current: EntrySnapshot, recorded: EntrySnapshot) -> Bool {
            (try? recordedIdentity(current).sameObject(as: recorded)) == true
        }

        func recordedTree(_ tree: VerifiedTree) throws -> VerifiedTree {
            .init(identity: try recordedIdentity(tree.identity), digest: tree.digest, nativeTrashDigest: tree.nativeTrashDigest,
                  osManagedSecurityV1: tree.osManagedSecurityV1, publicTreeQuarantineV16: tree.publicTreeQuarantineV16)
        }

        func validate() throws {
            try destination.validate()
            try liveVolume.validate(in: destination)
            if let storage {
                do {
                    try storage.externalRegistration?.requireRoot(storage.root, cloud: nil)
                    try storage.validateRoot()
                    try storage.root.validate()
                } catch { throw FileOperationFailure.copyStorageUnavailable }
            }
        }
    }

    static func inspect(_ record: GroupedCopyRecord, journalDirectory: URL? = nil,
                        cancellation: OperationCancellation) throws -> GroupedCopyFilesystemSnapshot {
        try record.validate()
        try cancellation.check()
        let destination = record.members[0].manifest.destination
        let namespace: RecoveryNamespace?
        let parentObservation: GroupedCopyObservedParent
        do {
            let opened = try recoveryNamespace(record, journalDirectory: journalDirectory)
            parentObservation = .matched(try opened.recordedIdentity(opened.destination.identity), destination.volume)
            namespace = opened
        } catch {
            if error as? FileOperationFailure == .copyStorageUnavailable { throw error }
            namespace = nil
            parentObservation = .unavailable(reason(error))
        }
        let groupParent = namespace?.stagingParent
        var groups: [GroupedCopyGroupObservation] = []
        var members: [GroupedCopyMemberObservation] = []
        for group in record.groups {
            try cancellation.check()
            let observed = try observeArea(group.areaURL, expected: group.areaIdentity,
                parent: groupParent, namespace: namespace, limit: group.members.count + 1, cancellation: cancellation)
            let marker: GroupedCopyObservedMarker
            if case .present = observed, group.areaIdentity != nil {
                do {
                    guard let groupParent, let namespace else { throw FileOperationFailure.recoveryUncertain }
                    let area = try groupParent.openDescendant(group.areaURL, requiringResident: true)
                    guard let identity = group.areaIdentity, namespace.matches(area.identity, recorded: identity)
                    else { throw FileOperationFailure.sourceChanged }
                    let entry = try NativeRenameEntry.observe(parent: area, name: GroupedCopyGroup.markerName)
                    guard entry.nameBytes == Data(GroupedCopyGroup.markerName.utf8), entry.identity.size <= 256 else { throw FileOperationFailure.recoveryUncertain }
                    let bytes = try OperationJournal.read(name: GroupedCopyGroup.markerName, anchor: area)
                    try area.validate()
                    marker = bytes == group.marker ? .matched : .changed
                } catch FileOperationFailure.notFound { marker = .missing }
                catch { marker = .unavailable }
            } else { marker = .notInspected }
            groups.append(GroupedCopyGroupObservation(ordinal: group.ordinal, area: observed, marker: marker))
        }
        for member in record.members {
            try cancellation.check()
            let publicSlot = try observeSlot(parent: namespace?.destination, namespace: namespace, name: member.manifest.destination.nameBytes,
                seal: member.progress.seal, cancellation: cancellation)
            var areaObservation: GroupedCopyObservedArea?
            var privateSlot: GroupedCopyObservedSlot?
            if let declaration = member.progress.declaration {
                let group = record.groups[declaration.groupOrdinal]
                let memberParent: DirectoryAnchor?
                if case .present = groups[group.ordinal].area, groups[group.ordinal].marker == .matched, let namespace {
                    let candidate = try? groupParent?.openDescendant(group.areaURL, requiringResident: true)
                    memberParent = candidate.flatMap { candidate in
                        group.areaIdentity.map { namespace.matches(candidate.identity, recorded: $0) ? candidate : nil } ?? nil
                    }
                } else { memberParent = nil }
                areaObservation = try observeArea(declaration.areaURL, expected: member.progress.seal?.areaIdentity,
                    parent: memberParent, namespace: namespace, limit: 1, cancellation: cancellation)
                let privateParent: DirectoryAnchor?
                if case .present? = areaObservation, let seal = member.progress.seal, let namespace {
                    let candidate = try? memberParent?.openDescendant(declaration.areaURL, requiringResident: true)
                    privateParent = candidate.flatMap { namespace.matches($0.identity, recorded: seal.areaIdentity) ? $0 : nil }
                } else { privateParent = nil }
                if case .absent? = areaObservation { privateSlot = .absent }
                else { privateSlot = try observeSlot(parent: privateParent, namespace: namespace, name: declaration.payloadName,
                    seal: member.progress.seal, cancellation: cancellation) }
            }
            members.append(GroupedCopyMemberObservation(ordinal: member.ordinal, area: areaObservation,
                privateSlot: privateSlot, publicSlot: publicSlot))
        }
        try cancellation.check()
        // This second parent guard catches a moved/replaced anchor during the scan.
        var finalParent = parentObservation
        if let namespace {
            do { try namespace.validate() }
            catch {
                if error as? FileOperationFailure == .copyStorageUnavailable { throw error }
                finalParent = .unavailable(reason(error))
            }
        }
        struct Inventory: Encodable {
            let owner: UUID; let job: UUID
            let parent: GroupedCopyObservedParent
            let reboundVolume: NativeRenameVolume?
            let groups: [GroupedCopyGroupObservation]; let members: [GroupedCopyMemberObservation]
        }
        let liveVolume = namespace?.liveVolume
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(Inventory(owner: record.head.owner, job: record.head.id,
            parent: finalParent, reboundVolume: liveVolume == destination.volume ? nil : liveVolume, groups: groups, members: members))
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return GroupedCopyFilesystemSnapshot(owner: record.head.owner, job: record.head.id,
            revision: record.head.revision, destinationParent: finalParent, groups: groups, members: members,
            inventoryDigest: digest, liveVolume: liveVolume)
    }

    static func checkedParent(_ slot: GroupedCopySlot) throws -> DirectoryAnchor {
        try slot.validate()
        let parent = try DirectoryAnchor(slot.parent, resolve: false)
        guard parent.identity.sameObject(as: slot.parentIdentity) else { throw FileOperationFailure.destinationChanged }
        try slot.volume.validate(in: parent)
        return parent
    }

    static func recoveryNamespace(_ record: GroupedCopyRecord, journalDirectory: URL?) throws -> RecoveryNamespace {
        let slot = record.members[0].manifest.destination
        guard let stage = record.head.privateStage else {
            return .init(destination: try checkedParent(slot), liveVolume: slot.volume, recordedVolume: slot.volume, storage: nil)
        }
        try slot.validate()
        let destination = try DirectoryAnchor(slot.parent, resolve: false)
        guard let live = try NativeRenameVolume.qualified(in: destination), live.uuid == slot.volume.uuid else {
            throw FileOperationFailure.destinationChanged
        }
        guard EntrySnapshot(destination.identity, recordedDevice: slot.volume.device).sameObject(as: slot.parentIdentity) else {
            throw FileOperationFailure.destinationChanged
        }
        guard let journalDirectory,
              let storage = try ExternalCopyStorage.openRegistered(for: destination, journalDirectory: journalDirectory,
                  owner: record.head.owner, cloud: .init(chosenCloudRoots: [])), storage.externalRegistration != nil,
              OperationJournal.sameURLRepresentation(stage.url, storage.root.url), storage.root.device == live.device else {
            throw FileOperationFailure.copyStorageUnavailable
        }
        let namespace = RecoveryNamespace(destination: destination, liveVolume: live, recordedVolume: slot.volume, storage: storage)
        guard namespace.matches(storage.root.identity, recorded: stage.identity) else { throw FileOperationFailure.copyStorageUnavailable }
        try namespace.validate()
        return namespace
    }

    static func children(in anchor: DirectoryAnchor, cancellation: OperationCancellation, limit: Int) throws -> [String] {
        try checkedDirectoryNames(in: anchor, limit: limit, checking: cancellation.check)
    }

    private static func observeSlot(parent: DirectoryAnchor?, namespace: RecoveryNamespace?, name: Data, seal: GroupedCopySeal?,
                                    cancellation: OperationCancellation) throws -> GroupedCopyObservedSlot {
        try cancellation.check()
        guard let parent, let namespace, let literal = String(data: name, encoding: .utf8) else { return .unavailable(.unavailable) }
        do {
            guard let entry = try NativeRenameEntry.optional(parent: parent, name: literal) else { return .absent }
            guard entry.nameBytes == name else { return .occupied(entry.identity) }
            guard let seal, namespace.matches(entry.identity, recorded: seal.proof.payload.identity), entry.identity.type == S_IFREG else {
                return .occupied(entry.identity)
            }
            try GroupedCopyAdmission.requireResidentRegular(parent: parent, name: literal, expected: entry.identity)
            let tree = try verifiedTree(parent: parent.fd, name: literal, cancellation: cancellation)
            let nodes = try snapshotTree(parent: parent.fd, name: literal, cancellation: cancellation)
            let current = try NativeRenameEntry.observe(parent: parent, name: literal)
            guard nodes.count == 1, tree.identity == entry.identity, current.identity == entry.identity,
                  current.nameBytes == name else { return .unavailable(.changed) }
            try parent.validate()
            let recorded = try nodes.mapValues { TreeNode(snapshot: try namespace.recordedIdentity($0.snapshot), linkTarget: $0.linkTarget) }
            return .verified(try namespace.recordedTree(tree), identityDigest: stagingIdentityDigest(recorded))
        } catch is CancellationError { throw CancellationError() }
        catch { return .unavailable(reason(error)) }
    }

    private static func observeArea(_ url: URL, expected: EntrySnapshot?, parent: DirectoryAnchor?, namespace: RecoveryNamespace?, limit: Int,
                                    cancellation: OperationCancellation) throws -> GroupedCopyObservedArea {
        try cancellation.check()
        guard let parent, let namespace else { return .unavailable(.unavailable) }
        do {
            guard let entry = try NativeRenameEntry.optional(parent: parent, name: url.lastPathComponent) else { return .absent }
            guard entry.nameBytes == Data(url.lastPathComponent.utf8), entry.identity.type == S_IFDIR,
                  let expected, namespace.matches(entry.identity, recorded: expected) else { return .unavailable(.changed) }
            let area = try parent.openDescendant(url, requiringResident: true)
            guard namespace.matches(area.identity, recorded: expected) else { return .unavailable(.changed) }
            let names = try children(in: area, cancellation: cancellation, limit: limit + 1)
            guard names.count <= limit else { return .unavailable(.invalidInventory) }
            let bytes = try names.map { name -> Data in
                let child = try NativeRenameEntry.observe(parent: area, name: name)
                guard child.nameBytes == Data(name.utf8) else { throw FileOperationFailure.recoveryUncertain }
                return child.nameBytes
            }
            try area.validate(); try parent.validate()
            return .present(try namespace.recordedIdentity(area.identity), children: bytes)
        } catch is CancellationError { throw CancellationError() }
        catch { return .unavailable(reason(error)) }
    }

    private static func reason(_ error: Error) -> GroupedCopyObservationFailure {
        switch error {
        case FileOperationFailure.sourceChanged, FileOperationFailure.destinationChanged: .changed
        case FileOperationFailure.accessDenied: .denied
        case FileOperationFailure.unsupported: .unsupported
        case FileOperationFailure.recoveryUncertain: .invalidInventory
        default: .unavailable
        }
    }
}
