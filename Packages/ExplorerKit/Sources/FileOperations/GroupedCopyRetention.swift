import Darwin
import Foundation

internal enum GroupedCopyRetentionCheckpointStage: String, Codable, Sendable, CaseIterable {
    case inventoryVerified, invalidationWillCommit, invalidationCommitted
    case trashIntentWillCommit, trashIntentCommitted, nativeTrashWillEnter, nativeTrashReturned
    case returnedLocationRecorded, trashSynced, trashOutcomeWillCommit, trashOutcomeRecorded
    case cleanupTerminalWillCommit, cleanupTerminalCommitted
}
internal struct GroupedCopyRetentionCheckpoint: Sendable {
    let stage: GroupedCopyRetentionCheckpointStage
    let recordID: UUID
    let revision: Int
    let groupOrdinal: Int?
}
internal struct GroupedCopyRetentionHooks: Sendable {
    var checkpoint: (@Sendable (GroupedCopyRetentionCheckpoint, OperationCancellation) throws -> Void)? = nil
}

private struct GroupedRetentionBinding {
    struct Application {
        let state: DirectoryAnchor
        let journal: DirectoryAnchor
    }

    let namespace: GroupedCopyFilesystemEvidence.RecoveryNamespace
    let application: Application?

    var stageParent: DirectoryAnchor { namespace.stagingParent }

    func validate() throws {
        try namespace.validate()
        guard let application else { return }
        let state = application.state
        try state.validate()
        var facts = stat()
        var filesystem = statfs()
        guard fstat(state.fd, &facts) == 0, facts.st_uid == geteuid(), facts.st_mode & 0o022 == 0,
              facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0,
              fstatfs(state.fd, &filesystem) == 0, filesystem.f_flags & UInt32(MNT_RDONLY) == 0 else {
            throw FileOperationFailure.copyStorageUnavailable
        }
        try requireNoExtendedACL(state.fd, failure: .copyStorageUnavailable)
        try namespace.liveVolume.validate(in: state)
        try OrdinaryCloudAccess(chosenCloudRoots: []).requireDirectory(state)
        let journal = try state.openDescendant(application.journal.url, requiringResident: true)
        let root = try state.openDescendant(stageParent.url, requiringResident: true)
        guard journal.identity.sameObject(as: application.journal.identity),
              root.identity.sameObject(as: stageParent.identity) else { throw FileOperationFailure.copyStorageUnavailable }
        try application.journal.validate()
        try state.validate()
    }
}

extension RecoverableFileOperations {
    internal func groupedRetentionRecord(_ record: GroupedCopyRecord,
        cancellation: OperationCancellation) throws -> RecoveryRetentionRecord {
        if record.head.state == .cleaned {
            let reason = "Recovery copies were already moved to Trash. Undo has ended for this operation."
            let areas = record.groups.compactMap { group -> RecoveryRetentionArea? in
                guard case .confirmed(_, let target, _) = group.cleanup else { return nil }
                return RecoveryRetentionArea(url: target, logicalBytes: nil, verified: false, protectionReason: reason)
            }
            return RecoveryRetentionRecord(id: record.head.id, operation: "copy", createdAt: record.head.createdAt,
                state: record.head.state.rawValue, areas: areas, logicalBytes: nil, canCleanup: false, protectionReason: reason)
        }
        if let stage = record.head.privateStage,
           stage.location != .application || !automaticallyGroupsPrivateCopies || nativeTrashPolicy != .existingVerifiedPaths {
            return try inspectPrivateGroupedRetention(record, cancellation: cancellation)
        }
        var areas: [RecoveryRetentionArea] = []
        var reason: String?
        var bytes: Int64 = 0
        do {
            func inspect() throws -> [Int: VerifiedTree] {
                let binding = try groupedRetentionBinding(record)
                return try groupedRetentionInventory(record, binding: binding, cancellation: cancellation)
            }
            let inventory = if record.head.privateStage == nil { try inspect() }
                else { try withoutMaterialization(inspect) }
            for group in record.groups where group.areaIdentity != nil {
                let tree = inventory[group.ordinal]
                let logical = try groupedRetainedBytes(group, record: record)
                let (sum, overflow) = bytes.addingReportingOverflow(logical)
                guard !overflow else { throw FileOperationFailure.unsupported }
                bytes = sum
                let shownURL: URL
                if case .confirmed(_, let target, _) = group.cleanup { shownURL = target }
                else { shownURL = group.areaURL }
                let hasPayload: Bool? = record.head.privateStage == nil ? nil : group.members.contains {
                    ["sealed", "undone"].contains(record.members[$0].progress.phase)
                }
                areas.append(RecoveryRetentionArea(url: shownURL, logicalBytes: logical,
                    verified: tree != nil || group.cleanup.phase == "confirmed", protectionReason: nil,
                    containsRetainedItems: hasPayload))
            }
            if areas.isEmpty { reason = "This job has no retained recovery area." }
        } catch {
            if error is CancellationError { throw error }
            reason = "Recovery data is unfinished, changed or unavailable. It remains protected."
            areas = record.groups.filter { $0.creationClosure != .neverCreated }.map { group in
                let location: URL
                switch group.cleanup {
                case .returned(_, let target), .confirmed(_, let target, _): location = target
                default: location = group.areaURL
                }
                return RecoveryRetentionArea(url: location, logicalBytes: nil, verified: false, protectionReason: reason)
            }
        }
        return RecoveryRetentionRecord(id: record.head.id, operation: "copy", createdAt: record.head.createdAt,
            state: record.head.state.rawValue, areas: areas, logicalBytes: reason == nil ? bytes : nil,
            canCleanup: reason == nil, protectionReason: reason)
    }

