import CryptoKit
import Darwin
import Dispatch
import Foundation
import Synchronization

/// Observations, never authority to create seals or mutate filesystem entries.
internal enum GroupedCopyObservationFailure: String, Codable, Sendable {
    case changed, denied, unavailable, unsupported, invalidInventory
}
internal enum GroupedCopyObservedParent: Codable, Equatable, Sendable {
    case matched(EntrySnapshot, NativeRenameVolume)
    case unavailable(GroupedCopyObservationFailure)
}
internal enum GroupedCopyObservedSlot: Codable, Equatable, Sendable {
    case absent
    case verified(VerifiedTree, identityDigest: String)
    case occupied(EntrySnapshot)
    case unavailable(GroupedCopyObservationFailure)

    func verifiedTree(matching seal: GroupedCopySeal) -> VerifiedTree? {
        guard case .verified(let tree, let digest) = self,
              seal.proof.payload.matches(tree), digest == seal.proof.identityDigest else { return nil }
        return tree
    }
}
internal enum GroupedCopyObservedArea: Codable, Equatable, Sendable {
    case absent
    case present(EntrySnapshot, children: [Data])
    case unavailable(GroupedCopyObservationFailure)
}
internal enum GroupedCopyObservedMarker: String, Codable, Sendable {
    case matched, missing, changed, unavailable, notInspected
}
internal struct GroupedCopyGroupObservation: Codable, Equatable, Sendable {
    let ordinal: Int
    let area: GroupedCopyObservedArea
    let marker: GroupedCopyObservedMarker
}
internal struct GroupedCopyMemberObservation: Codable, Equatable, Sendable {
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
    let recordedVolume: NativeRenameVolume
    let liveVolume: NativeRenameVolume?

    /// Same observed fields as the Review digest, without serializing an inventory
    /// that stays inside the current worker. Revisions belong to the classifier.
    func hasSameInventory(as other: Self) -> Bool { inventory == other.inventory }

    /// The existing canonical Review binding. Only a caller that carries this
    /// inventory out of the current worker needs its stable wire digest.
    func inventoryDigest() throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(inventory)
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private var inventory: Inventory {
        .init(owner: owner, job: job, parent: destinationParent,
              reboundVolume: liveVolume == recordedVolume ? nil : liveVolume, groups: groups, members: members)
    }

    private struct Inventory: Encodable, Equatable {
        let owner: UUID
        let job: UUID
        let parent: GroupedCopyObservedParent
        let reboundVolume: NativeRenameVolume?
        let groups: [GroupedCopyGroupObservation]
        let members: [GroupedCopyMemberObservation]
    }
}

internal enum GroupedCopyFilesystemEvidence {
    static let maximumInventoryLanes = 6

    static func privateInventoryLanes(groupCount: Int, availableProcessors: Int) -> Int {
        guard groupCount >= 8 else { return 0 }
        if groupCount >= 16 && availableProcessors >= 12 { return maximumInventoryLanes }
        if groupCount >= 16 && availableProcessors >= 8 { return 4 }
        return 2
    }