    /// Reports the contents of the original registered storage without granting
    /// the adjacent staging protocol's cleanup authority to a private group.
    private func inspectPrivateGroupedRetention(_ record: GroupedCopyRecord,
        cancellation: OperationCancellation) throws -> RecoveryRetentionRecord {
        let groups = record.groups.filter { $0.creationClosure != .neverCreated }
        let areas: [RecoveryRetentionArea]
        let logicalBytes: Int64?
        let reason: String
        do {
            guard [.completed, .stoppedSettled, .undone].contains(record.head.state) else {
                throw FileOperationFailure.recoveryUncertain
            }
            let observed = try withoutMaterialization {
                try inspectGroupedCopy(record, cancellation: cancellation)
            }
            let checked = try GroupedCopyRecoveryClassifier.classify(record, observed: observed)
            guard checked.fullyAccounted else { throw FileOperationFailure.recoveryUncertain }
            var bytes: Int64 = 0
            areas = try groups.map { group in
                try cancellation.check()
                let logical = try groupedRetainedBytes(group, record: record)
                let (sum, overflow) = bytes.addingReportingOverflow(logical)
                guard !overflow else { throw FileOperationFailure.unsupported }
                bytes = sum
                let holdsPayload = group.members.contains { [.sealedUnpublished, .confirmedUndone].contains(checked.members[$0].state) }
                return RecoveryRetentionArea(url: group.areaURL, logicalBytes: logical, verified: true,
                    protectionReason: nil, containsRetainedItems: holdsPayload)
            }
            logicalBytes = bytes
            reason = groups.isEmpty ? "This job has no retained recovery area." : "Private staging is kept with this operation."
        } catch is CancellationError { throw CancellationError() }
        catch {
            reason = error as? FileOperationFailure == .copyStorageUnavailable
                ? "The registered private copy storage is unavailable. Its recovery data remains protected."
                : "Private recovery data is unfinished, changed or unavailable. It remains protected."
            areas = groups.map { RecoveryRetentionArea(url: $0.areaURL, logicalBytes: nil, verified: false, protectionReason: reason) }
            logicalBytes = nil
        }
        return RecoveryRetentionRecord(id: record.head.id, operation: "copy", createdAt: record.head.createdAt,
            state: record.head.state.rawValue, areas: areas, logicalBytes: logicalBytes, canCleanup: false, protectionReason: reason)
    }

    /// Called only by the existing explicitly confirmed cleanup command, under the
    /// serial worker and catalog writer lock. Unknown native outcomes never retry.
    internal func cleanupGroupedRecord(_ edit: GroupedCopyEditSession, journal: OperationJournal,
        cancellation: OperationCancellation) -> RecoverableOperationResult {
        var outcomes: [FileOperationOutcome] = []
        // A fresh refusal must still report every native target already durable
        // in this record. These locations grant no authority to retry Trash.
        var knownLocations: [URL] = edit.snapshot.groups.compactMap { group in
            switch group.cleanup {
            case .returned(_, let target), .confirmed(_, let target, _): target
            default: nil
            }
        }
        var active: Int?
        do {
            let binding = try groupedRetentionBinding(edit.snapshot, journal: journal.anchor)
            let parent = binding.stageParent
            let initial = try groupedRetentionInventory(edit.snapshot, binding: binding, cancellation: cancellation)
            guard !edit.snapshot.groups.isEmpty,
                  edit.snapshot.groups.contains(where: { $0.areaIdentity != nil }) else { throw FileOperationFailure.invalidRequest }
            try groupedRetentionCheckpoint(.inventoryVerified, edit: edit, cancellation: cancellation)
            if !edit.snapshot.head.undoInvalidated {
                try groupedRetentionCheckpoint(.invalidationWillCommit, edit: edit, cancellation: cancellation)
                try cancellation.check()
                // Recheck the entire job after the last observer, before the
                // irreversible revocation of Undo, not just before native Trash.
                let beforeInvalidation = try groupedRetentionInventory(edit.snapshot, binding: binding, cancellation: cancellation)
                guard beforeInvalidation.count == initial.count else { throw FileOperationFailure.sourceChanged }
                for (ordinal, before) in initial {
                    guard let current = beforeInvalidation[ordinal], before.matches(current) else {
                        throw FileOperationFailure.sourceChanged
                    }
                }
                try edit.beginCleanup(); try journal.save(edit)
                try groupedRetentionCheckpoint(.invalidationCommitted, edit: edit, cancellation: cancellation)
            }
            for ordinal in edit.snapshot.groups.indices {
                active = ordinal
                try cancellation.check()
                let group = edit.snapshot.groups[ordinal]
                if group.creationClosure == .neverCreated || group.cleanup.phase == "confirmed" { continue }
                guard group.cleanup.phase == "none", let before = initial[ordinal] else { throw FileOperationFailure.recoveryUncertain }
                cancellation.progress?.begin(.retaining, source: group.areaURL,
                    index: ordinal + 1, count: edit.snapshot.groups.count, items: edit.snapshot.groups.count)
                let fresh = try groupedRetentionInventory(edit.snapshot, binding: binding, cancellation: cancellation)
                guard let current = fresh[ordinal], before.matches(current) else { throw FileOperationFailure.sourceChanged }
                let intent = GroupedCopyCleanupIntent(id: UUID(), before: current, parent: parent.identity)
                try groupedRetentionCheckpoint(.trashIntentWillCommit, edit: edit, group: ordinal, cancellation: cancellation)
                try cancellation.check()
                try edit.recordCleanupIntent(intent, group: ordinal); try journal.save(edit)
                try groupedRetentionCheckpoint(.trashIntentCommitted, edit: edit, group: ordinal, cancellation: cancellation)
                _ = try groupedRetentionInventory(edit.snapshot, binding: binding, liveIntent: intent.id, cancellation: cancellation)
                try groupedRetentionCheckpoint(.nativeTrashWillEnter, edit: edit, group: ordinal, cancellation: cancellation)
                // Revalidate after the final observer, immediately before native entry.
                _ = try groupedRetentionInventory(edit.snapshot, binding: binding, liveIntent: intent.id, cancellation: cancellation)
                let segment = cancellation.segment()
                try segment.beginMutation()
                var returned: NSURL?
                var nativeFailure: Error?
                if let injected = hooks.retentionTrash {
                    do { returned = try injected(group.areaURL) as NSURL }
                    catch { nativeFailure = error }
                } else {
                    do { try FileManager().trashItem(at: group.areaURL, resultingItemURL: &returned) }
                    catch { nativeFailure = error }
                }
                // Capture the native returned URL before any post-call check or
                // observer can fail, including a returned location accompanying error.
                if let target = returned as URL? { knownLocations.append(target) }
                try groupedRetentionCheckpoint(.nativeTrashReturned, edit: edit, group: ordinal, cancellation: cancellation)
                if let target = returned as URL? {
                    try edit.recordCleanupReturn(target, group: ordinal)
                    try journal.save(edit)
                }
                guard nativeFailure == nil else { throw nativeFailure! }
                guard let target = returned as URL? else { throw FileOperationFailure.recoveryUncertain }
                try groupedRetentionCheckpoint(.returnedLocationRecorded, edit: edit, group: ordinal, cancellation: cancellation)
                let trashParent = try DirectoryAnchor(target.deletingLastPathComponent(), resolve: false)
                if binding.application != nil { try binding.namespace.liveVolume.validate(in: trashParent) }
                try validateGroupedRetainedArea(edit.snapshot, group: group, at: target, binding: binding,
                    within: trashParent, allowNativeTrashTransition: true, cancellation: segment)
                let after = try verifyNativeTrashResult(target, before: current, cancellation: segment)
                try binding.validate()
                try requireAbsent(group.areaURL.lastPathComponent, in: parent.fd)
                try hooks.beforeSync?(target)
                if binding.application != nil {
                    try trashParent.validate()
                    try syncTree(parent: trashParent.fd, name: target.lastPathComponent, expectedRoot: after.identity, cancellation: segment)
                } else {
                    try syncTree(target, cancellation: segment)
                }
                try syncDirectory(parent); try syncDirectory(trashParent)
                try groupedRetentionCheckpoint(.trashSynced, edit: edit, group: ordinal, cancellation: cancellation)
                try validateGroupedRetainedArea(edit.snapshot, group: group, at: target, binding: binding,
                    within: trashParent, allowNativeTrashTransition: true, cancellation: segment)
                guard after.matches(try verifiedTree(target, cancellation: segment)) else { throw FileOperationFailure.sourceChanged }
                try groupedRetentionCheckpoint(.trashOutcomeWillCommit, edit: edit, group: ordinal, cancellation: cancellation)
                try validateGroupedRetainedArea(edit.snapshot, group: group, at: target, binding: binding,
                    within: trashParent, allowNativeTrashTransition: true, cancellation: segment)
                guard after.matches(try verifiedTree(target, cancellation: segment)) else { throw FileOperationFailure.sourceChanged }
                try binding.validate(); try trashParent.validate()
                try requireAbsent(group.areaURL.lastPathComponent, in: parent.fd)
                try edit.recordCleanupOutcome(after, group: ordinal); try journal.save(edit)
                outcomes.append(FileOperationOutcome(source: group.areaURL, destination: target, status: .succeeded, recoveryURLs: []))
                try groupedRetentionCheckpoint(.trashOutcomeRecorded, edit: edit, group: ordinal, cancellation: cancellation)
                cancellation.progress?.advance(items: 1)
                active = nil
            }
            _ = try groupedRetentionInventory(edit.snapshot, binding: binding, cancellation: cancellation)
            try groupedRetentionCheckpoint(.cleanupTerminalWillCommit, edit: edit, cancellation: cancellation)
            _ = try groupedRetentionInventory(edit.snapshot, binding: binding, cancellation: cancellation)
            try cancellation.check()
            try edit.closeCleanup(); try journal.save(edit)
            try groupedRetentionCheckpoint(.cleanupTerminalCommitted, edit: edit, cancellation: cancellation)
            if outcomes.isEmpty { outcomes.append(FileOperationOutcome(source: nil, destination: nil, status: .succeeded, recoveryURLs: [], role: .job)) }
        } catch {
            // Invalid sessions cannot acquire authority from an uncertain save.
            // The persisted intent/known native return remains for explicit review.
            outcomes.append(FileOperationOutcome(source: active.map { edit.snapshot.groups[$0].areaURL }, destination: nil,
                status: operationStatus(error), recoveryURLs: knownLocations, role: .job))
        }
        return RecoverableOperationResult(result: FileOperationResult(items: outcomes,
            cancellationRequested: cancellation.isCancelled), recordID: edit.id)
    }