    /// Private stages rebind against their recorded APFS volume and live custody.
    /// Journal comparisons stay in the original device namespace. Syscalls
    /// and descriptor guards continue to use the actual current mount.
    struct RecoveryNamespace {
        let destination: DirectoryAnchor
        let liveVolume: NativeRenameVolume
        fileprivate let recordedVolume: NativeRenameVolume
        fileprivate let storage: PrivateTransferStorage?
        var stagingParent: DirectoryAnchor { storage?.root ?? destination }
        var hasApplicationStage: Bool { storage != nil && storage?.externalRegistration == nil }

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
                    try liveVolume.validate(in: storage.root)
                    try storage.root.validate()
                } catch { throw FileOperationFailure.copyStorageUnavailable }
            }
        }
    }

    static func inspect(_ record: GroupedCopyRecord, journalDirectory: URL? = nil, protecting: [URL] = [],
                        cancellation: OperationCancellation) throws -> GroupedCopyFilesystemSnapshot {
        try inspect(GroupedCopyRecord.Checked(record), journalDirectory: journalDirectory,
                    protecting: protecting, cancellation: cancellation)
    }

    static func inspect(_ checked: GroupedCopyRecord.Checked, journalDirectory: URL?, protecting: [URL],
                        cancellation: OperationCancellation, inventoryLanes: Int = 0,
                        beforeLaneRead: (@Sendable (Int) throws -> Void)? = nil) throws -> GroupedCopyFilesystemSnapshot {
        // Undo repeats this inventory for every member. Release temporary
        // Foundation resources between scans while keeping the checked value.
        try autoreleasepool {
            let record = checked.record
            try cancellation.check()
            let destination = record.members[0].manifest.destination
            let namespace: RecoveryNamespace?
            let parentObservation: GroupedCopyObservedParent
            do {
                let opened = try recoveryNamespace(record, journalDirectory: journalDirectory, protecting: protecting)
                parentObservation = .matched(try opened.recordedIdentity(opened.destination.identity), destination.volume)
                namespace = opened
            } catch {
                if error as? FileOperationFailure == .copyStorageUnavailable { throw error }
                namespace = nil
                parentObservation = .unavailable(reason(error))
            }
            let rows: InventoryRows
            if (1...maximumInventoryLanes).contains(inventoryLanes), let namespace, namespace.hasApplicationStage,
               record.groups.count >= inventoryLanes {
                rows = try inspectPartitioned(record, confirming: namespace, journalDirectory: journalDirectory,
                    protecting: protecting, lanes: inventoryLanes, cancellation: cancellation, beforeLaneRead: beforeLaneRead)
            } else {
                rows = try inspectRows(record, groups: record.groups.indices, namespace: namespace,
                                       includesUndeclaredTail: true, cancellation: cancellation)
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
            return GroupedCopyFilesystemSnapshot(owner: record.head.owner, job: record.head.id,
                revision: record.head.revision, destinationParent: finalParent, groups: rows.groups, members: rows.members,
                recordedVolume: destination.volume, liveVolume: namespace?.liveVolume)
        }
    }

    private struct InventoryRows: Sendable {
        var groups: [GroupedCopyGroupObservation] = []
        var members: [GroupedCopyMemberObservation] = []
    }

    private static func inspectRows(_ record: GroupedCopyRecord, groups: Range<Int>, namespace: RecoveryNamespace?,
        includesUndeclaredTail: Bool, cancellation: OperationCancellation) throws -> InventoryRows {
        let groupParent = namespace?.stagingParent
        var rows = InventoryRows()
        rows.groups.reserveCapacity(groups.count)
        let declaredCount = record.groups.last?.members.last.map { $0 + 1 } ?? 0
        let tailCount = includesUndeclaredTail ? record.members.count - declaredCount : 0
        rows.members.reserveCapacity(min(record.members.count, groups.count * record.head.groupSize + tailCount))
        for group in record.groups[groups] {
            try cancellation.check()
            let observed = try observeArea(group.areaURL, expected: group.areaIdentity,
                parent: groupParent, namespace: namespace, limit: group.members.count + 1, cancellation: cancellation)
            let marker: GroupedCopyObservedMarker
            if case .present = observed.value {
                do {
                    guard let area = try observed.currentAnchor() else { throw FileOperationFailure.recoveryUncertain }
                    let entry = try NativeRenameEntry.observe(parent: area, name: GroupedCopyGroup.markerName)
                    guard entry.nameBytes == Data(GroupedCopyGroup.markerName.utf8), entry.identity.size <= 256 else { throw FileOperationFailure.recoveryUncertain }
                    let bytes = try OperationJournal.read(name: GroupedCopyGroup.markerName, anchor: area)
                    try area.validate()
                    marker = bytes == group.marker ? .matched : .changed
                } catch FileOperationFailure.notFound { marker = .missing }
                catch { marker = .unavailable }
            } else { marker = .notInspected }
            rows.groups.append(GroupedCopyGroupObservation(ordinal: group.ordinal, area: observed.value, marker: marker))
            // A fresh descriptor checks each member against this lane's held group.
            for ordinal in group.members {
                try cancellation.check()
                let parent = marker == .matched ? try? observed.currentAnchor() : nil
                rows.members.append(try observeMember(record.members[ordinal], parent: parent,
                    namespace: namespace, cancellation: cancellation))
            }
        }
        if includesUndeclaredTail {
            for member in record.members.dropFirst(declaredCount) {
                rows.members.append(try observeMember(member, parent: nil, namespace: namespace, cancellation: cancellation))
            }
        }
        return rows
    }

    /// Each reader opens its own descriptors and returns only observed values.
    /// The single journal worker waits for all results before it can proceed.
    private static func inspectPartitioned(_ record: GroupedCopyRecord, confirming namespace: RecoveryNamespace,
        journalDirectory: URL?, protecting: [URL], lanes: Int, cancellation: OperationCancellation,
        beforeLaneRead: (@Sendable (Int) throws -> Void)?) throws -> InventoryRows {
        let destination = namespace.destination.identity
        let stage = namespace.stagingParent.identity
        let liveVolume = namespace.liveVolume
        let results = Mutex(Array<Result<InventoryRows, any Error>?>(repeating: nil, count: lanes))
        DispatchQueue.concurrentPerform(iterations: lanes) { lane in
            let start = record.groups.count * lane / lanes
            let end = record.groups.count * (lane + 1) / lanes
            let result = Result {
                try autoreleasepool {
                    try FileOperationDiagnostics.withScope(cancellation.progress) {
                        try withoutMaterialization {
                            try cancellation.check()
                            let local = try recoveryNamespace(record, journalDirectory: journalDirectory, protecting: protecting)
                            guard local.liveVolume == liveVolume, local.destination.identity == destination,
                                  local.stagingParent.identity == stage else { throw FileOperationFailure.destinationChanged }
                            try beforeLaneRead?(lane)
                            try cancellation.check()
                            let rows = try inspectRows(record, groups: start..<end, namespace: local,
                                includesUndeclaredTail: lane == lanes - 1, cancellation: cancellation)
                            try local.validate()
                            return rows
                        }
                    }
                }
            }
            results.withLock { $0[lane] = result }
        }
        var rows = InventoryRows()
        var readerCancelled = false
        try results.withLock { completed in
            for result in completed {
                guard let result else { throw FileOperationFailure.recoveryUncertain }
                switch result {
                case .success(let lane):
                    rows.groups.append(contentsOf: lane.groups)
                    rows.members.append(contentsOf: lane.members)
                case .failure(let error):
                    if error is CancellationError { readerCancelled = true }
                    else { throw error }
                }
            }
        }
        if readerCancelled { throw CancellationError() }
        try cancellation.check()
        guard rows.groups.count == record.groups.count, rows.members.count == record.members.count,
              rows.groups.enumerated().allSatisfy({ $0.offset == $0.element.ordinal }),
              rows.members.enumerated().allSatisfy({ $0.offset == $0.element.ordinal }) else { throw FileOperationFailure.recoveryUncertain }
        return rows
    }

    static func observeReversedMember(_ member: GroupedCopyMember, in group: GroupedCopyGroup,
                                     namespace: RecoveryNamespace, cancellation: OperationCancellation)
        throws -> GroupedCopyMemberObservation {
        guard member.progress.declaration?.groupOrdinal == group.ordinal, let identity = group.areaIdentity else {
            throw FileOperationFailure.recoveryUncertain
        }
        let parent = try namespace.stagingParent.openDescendant(group.areaURL, requiringResident: true)
        guard namespace.matches(parent.identity, recorded: identity) else { throw FileOperationFailure.recoveryUncertain }
        return try observeMember(member, parent: parent, namespace: namespace, cancellation: cancellation)
    }

    private static func observeMember(_ member: GroupedCopyMember, parent: DirectoryAnchor?, namespace: RecoveryNamespace?,
                                      cancellation: OperationCancellation) throws -> GroupedCopyMemberObservation {
        let seal = member.progress.seal
        let publicSlot = try observeSlot(parent: namespace?.destination, namespace: namespace,
            name: member.manifest.destination.nameBytes, seal: seal, cancellation: cancellation)
        guard let declaration = member.progress.declaration else {
            return .init(ordinal: member.ordinal, area: nil, privateSlot: nil, publicSlot: publicSlot)
        }
        let area = try observeArea(declaration.areaURL, expected: seal?.areaIdentity,
            parent: parent, namespace: namespace, limit: 1, cancellation: cancellation)
        let privateSlot: GroupedCopyObservedSlot
        if case .absent = area.value { privateSlot = .absent }
        else {
            let privateParent = seal == nil ? nil : try? area.currentAnchor()
            privateSlot = try observeSlot(parent: privateParent, namespace: namespace, name: declaration.payloadName,
                seal: seal, cancellation: cancellation)
        }
        return .init(ordinal: member.ordinal, area: area.value, privateSlot: privateSlot, publicSlot: publicSlot)
    }

    static func checkedParent(_ slot: GroupedCopySlot) throws -> DirectoryAnchor {
        try slot.validate()
        let parent = try DirectoryAnchor(slot.parent, resolve: false)
        guard parent.identity.sameObject(as: slot.parentIdentity) else { throw FileOperationFailure.destinationChanged }
        try slot.volume.validate(in: parent)
        return parent
    }

    static func recoveryNamespace(_ record: GroupedCopyRecord, journalDirectory: URL?,
                                  protecting: [URL] = []) throws -> RecoveryNamespace {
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
        guard let journalDirectory else { throw FileOperationFailure.copyStorageUnavailable }
        let storage: PrivateTransferStorage
        if stage.location == .application {
            do {
                let journal = try DirectoryAnchor(journalDirectory, resolve: false)
                try live.validate(in: journal)
                let expected = EntrySnapshot(stage.identity, recordedDevice: live.device)
                let root = try PrivateTransferStorage.openRecordedRoot(stage.url, identity: expected,
                    journalDirectory: journalDirectory, owner: record.head.owner, protecting: protecting)
                storage = PrivateTransferStorage(root: root, owner: record.head.owner)
            } catch { throw FileOperationFailure.copyStorageUnavailable }
        } else if let registered = try ExternalCopyStorage.openRegistered(for: destination, journalDirectory: journalDirectory,
                    owner: record.head.owner, cloud: .init(chosenCloudRoots: [])), registered.externalRegistration != nil,
                  OperationJournal.sameURLRepresentation(stage.url, registered.root.url) {
            storage = registered
        } else {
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

    /// Check the immediate application-private entries. An unsupported native
    /// attribute set returns false so the caller can perform its usual inventory.
    /// Active payloads and their parents are still independently pinned at mutation.
    static func validatePrivateGroupChildren(in anchor: DirectoryAnchor, allowed: Set<Data>, marker: NativeRenameEntry,
                                             cancellation: OperationCancellation) throws -> Bool {
        try cancellation.check()
        try anchor.validate()
        let fd = openat(anchor.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        let before = try EntrySnapshot(fd: fd)
        guard before.sameObject(as: anchor.identity) else { throw FileOperationFailure.destinationChanged }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        let names = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_ERROR) | UInt32(ATTR_CMN_NAME)
        let kinds = UInt32(ATTR_CMN_DEVID) | UInt32(ATTR_CMN_OBJTYPE) | UInt32(ATTR_CMN_FLAGS)
        let identities = UInt32(ATTR_CMN_FILEID) | UInt32(ATTR_CMN_PARENTID)
        request.commonattr = names | kinds | identities
        request.dirattr = UInt32(ATTR_DIR_MOUNTSTATUS)
        request.forkattr = UInt32(ATTR_CMNEXT_LINKID)
        let options = UInt64(FSOPT_PACK_INVAL_ATTRS | FSOPT_ATTR_CMN_EXTENDED)
        var remaining = allowed
        let complete = try withUnsafeTemporaryAllocation(byteCount: 4096, alignment: 8) { buffer in
            buffer.initializeMemory(as: UInt8.self, repeating: 0)
            while true {
                try cancellation.check()
                let count = getattrlistbulk(fd, &request, buffer.baseAddress!, buffer.count, options)
                if count == 0 { return true }
                if count < 0 {
                    let error = errno
                    if error == ENOTSUP || error == EINVAL { return false }
                    throw posixFailure(error)
                }
                guard count <= remaining.count else { throw FileOperationFailure.recoveryUncertain }
                var offset = 0
                for _ in 0..<count {
                    try cancellation.check()
                    guard offset <= buffer.count - 28 else { throw FileOperationFailure.recoveryUncertain }
                    let length = Int(buffer.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                    guard length >= 28, length.isMultiple(of: 8), length <= buffer.count - offset else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                    let record = UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + length)])
                    offset += length
                    let common = record.loadUnaligned(fromByteOffset: 4, as: UInt32.self)
                    if common & UInt32(ATTR_CMN_ERROR) != 0,
                       record.loadUnaligned(fromByteOffset: 24, as: UInt32.self) != 0 {
                        throw FileOperationFailure.recoveryUncertain
                    }
                    // The requested layout is packed to four-byte boundaries.
                    // Directory attributes are present only for directory rows.
                    guard common == request.commonattr, record.loadUnaligned(fromByteOffset: 8, as: UInt32.self) == 0,
                          record.loadUnaligned(fromByteOffset: 16, as: UInt32.self) == 0,
                          record.loadUnaligned(fromByteOffset: 20, as: UInt32.self) == request.forkattr else { return false }
                    guard length >= 72 else { throw FileOperationFailure.recoveryUncertain }
                    let kind = record.loadUnaligned(fromByteOffset: 40, as: UInt32.self)
                    let directory = kind == UInt32(VDIR.rawValue)
                    guard directory || kind == UInt32(VREG.rawValue) else { throw FileOperationFailure.recoveryUncertain }
                    let linkOffset = directory ? 68 : 64
                    guard record.loadUnaligned(fromByteOffset: 12, as: UInt32.self) == (directory ? request.dirattr : 0)
                    else { return false }
                    guard length >= linkOffset + 8 else { throw FileOperationFailure.recoveryUncertain }
                    let nameOffset = 28 + Int(record.loadUnaligned(fromByteOffset: 28, as: Int32.self))
                    let nameLength = Int(record.loadUnaligned(fromByteOffset: 32, as: UInt32.self))
                    let fileID = record.loadUnaligned(fromByteOffset: 48, as: UInt64.self)
                    let linkID = record.loadUnaligned(fromByteOffset: linkOffset, as: UInt64.self)
                    let flags = record.loadUnaligned(fromByteOffset: 44, as: UInt32.self)
                    guard nameOffset >= linkOffset + 8, nameOffset <= length, nameLength > 1, nameLength <= length - nameOffset,
                          record[nameOffset + nameLength - 1] == 0, fileID != 0, linkID != 0,
                          record.loadUnaligned(fromByteOffset: 36, as: dev_t.self) == before.device,
                          record.loadUnaligned(fromByteOffset: 56, as: UInt64.self) == UInt64(before.inode),
                          flags & UInt32(SF_FIRMLINK | SF_DATALESS) == 0,
                          !directory || record.loadUnaligned(fromByteOffset: 64, as: UInt32.self) == 0
                    else { throw FileOperationFailure.recoveryUncertain }
                    let name = Data(record[nameOffset..<(nameOffset + nameLength - 1)])
                    guard remaining.remove(name) != nil else { throw FileOperationFailure.recoveryUncertain }
                    // Bulk attributes can describe the underlying vnode of a
                    // mount point. Resolve the actual child once through the held parent.
                    var child = stat()
                    guard fstatat(anchor.fd, String(decoding: name, as: UTF8.self), &child, AT_SYMLINK_NOFOLLOW) == 0,
                          child.st_dev == before.device, UInt64(child.st_ino) == fileID,
                          child.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                          child.st_flags & UInt32(SF_FIRMLINK | SF_DATALESS) == 0
                    else { throw FileOperationFailure.recoveryUncertain }
                    if name == marker.nameBytes {
                        guard !directory, fileID == marker.fileID, linkID == marker.linkID else {
                            throw FileOperationFailure.recoveryUncertain
                        }
                    } else if !directory { throw FileOperationFailure.recoveryUncertain }
                }
            }
        }
        guard complete else { return false }
        guard !remaining.contains(marker.nameBytes), try EntrySnapshot(fd: fd) == before else {
            throw FileOperationFailure.recoveryUncertain
        }
        try anchor.validate()
        return true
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
            let tree = try verifiedTree(parent: parent.fd, name: literal, cancellation: cancellation,
                matchingRootObject: entry.identity, prefersSmallAttributeReads: namespace.hasApplicationStage)
            try cancellation.check()
            let checkedFile = try EntrySnapshot(parent: parent.fd, name: literal)
            let current = try NativeRenameEntry.observe(parent: parent, name: literal)
            guard tree.identity == entry.identity, checkedFile == entry.identity, current.identity == entry.identity,
                  current.nameBytes == name else { return .unavailable(.changed) }
            try parent.validate()
            let recorded = try namespace.recordedTree(tree)
            let node = TreeNode(snapshot: recorded.identity, linkTarget: nil)
            return .verified(recorded, identityDigest: stagingIdentityDigest(["": node]))
        } catch is CancellationError { throw CancellationError() }
        catch { return .unavailable(reason(error)) }
    }

    private struct AreaObservation {
        let value: GroupedCopyObservedArea
        let anchor: DirectoryAnchor?

        init(_ value: GroupedCopyObservedArea, anchor: DirectoryAnchor? = nil) {
            self.value = value; self.anchor = anchor
        }

        func currentAnchor() throws -> DirectoryAnchor? {
            guard let anchor else { return nil }
            try anchor.validate()
            var facts = stat()
            guard fstat(anchor.fd, &facts) == 0 else { throw posixFailure() }
            guard EntrySnapshot(facts).sameObject(as: anchor.identity),
                  facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw FileOperationFailure.destinationChanged }
            return anchor
        }
    }

    private static func observeArea(_ url: URL, expected: EntrySnapshot?, parent: DirectoryAnchor?, namespace: RecoveryNamespace?, limit: Int,
                                    cancellation: OperationCancellation) throws -> AreaObservation {
        try cancellation.check()
        guard let parent, let namespace else { return .init(.unavailable(.unavailable)) }
        do {
            guard let entry = try NativeRenameEntry.optional(parent: parent, name: url.lastPathComponent) else { return .init(.absent) }
            guard entry.nameBytes == Data(url.lastPathComponent.utf8), entry.identity.type == S_IFDIR,
                  let expected, namespace.matches(entry.identity, recorded: expected) else { return .init(.unavailable(.changed)) }
            let area = try parent.openDescendant(url, requiringResident: true)
            guard namespace.matches(area.identity, recorded: expected) else { return .init(.unavailable(.changed)) }
            let names = try children(in: area, cancellation: cancellation, limit: limit + 1)
            guard names.count <= limit else { return .init(.unavailable(.invalidInventory)) }
            let bytes = try names.map { name -> Data in
                let child = try NativeRenameEntry.observe(parent: area, name: name)
                guard child.nameBytes == Data(name.utf8) else { throw FileOperationFailure.recoveryUncertain }
                return child.nameBytes
            }
            try area.validate(); try parent.validate()
            return .init(.present(try namespace.recordedIdentity(area.identity), children: bytes), anchor: area)
        } catch is CancellationError { throw CancellationError() }
        catch { return .init(.unavailable(reason(error))) }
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