    private func groupedRetentionBinding(_ record: GroupedCopyRecord, journal: DirectoryAnchor? = nil) throws -> GroupedRetentionBinding {
        try record.validate()
        if record.head.privateStage != nil {
            guard record.head.privateStage?.location == .application, automaticallyGroupsPrivateCopies,
                  nativeTrashPolicy == .existingVerifiedPaths else { throw FileOperationFailure.unsupported }
        }
        let namespace = try GroupedCopyFilesystemEvidence.recoveryNamespace(record, journalDirectory: directory,
            protecting: protectedLocations)
        guard record.head.privateStage != nil else { return .init(namespace: namespace, application: nil) }
        // Holding a rebinding here avoids mixing a live cleanup intent with legacy
        // persisted digests that still incorporate the original device number.
        guard namespace.liveVolume == record.members[0].manifest.destination.volume else {
            throw FileOperationFailure.copyStorageUnavailable
        }
        let state = try DirectoryAnchor(directory.deletingLastPathComponent(), resolve: false)
        let catalog = if let journal { journal } else { try state.openDescendant(directory, requiringResident: true) }
        let binding = GroupedRetentionBinding(namespace: namespace, application: .init(state: state, journal: catalog))
        try binding.validate()
        try OrdinaryCloudAccess(chosenCloudRoots: []).requireDirectory(namespace.destination)
        return binding
    }

    private func groupedRetentionInventory(_ record: GroupedCopyRecord, binding: GroupedRetentionBinding, liveIntent: UUID? = nil,
        cancellation: OperationCancellation) throws -> [Int: VerifiedTree] {
        try record.validate()
        guard [.completed, .stoppedSettled, .undone, .cleanupReview].contains(record.head.state),
              record.head.reviewIntent == nil else { throw FileOperationFailure.recoveryUncertain }
        try binding.validate()
        let parent = binding.stageParent
        if binding.application != nil {
            let cloud = OrdinaryCloudAccess(chosenCloudRoots: [])
            try cloud.requireDirectory(binding.namespace.destination)
            for group in record.groups where group.areaIdentity != nil {
                switch group.cleanup {
                case .none, .intent:
                    try validateGroupedRetainedArea(record, group: group, at: group.areaURL, binding: binding, within: parent,
                        allowNativeTrashTransition: false, checkContents: false, cancellation: cancellation)
                case .returned, .confirmed: break
                }
            }
        }
        let observed = try inspectGroupedCopy(record, cancellation: cancellation)
        guard observed.liveVolume == binding.namespace.liveVolume else { throw FileOperationFailure.sourceChanged }
        // Keep the adjacent protocol's vacant-tail requirement. An undeclared
        // private member has nothing to clean in the public namespace, even
        // when a later Copy used the same name.
        for member in record.members where member.progress.phase == "notDeclared" {
            try cancellation.check()
            switch observed.members[member.ordinal].publicSlot {
            case .absent: break
            case .occupied where binding.application != nil: break
            default: throw FileOperationFailure.recoveryUncertain
            }
        }
        var result: [Int: VerifiedTree] = [:]
        for group in record.groups {
            try cancellation.check()
            if group.creationClosure == .neverCreated {
                let states = try GroupedCopyRecoveryClassifier.classifyRetainedGroup(record, observed: observed, groupOrdinal: group.ordinal)
                guard states.allSatisfy({ $0.state == .neverStaged }) else { throw FileOperationFailure.recoveryUncertain }
                continue
            }
            switch group.cleanup {
            case .none:
                let states = try GroupedCopyRecoveryClassifier.classifyRetainedGroup(record, observed: observed, groupOrdinal: group.ordinal)
                guard states.allSatisfy({ [.neverStaged, .sealedUnpublished, .confirmedPublication, .confirmedUndone].contains($0.state) }) else { throw FileOperationFailure.recoveryUncertain }
                try validateGroupedRetainedArea(record, group: group, at: group.areaURL, binding: binding, within: parent,
                    allowNativeTrashTransition: false, cancellation: cancellation)
                let tree = try verifiedTree(parent: parent.fd, name: group.areaURL.lastPathComponent, cancellation: cancellation)
                guard let areaIdentity = group.areaIdentity, tree.identity.sameObject(as: areaIdentity) else {
                    throw FileOperationFailure.sourceChanged
                }
                result[group.ordinal] = tree
            case .intent(let intent):
                guard intent.id == liveIntent else { throw FileOperationFailure.recoveryUncertain }
                try validateGroupedRetainedArea(record, group: group, at: group.areaURL, binding: binding, within: parent,
                    allowNativeTrashTransition: false, cancellation: cancellation)
                let before = try verifiedTree(parent: parent.fd, name: group.areaURL.lastPathComponent, cancellation: cancellation)
                guard intent.before.matches(before) else { throw FileOperationFailure.sourceChanged }
                result[group.ordinal] = before
            case .returned:
                throw FileOperationFailure.recoveryUncertain
            case .confirmed(let intent, let target, let after):
                try requireAbsent(group.areaURL.lastPathComponent, in: parent.fd)
                let trashParent = try DirectoryAnchor(target.deletingLastPathComponent(), resolve: false)
                if binding.application != nil { try binding.namespace.liveVolume.validate(in: trashParent) }
                try validateGroupedRetainedArea(record, group: group, at: target, binding: binding, within: trashParent,
                    allowNativeTrashTransition: true, cancellation: cancellation)
                guard intent.before.matchesNativeTrashTransition(after), after.matches(try verifiedTree(target, cancellation: cancellation)) else { throw FileOperationFailure.sourceChanged }
            }
        }
        try binding.validate()
        return result
    }

    /// The group fingerprint does not encode descendant inode identities. Check
    /// each original member-area and sealed payload as well, even after native Trash.
    private func validateGroupedRetainedArea(_ record: GroupedCopyRecord, group: GroupedCopyGroup,
        at root: URL, binding: GroupedRetentionBinding, within parent: DirectoryAnchor, allowNativeTrashTransition: Bool,
        checkContents: Bool = true, cancellation: OperationCancellation) throws {
        guard let identity = group.areaIdentity else { throw FileOperationFailure.recoveryUncertain }
        let privateStage = binding.application != nil
        func openArea(_ url: URL, within holder: DirectoryAnchor) throws -> DirectoryAnchor {
            guard privateStage else { return try DirectoryAnchor(url, resolve: false) }
            let area = try holder.openDescendant(url, requiringResident: true)
            try textRequirePrivateDirectory(area)
            return area
        }
        let area = try openArea(root, within: parent)
        guard area.identity.sameObject(as: identity) else { throw FileOperationFailure.sourceChanged }
        let marker = try NativeRenameEntry.observe(parent: area, name: GroupedCopyGroup.markerName)
        guard marker.nameBytes == Data(GroupedCopyGroup.markerName.utf8), marker.identity.type == S_IFREG,
              marker.identity.size <= 256 else { throw FileOperationFailure.recoveryUncertain }
        let markerBytes = if privateStage {
            try OperationJournal.readPrivateRecord(name: GroupedCopyGroup.markerName, anchor: area, maximumBytes: 256)
        } else { try OperationJournal.read(name: GroupedCopyGroup.markerName, anchor: area) }
        guard markerBytes == group.marker else { throw FileOperationFailure.recoveryUncertain }
        var expected = [Data(GroupedCopyGroup.markerName.utf8)]
        for ordinal in group.members {
            let member = record.members[ordinal]
            guard let declaration = member.progress.declaration else { throw FileOperationFailure.recoveryUncertain }
            if case .neverStaged = member.progress { continue }
            guard member.progress.seal != nil, ["sealed", "published", "undone"].contains(member.progress.phase) else { throw FileOperationFailure.recoveryUncertain }
            expected.append(Data(declaration.areaURL.lastPathComponent.utf8))
        }
        let actual = try GroupedCopyFilesystemEvidence.children(in: area, cancellation: cancellation, limit: group.members.count + 1)
        guard actual.count == expected.count, Set(actual.map { Data($0.utf8) }) == Set(expected) else { throw FileOperationFailure.recoveryUncertain }
        // Validate every expected namespace and inode before the first payload body
        // read. A same-content replacement is not an owned retained object.
        for ordinal in group.members {
            try cancellation.check()
            let member = record.members[ordinal]
            guard let declaration = member.progress.declaration else { throw FileOperationFailure.recoveryUncertain }
            let url = root.appendingPathComponent(declaration.areaURL.lastPathComponent, isDirectory: true)
            if case .neverStaged = member.progress {
                try requireAbsent(url.lastPathComponent, in: area.fd)
                let publicParent = try GroupedCopyFilesystemEvidence.checkedParent(member.manifest.destination)
                if privateStage {
                    _ = try NativeRenameEntry.optional(parent: publicParent, name: member.manifest.destination.name)
                    try publicParent.validate()
                } else { try requireAbsent(member.manifest.destination.name, in: publicParent.fd) }
                continue
            }
            guard let seal = member.progress.seal else { throw FileOperationFailure.recoveryUncertain }
            let privateArea = try openArea(url, within: area)
            guard privateArea.identity.sameObject(as: seal.areaIdentity) else { throw FileOperationFailure.sourceChanged }
            let children = try GroupedCopyFilesystemEvidence.children(in: privateArea, cancellation: cancellation, limit: 1)
            let publicParent = try GroupedCopyFilesystemEvidence.checkedParent(member.manifest.destination)
            if member.progress.phase == "published" {
                guard children.isEmpty else { throw FileOperationFailure.recoveryUncertain }
                let entry = try NativeRenameEntry.observe(parent: publicParent, name: member.manifest.destination.name)
                guard entry.nameBytes == member.manifest.destination.nameBytes,
                      entry.identity.sameObject(as: seal.proof.payload.identity) else { throw FileOperationFailure.sourceChanged }
                try GroupedCopyAdmission.requireResidentRegular(parent: publicParent, name: member.manifest.destination.name, expected: entry.identity)
            } else {
                guard children.count == 1, Data(children[0].utf8) == declaration.payloadName else { throw FileOperationFailure.recoveryUncertain }
                let payload = String(decoding: declaration.payloadName, as: UTF8.self)
                let entry = try NativeRenameEntry.observe(parent: privateArea, name: payload)
                guard entry.nameBytes == declaration.payloadName,
                      entry.identity.sameObject(as: seal.proof.payload.identity) else { throw FileOperationFailure.sourceChanged }
                try GroupedCopyAdmission.requireResidentRegular(parent: privateArea, name: payload, expected: entry.identity)
                if privateStage, case .sealed = member.progress, group.phase == .settled {
                    // The held old stage must still be separate from anything
                    // now at the public name, including a possible hard link.
                    let occupant = try NativeRenameEntry.optional(parent: publicParent, name: member.manifest.destination.name)
                    guard occupant?.identity.sameObject(as: entry.identity) != true else { throw FileOperationFailure.recoveryUncertain }
                } else { try requireAbsent(member.manifest.destination.name, in: publicParent.fd) }
            }
            try privateArea.validate(); try publicParent.validate()
        }
        if !checkContents { try area.validate(); return }
        for ordinal in group.members {
            try cancellation.check()
            let member = record.members[ordinal]
            if case .neverStaged = member.progress { continue }
            guard let declaration = member.progress.declaration, let seal = member.progress.seal else { throw FileOperationFailure.recoveryUncertain }
            let holder: DirectoryAnchor
            let name: String
            if member.progress.phase == "published" {
                holder = try GroupedCopyFilesystemEvidence.checkedParent(member.manifest.destination)
                name = member.manifest.destination.name
            } else {
                holder = try openArea(root.appendingPathComponent(declaration.areaURL.lastPathComponent, isDirectory: true), within: area)
                guard holder.identity.sameObject(as: seal.areaIdentity) else { throw FileOperationFailure.sourceChanged }
                name = String(decoding: declaration.payloadName, as: UTF8.self)
            }
            let entry = try NativeRenameEntry.observe(parent: holder, name: name)
            guard entry.identity.sameObject(as: seal.proof.payload.identity) else { throw FileOperationFailure.sourceChanged }
            let current = try verifiedTree(parent: holder.fd, name: name, cancellation: cancellation)
            let nodes = try snapshotTree(parent: holder.fd, name: name, cancellation: cancellation)
            let matches = allowNativeTrashTransition && member.progress.phase != "published"
                ? seal.proof.payload.matchesNativeTrashTransition(current) : seal.proof.payload.matches(current)
            guard matches, stagingIdentityDigest(nodes) == seal.proof.identityDigest else { throw FileOperationFailure.sourceChanged }
            try holder.validate()
        }
        try area.validate()
    }

    private func groupedRetainedBytes(_ group: GroupedCopyGroup, record: GroupedCopyRecord) throws -> Int64 {
        var bytes: Int64 = 0
        for ordinal in group.members {
            let member = record.members[ordinal]
            guard ["sealed", "undone"].contains(member.progress.phase), let seal = member.progress.seal else { continue }
            let (sum, overflow) = bytes.addingReportingOverflow(seal.proof.payload.identity.size)
            guard !overflow else { throw FileOperationFailure.unsupported }; bytes = sum
        }
        return bytes
    }

    private func groupedRetentionCheckpoint(_ stage: GroupedCopyRetentionCheckpointStage,
        edit: GroupedCopyEditSession, group: Int? = nil, cancellation: OperationCancellation) throws {
        try hooks.groupedRetention.checkpoint?(GroupedCopyRetentionCheckpoint(stage: stage,
            recordID: edit.id, revision: edit.revision, groupOrdinal: group), cancellation)
    }
}
