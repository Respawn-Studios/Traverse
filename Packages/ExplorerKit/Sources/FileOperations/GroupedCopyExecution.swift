import Darwin
import Foundation
import Synchronization

internal enum GroupedCopyCheckpointStage: String, Codable, Sendable, CaseIterable {
    case manifestWillCommit, manifestCommitted
    case groupWillDeclare, groupDeclared, groupCreated
    case memberWillStage, memberStaged, groupWillSeal, groupSealed
    case memberWillPublish, memberPublished, memberSynced
    case groupWillRecordOutcomes, groupOutcomesRecorded
    case terminalWillCommit, terminalCommitted
}
internal struct GroupedCopyCheckpoint: Sendable {
    let stage: GroupedCopyCheckpointStage
    let jobID: UUID
    let recordID: UUID
    let groupOrdinal: Int?
    let memberOrdinal: Int?
}
internal struct GroupedCopyHooks: Sendable {
    var qualification: GroupedCopyQualification? = nil
    /// Throw to simulate failure, call cancellation.cancel() for Stop, or _exit in
    /// a fixture worker. After rename the engine drains the current safe segment.
    var checkpoint: (@Sendable (GroupedCopyCheckpoint, OperationCancellation) throws -> Void)? = nil
    var beforeMemberAreaCreation: (@Sendable (URL) throws -> Void)? = nil
    var beforePayloadCreation: (@Sendable (URL) throws -> Void)? = nil
}

extension RecoverableFileOperations {
    internal func executeGroupedCopy(_ plan: TransferPlan, admission: GroupedCopyAdmission,
                                     resolutions: [UUID: TransferConflictResolution],
                                     cancellation: OperationCancellation) -> RecoverableOperationResult {
        var journal: OperationJournal?
        var edit: GroupedCopyEditSession?
        var acknowledged: GroupedCopyRecord?
        var activeMember: Int?
        var activeGroup: Int?
        var groupCreationAttempted = false
        var stageAttempted = Set<Int>()
        var confirmedPrivateStageRefusal = false
        var conflictedPrivatePublication: Int?
        var publishedThisSession = Set<Int>()
        var failure: Error?
        // Rechecks outside a measured phase must not advance the prior member’s counters.
        let checking = OperationCancellation(parent: cancellation)

        func checkpoint(_ stage: GroupedCopyCheckpointStage, group: Int? = nil, member: Int? = nil) throws {
            guard let edit else { throw FileOperationFailure.recoveryUncertain }
            try hooks.groupedCopy.checkpoint?(GroupedCopyCheckpoint(stage: stage, jobID: plan.jobID,
                recordID: edit.id, groupOrdinal: group, memberOrdinal: member), cancellation)
        }
        func save() throws {
            guard let journal, let edit else { throw FileOperationFailure.recoveryUncertain }
            try journal.save(edit)
            acknowledged = edit.snapshot
        }
        func close() throws {
            guard let edit else { throw FileOperationFailure.recoveryUncertain }
            try checkpoint(.terminalWillCommit)
            try edit.close(); try save()
            try checkpoint(.terminalCommitted)
        }
        do {
            let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
            for entry in plan.entries {
                try protection.requireEntry(entry.source); try protection.requireEntry(entry.destination)
            }
            let application = admission.qualification.application
            guard !plan.isMove, plan.continuation == nil, resolutions.isEmpty,
                  admission.members.count == plan.entries.count,
                  admission.itemIDs == plan.entries.map(\.id),
                  hooks.groupedCopy.qualification != nil || admission.qualification.production != nil
                    || (application != nil && automaticallyGroupsPrivateCopies) else { throw FileOperationFailure.invalidRequest }
            try cancellation.check()
            // Refuse changed slots before opening the writer. The full source
            // check runs with that writer held, before any group is declared.
            try admission.revalidate(journal: directory, cloudAccess: plan.cloudAccess, cancellation: cancellation,
                verifyingContents: false)
            hooks.afterAdmission?()
            try cancellation.check()
            for entry in plan.entries {
                try protection.requireEntry(entry.source); try protection.requireEntry(entry.destination)
            }
            // Only the explicit fixture route may upgrade its catalog here.
            let store = try OperationJournal(directory, hooks: hooks.journalHooks, cancellation: cancellation,
                existingGroupedSession: admission.qualification.production, existingPrivateGroupedHistory: application?.history)
            journal = store
            try protection.historyOpened(store.anchor)
            if admission.qualification.production == nil && application == nil { try store.upgradeForGroupedCopy() }
            var checkedSourceComparisons: [Int: CopyComparison] = [:]
            let recordComparison: ((Int, CopyComparison) -> Void)? = application == nil ? nil : {
                checkedSourceComparisons[$0] = $1
            }
            try admission.revalidate(journal: directory, cloudAccess: plan.cloudAccess, cancellation: checking,
                verifyingContents: true, recordingComparison: recordComparison)
            let destination = try GroupedCopyFilesystemEvidence.checkedParent(admission.members[0].destination)
            let storage: PrivateTransferStorage?
            if let application {
                guard let privateStage = PrivateTransferStorage.prepare(for: destination, journal: store, cloud: plan.cloudAccess,
                    expectedRoot: application.stage) else { throw FileOperationFailure.copyStorageUnavailable }
                storage = privateStage
            } else if prefersPrivateTransferStorage && admission.qualification.production == nil {
                if destination.device == store.anchor.device {
                    storage = PrivateTransferStorage.prepare(for: destination, journal: store, cloud: plan.cloudAccess)
                } else {
                    storage = try ExternalCopyStorage.prepare(for: destination, journal: store, cloud: plan.cloudAccess)
                }
            } else { storage = nil }
            let groupParent = storage?.root ?? destination
            let usesApplicationPrivateStage = storage != nil && storage?.externalRegistration == nil
            func checkGroupParent() throws {
                guard let storage else {
                    try plan.cloudAccess.requireDirectory(groupParent)
                    return
                }
                if let registration = storage.externalRegistration {
                    try plan.cloudAccess.requireDirectory(groupParent)
                    try registration.requireRoot(groupParent, cloud: nil)
                    try storage.validateRoot()
                } else {
                    try storage.requireReusable(for: destination, journal: store, cloud: plan.cloudAccess)
                }
            }
            let session = try store.beginGroupedEdit(members: admission.members,
                groupSize: admission.qualification.groupSize, metadataPolicy: plan.metadataPolicy,
                privateStage: storage.map {
                    .init(url: $0.root.url, identity: $0.root.identity, location: $0.externalRegistration == nil ? .application : nil)
                })
            edit = session
            try checkpoint(.manifestWillCommit); try save(); try checkpoint(.manifestCommitted)
            for start in stride(from: 0, to: admission.members.count, by: admission.qualification.groupSize) {
                try autoreleasepool(invoking: {
                    activeGroup = start / admission.qualification.groupSize
                    let groupOrdinal = activeGroup!
                    groupCreationAttempted = false
                    activeMember = nil
                    try cancellation.check()
                    try checkpoint(.groupWillDeclare, group: groupOrdinal)
                    try cancellation.check()
                    let groupURL = groupParent.url.appendingPathComponent(".mac-explorer-group-" + session.id.uuidString + "-" + String(groupOrdinal), isDirectory: true)
                    let ordinals = Array(start..<min(start + admission.qualification.groupSize, admission.members.count))
                    let memberURLs = ordinals.map { groupURL.appendingPathComponent("member-" + String($0), isDirectory: true) }
                    try checkGroupParent()
                    try requireAbsent(groupURL.lastPathComponent, in: groupParent.fd)
                    try session.declareGroup(areaURL: groupURL, memberAreaURLs: memberURLs)
                    try save(); try checkpoint(.groupDeclared, group: groupOrdinal)
                    try cancellation.check(); try destination.validate()
                    try plan.cloudAccess.requireDirectory(destination)
                    try checkGroupParent()
                    if storage == nil { try protection.requireEntry(parent: groupParent, name: groupURL.lastPathComponent) }
                    groupCreationAttempted = true
                    guard mkdirat(groupParent.fd, groupURL.lastPathComponent, 0o700) == 0 else { throw posixFailure() }
                    let group = try groupParent.openDescendant(groupURL, requiringResident: true)
                    try session.recordGroupIdentity(group.identity, at: groupOrdinal)
                    try OperationJournal.writeExclusive(session.snapshot.groups[groupOrdinal].marker,
                        name: GroupedCopyGroup.markerName, anchor: group)
                    try hooks.beforeSync?(groupURL); try syncDirectory(group); try syncDirectory(groupParent)
                    try checkpoint(.groupCreated, group: groupOrdinal)
                    let allowed = Set(memberURLs.map { Data($0.lastPathComponent.utf8) } + [Data(GroupedCopyGroup.markerName.utf8)])
                    func checkGroupChildren(_ checking: OperationCancellation) throws {
                        try validateGroupedArea(group, recorded: session.snapshot.groups[groupOrdinal], allowed: allowed,
                            usingBulkInventory: usesApplicationPrivateStage, cancellation: checking)
                    }
                    for ordinal in ordinals {
                        activeMember = ordinal
                        try cancellation.check()
                        try checkpoint(.memberWillStage, group: groupOrdinal, member: ordinal)
                        try cancellation.check()
                        let member = admission.members[ordinal]
                        let source = try GroupedCopyFilesystemEvidence.checkedParent(member.source)
                        let ordinarySource = OrdinaryCloudSource(root: member.source.url, access: plan.cloudAccess)
                        try plan.cloudAccess.requireItem(in: source, name: member.source.name, matching: member.sourceTree.identity)
                        try GroupedCopyAdmission.requireResidentRegular(parent: source, name: member.source.name, expected: member.sourceTree.identity)
                        let sourceComparison: CopyComparison
                        if let checked = checkedSourceComparisons.removeValue(forKey: ordinal) {
                            sourceComparison = checked
                        } else {
                            sourceComparison = CopyComparison()
                            guard member.sourceTree.matches(try verifiedTree(parent: source.fd, name: member.source.name, cancellation: checking,
                                copyComparison: usesApplicationPrivateStage ? sourceComparison : nil, ordinarySource: ordinarySource))
                            else { throw FileOperationFailure.sourceChanged }
                        }
                        try checkGroupParent()
                        try checkGroupChildren(cancellation)
                        let publicParent = try GroupedCopyFilesystemEvidence.checkedParent(member.destination)
                        try plan.cloudAccess.requireDirectory(publicParent)
                        try protection.requireEntry(parent: source, name: member.source.name)
                        try protection.requireEntry(parent: publicParent, name: member.destination.name)
                        try requireAbsent(member.destination.name, in: publicParent.fd)
                        let areaURL = memberURLs[ordinal - start]
                        func recheckPrivateStageRefusal() throws {
                            try checkGroupParent()
                            try checkGroupChildren(.init())
                            try plan.cloudAccess.requireDirectory(publicParent)
                            try requireAbsent(member.destination.name, in: publicParent.fd)
                        }
                        func isPrivateStageCapacityRefusal(_ error: Error) -> Bool {
                            usesApplicationPrivateStage
                                && [.failed(.outOfSpace), .failed(.quotaExceeded)].contains(operationStatus(error))
                        }
                        stageAttempted.insert(ordinal)
                        do {
                            try hooks.groupedCopy.beforeMemberAreaCreation?(areaURL)
                            guard mkdirat(group.fd, areaURL.lastPathComponent, 0o700) == 0 else { throw posixFailure() }
                        } catch {
                            if isPrivateStageCapacityRefusal(error) {
                                do {
                                    try recheckPrivateStageRefusal()
                                    try requireAbsent(areaURL.lastPathComponent, in: group.fd)
                                    stageAttempted.remove(ordinal)
                                    confirmedPrivateStageRefusal = true
                                } catch { /* An unknown slot stays available for review. */ }
                            }
                            throw error
                        }
                        let area = try group.openDescendant(areaURL, requiringResident: true)
                        let receipts = StagingCopyReceipts(), security = NativeCopyReceipts()
                        let discardIncomplete: ((Int32, EntrySnapshot) throws -> Void)?
                        if usesApplicationPrivateStage {
                            discardIncomplete = { descriptor, created in
                                try recheckPrivateStageRefusal()
                                try plan.cloudAccess.requireDirectory(area)
                                try self.discardIncompleteGroupedStage(area, in: group, descriptor: descriptor, created: created)
                                try recheckPrivateStageRefusal()
                                stageAttempted.remove(ordinal)
                                confirmedPrivateStageRefusal = true
                            }
                        } else { discardIncomplete = nil }
                        cancellation.progress?.begin(.copying, source: member.source.url, destination: member.destination.url,
                            index: ordinal + 1, count: admission.members.count, bytes: member.sourceTree.identity.size, items: 1)
                        do {
                            try hooks.groupedCopy.beforePayloadCreation?(areaURL.appendingPathComponent("payload"))
                            try copyVerifiedNode(sourceParent: source.fd, sourceName: member.source.name, destinationParent: area.fd,
                                destinationName: "payload", originalDevice: member.sourceTree.identity.device, cancellation: cancellation,
                                faults: hooks.copyFaults, completed: { try receipts.completed($0, $1) },
                                securityReceipt: { try security.append($0) }, ordinarySource: ordinarySource,
                                discardIncompleteRoot: discardIncomplete, matchingRoot: member.sourceTree.identity)
                        } catch {
                            if stageAttempted.contains(ordinal), isPrivateStageCapacityRefusal(error) {
                                do {
                                    try recheckPrivateStageRefusal()
                                    try plan.cloudAccess.requireDirectory(area)
                                    try self.retireEmptyPrivateGroupedStage(area, in: group)
                                    try recheckPrivateStageRefusal()
                                    stageAttempted.remove(ordinal)
                                    confirmedPrivateStageRefusal = true
                                } catch { /* Preserve unknown contents or bindings for cold inspection. */ }
                            }
                            throw error
                        }
                        // Compare the private stage against the previously checked source bytes.
                        // The publication step still rereads the full source independently.
                        func comparePayload(expecting identity: EntrySnapshot? = nil) throws -> VerifiedTree {
                            let comparison = CopyComparison()
                            let payload = try verifiedTree(parent: area.fd, name: "payload", cancellation: cancellation,
                                copyComparison: comparison, expectedIdentities: identity.map { ["": $0] })
                            try security.validate(source: sourceComparison, destination: comparison, policy: plan.metadataPolicy)
                            return payload
                        }
                        let preSyncPayload: VerifiedTree?
                        let stageRoot: EntrySnapshot
                        if usesApplicationPrivateStage {
                            preSyncPayload = nil
                            stageRoot = try receipts.completedRegularRoot()
                        } else {
                            cancellation.progress?.begin(.verifying, source: member.source.url, destination: member.destination.url,
                                index: ordinal + 1, count: admission.members.count,
                                bytes: member.sourceTree.identity.size * 2, items: 2)
                            guard member.sourceTree.matches(try verifiedTree(parent: source.fd, name: member.source.name,
                                cancellation: cancellation, copyComparison: sourceComparison, ordinarySource: ordinarySource))
                            else { throw FileOperationFailure.sourceChanged }
                            let compared = try comparePayload()
                            preSyncPayload = compared
                            stageRoot = compared.identity
                        }
                        let payloadURL = areaURL.appendingPathComponent("payload")
                        cancellation.progress?.begin(.syncing, source: member.source.url, destination: member.destination.url,
                            index: ordinal + 1, count: admission.members.count, items: 1)
                        try hooks.beforeSync?(payloadURL)
                        try area.validate()
                        try syncTree(parent: area.fd, name: "payload", expectedRoot: stageRoot, cancellation: cancellation)
                        try syncDirectory(area); try syncDirectory(group); try syncDirectory(groupParent)
                        try hooks.beforeStagingProof?(session.id)
                        cancellation.progress?.begin(.verifying, source: member.source.url, destination: member.destination.url,
                            index: ordinal + 1, count: admission.members.count, bytes: stageRoot.size, items: 1)
                        let proof: JournalStagingProof
                        if let preSyncPayload {
                            proof = try receipts.proof(parent: area.fd, payload: preSyncPayload, stepCount: 0, cancellation: cancellation)
                            guard preSyncPayload.matches(try verifiedTree(parent: area.fd, name: "payload", cancellation: cancellation))
                            else { throw FileOperationFailure.sourceChanged }
                        } else {
                            let synced = try comparePayload(expecting: stageRoot)
                            proof = try receipts.proof(forSyncedRegularFile: synced, stepCount: 0, persistentVolume: nil)
                        }
                        guard try NativeRenameEntry.observe(parent: source, name: member.source.name).nameBytes == member.source.nameBytes
                        else { throw FileOperationFailure.sourceChanged }
                        try source.validate(); try area.validate(); try checkGroupChildren(cancellation)
                        try session.recordSeal(GroupedCopySeal(version: 1, metadataPolicy: plan.metadataPolicy,
                            receiptVersion: 1, areaIdentity: area.identity, proof: proof), member: ordinal)
                        try checkpoint(.memberStaged, group: groupOrdinal, member: ordinal)
                    }
                    activeMember = nil
                    try checkpoint(.groupWillSeal, group: groupOrdinal)
                    try session.sealGroup(groupOrdinal); try save()
                    try hooks.afterStagingProof?()
                    try checkpoint(.groupSealed, group: groupOrdinal)
                    for ordinal in ordinals {
                        activeMember = ordinal
                        try cancellation.check()
                        try checkpoint(.memberWillPublish, group: groupOrdinal, member: ordinal)
                        try cancellation.check()
                        guard case .sealed(let declaration, let seal) = session.snapshot.members[ordinal].progress else { throw FileOperationFailure.recoveryUncertain }
                        let member = admission.members[ordinal]
                        let source = try GroupedCopyFilesystemEvidence.checkedParent(member.source)
                        let target = try GroupedCopyFilesystemEvidence.checkedParent(member.destination)
                        let area = try DirectoryAnchor(declaration.areaURL, resolve: false)
                        guard area.identity.sameObject(as: seal.areaIdentity) else { throw FileOperationFailure.destinationChanged }
                        try checkGroupChildren(cancellation)
                        hooks.beforeCommit?(); hooks.beforeRename?()
                        try hooks.beforeExclusiveRename?(declaration.areaURL.appendingPathComponent("payload"), member.destination.url)
                        try cancellation.check()
                        cancellation.progress?.begin(.verifying, source: member.source.url, destination: member.destination.url,
                            index: ordinal + 1, count: admission.members.count)
                        try GroupedCopyAdmission.requireResidentRegular(parent: source, name: member.source.name, expected: member.sourceTree.identity)
                        let sourceFD = source.fd, stageFD = area.fd
                        let sourceName = member.source.name
                        let ordinarySource = OrdinaryCloudSource(root: member.source.url, access: plan.cloudAccess)
                        let readSource: @Sendable () throws -> VerifiedTree = {
                            try verifiedTree(parent: sourceFD, name: sourceName, cancellation: cancellation, ordinarySource: ordinarySource)
                        }
                        let readStage: @Sendable () throws -> VerifiedTree = {
                            try verifiedTree(parent: stageFD, name: "payload", cancellation: cancellation)
                        }
                        let pairedSnapshots: (source: EntrySnapshot, stage: EntrySnapshot)?
                        if usesApplicationPrivateStage, ((8 << 20)...(128 << 20)).contains(member.sourceTree.identity.size),
                           member.sourceTree.identity.device == seal.proof.payload.identity.device,
                           ProcessInfo.processInfo.activeProcessorCount >= 4 {
                            let (original, staged) = try Self.verifyGroupedPublicationPair(readSource, readStage, cancellation: cancellation)
                            guard member.sourceTree.matches(original), seal.proof.payload.matches(staged),
                                  try NativeRenameEntry.observe(parent: source, name: sourceName).nameBytes == member.source.nameBytes
                            else { throw FileOperationFailure.sourceChanged }
                            pairedSnapshots = (original.identity, staged.identity)
                        } else {
                            guard member.sourceTree.matches(try readSource()),
                                  try NativeRenameEntry.observe(parent: source, name: sourceName).nameBytes == member.source.nameBytes,
                                  seal.proof.payload.matches(try readStage()) else { throw FileOperationFailure.sourceChanged }
                            pairedSnapshots = nil
                        }
                        guard try GroupedCopyFilesystemEvidence.children(in: area, cancellation: cancellation, limit: 2) == ["payload"]
                        else { throw FileOperationFailure.sourceChanged }
                        let pinned = try pinEntry(parent: area.fd, name: "payload", matching: seal.proof.payload.identity)
                        defer { Darwin.close(pinned) }
                        try source.validate(); try area.validate(); try target.validate()
                        try plan.cloudAccess.requireItem(in: source, name: member.source.name, matching: member.sourceTree.identity)
                        try plan.cloudAccess.requireDirectory(target)
                        let segment = cancellation.segment()
                        do {
                            try requireAbsent(member.destination.name, in: target.fd)
                            try protection.requireEntry(parent: source, name: member.source.name)
                            try protection.requireEntry(parent: target, name: member.destination.name)
                            try checkGroupParent()
                            if usesApplicationPrivateStage {
                                try requireLiteralGroupedChild(group, in: groupParent)
                                try requireLiteralGroupedChild(area, in: group)
                            }
                            try segment.beginMutation()
                            cancellation.progress?.begin(.publishing, source: member.source.url, destination: member.destination.url,
                                index: ordinal + 1, count: admission.members.count)
                            if let pairedSnapshots {
                                guard try EntrySnapshot(parent: sourceFD, name: sourceName) == pairedSnapshots.source,
                                      try EntrySnapshot(parent: stageFD, name: "payload") == pairedSnapshots.stage,
                                      try EntrySnapshot(fd: pinned) == pairedSnapshots.stage
                                else { throw FileOperationFailure.sourceChanged }
                            }
                            try exclusiveRename(from: area.fd, name: "payload", to: target.fd, name: member.destination.name)
                        } catch FileOperationFailure.conflict {
                            if usesApplicationPrivateStage { conflictedPrivatePublication = ordinal }
                            throw FileOperationFailure.conflict
                        }
                        publishedThisSession.insert(ordinal)
                        hooks.afterRename?()
                        try checkpoint(.memberPublished, group: groupOrdinal, member: ordinal)
                        // Stop after rename cannot interrupt synchronization/verification.
                        let draining = segment.draining()
                        cancellation.progress?.begin(.syncing, source: member.source.url, destination: member.destination.url,
                            index: ordinal + 1, count: admission.members.count)
                        try hooks.beforeSync?(member.destination.url)
                        try syncDirectory(area); try syncDirectory(target)
                        try checkGroupParent()
                        try area.validate(); try target.validate(); try checkGroupChildren(draining)
                        cancellation.progress?.begin(.verifying, source: member.source.url, destination: member.destination.url,
                            index: ordinal + 1, count: admission.members.count, bytes: seal.proof.payload.identity.size, items: 1)
                        let outcome = try verifiedTree(parent: target.fd, name: member.destination.name, cancellation: draining,
                            ordinarySource: .init(root: member.destination.url, access: plan.cloudAccess))
                        guard seal.proof.payload.matches(outcome), try EntrySnapshot(fd: pinned).sameObject(as: outcome.identity),
                              try NativeRenameEntry.observe(parent: target, name: member.destination.name).nameBytes == member.destination.nameBytes else { throw FileOperationFailure.recoveryUncertain }
                        try requireAbsent("payload", in: area.fd)
                        try session.recordPublication(outcome, member: ordinal)
                        try checkpoint(.memberSynced, group: groupOrdinal, member: ordinal)
                    }
                    activeMember = nil
                    try checkpoint(.groupWillRecordOutcomes, group: groupOrdinal)
                    try session.settleGroup(groupOrdinal); try save()
                    try checkpoint(.groupOutcomesRecorded, group: groupOrdinal)
                    activeGroup = nil
                })
            }
            try close()
        } catch {
            failure = error
            // No cold reopen grants forward capability. A failed/uncertain save
            // invalidates this session; leave its last durable evidence untouched.
            if let edit, edit.valid, let journal {
                do {
                    if let ordinal = activeGroup, edit.snapshot.groups.indices.contains(ordinal) {
                        let group = edit.snapshot.groups[ordinal]
                        for member in group.members where edit.snapshot.members[member].progress.phase == "declared" && !stageAttempted.contains(member) {
                            try edit.recordNeverStaged(member: member)
                        }
                        if !groupCreationAttempted, group.areaIdentity == nil {
                            try edit.recordGroupNeverCreated(ordinal)
                        } else if edit.snapshot.groups[ordinal].areaIdentity != nil,
                                  edit.snapshot.groups[ordinal].members.allSatisfy({ ["sealed", "neverStaged", "published"].contains(edit.snapshot.members[$0].progress.phase) }) {
                            if edit.snapshot.groups[ordinal].phase == .declared { try edit.sealGroup(ordinal) }
                            if edit.snapshot.groups[ordinal].phase == .sealed { try edit.settleGroup(ordinal) }
                        }
                    }
                    let mayClose: Bool
                    if edit.snapshot.groups.allSatisfy({ $0.phase == .settled }) {
                        switch operationStatus(error) {
                        case .cancelled: mayClose = !confirmedPrivateStageRefusal || self.canSettleGroupedFailure(edit.snapshot)
                        case .failed(.outOfSpace), .failed(.quotaExceeded):
                            mayClose = confirmedPrivateStageRefusal && self.canSettleGroupedFailure(edit.snapshot)
                        case .failed(.conflict):
                            mayClose = conflictedPrivatePublication.map {
                                self.canSettleGroupedFailure(edit.snapshot, unpublished: $0)
                            } ?? false
                        default: mayClose = false
                        }
                    } else { mayClose = false }
                    if mayClose {
                        try edit.close()
                    } else { try edit.markNeedsReview() }
                    try journal.save(edit); acknowledged = edit.snapshot
                } catch { /* Preserve the original failure and require cold inspection. */ }
            }
        }
        let initialFailure: FileOperationStatus? = edit?.firstManifestConfirmedAbsent == true ? failure.map(operationStatus) : nil
        let journalWriteRefused: Bool = switch initialFailure {
        case .failed(.ioFailure)?, .failed(.outOfSpace)?, .failed(.quotaExceeded)?, .failed(.accessDenied)?, .failed(.unavailable)?: true
        default: false
        }
        let settledBeforeManifest = journalWriteRefused || initialFailure == .cancelled
        let settled: Bool
        if settledBeforeManifest {
            settled = true
        } else if edit?.valid == true, let state = acknowledged?.head.state {
            settled = state == .completed || state == .stoppedSettled
        } else if edit == nil, let failure {
            settled = switch operationStatus(failure) {
            case .cancelled: true
            case .failed(let refusal): refusal.isTransferInputRefusal
            default: false
            }
        } else { settled = false }
        var items: [FileOperationOutcome] = []
        let locations = settled ? [] : edit?.snapshot.groups.map(\.areaURL) ?? []
        for (ordinal, entry) in plan.entries.enumerated() {
            let confirmed = acknowledged?.members[ordinal].progress.publication != nil
            let status: FileOperationStatus
            if confirmed { status = .succeeded }
            else if publishedThisSession.contains(ordinal) { status = .failed(.recoveryUncertain) }
            else if ordinal == activeMember, let failure { status = operationStatus(failure) }
            else { status = .notStarted }
            items.append(FileOperationOutcome(source: entry.source, destination: entry.destination, status: status,
                recoveryURLs: status == .succeeded ? [] : locations, itemID: entry.id, rootID: entry.id, rootSource: entry.source))
        }
        if let failure, !items.contains(where: { if case .failed = $0.status { return true }; return $0.status == .cancelled }) {
            items.append(FileOperationOutcome(source: nil, destination: nil, status: operationStatus(failure), recoveryURLs: locations, role: .job))
        }
        let continuation = edit?.valid == true ? acknowledged.flatMap {
            groupedContinuation(plan: plan, admission: admission, record: $0)
        } : nil
        var result = RecoverableOperationResult(result: FileOperationResult(items: items, cancellationRequested: cancellation.isCancelled),
            recordID: settledBeforeManifest ? nil : edit?.id, continuation: continuation, transferIsSettled: settled)
        result.initialJournalWriteRefused = journalWriteRefused
        return result
    }

    // The serial publisher owns both directory descriptors until these readers have drained.
    // Each lane establishes its own thread policy and returns an observation only.
    private static func verifyGroupedPublicationPair(_ readSource: @escaping @Sendable () throws -> VerifiedTree,
        _ readStage: @escaping @Sendable () throws -> VerifiedTree,
        cancellation: OperationCancellation) throws -> (VerifiedTree, VerifiedTree) {
        let readers = [readSource, readStage]
        let results = Mutex(Array<Result<VerifiedTree, any Error>?>(repeating: nil, count: readers.count))
        DispatchQueue.concurrentPerform(iterations: readers.count) { lane in
            let result = Result {
                try autoreleasepool {
                    try FileOperationDiagnostics.withScope(cancellation.progress) {
                        try withoutMaterialization {
                            try cancellation.check()
                            return try readers[lane]()
                        }
                    }
                }
            }
            results.withLock { $0[lane] = result }
        }
        return try results.withLock { observed in
            guard let original = observed[0], let staged = observed[1] else { throw FileOperationFailure.recoveryUncertain }
            return (try original.get(), try staged.get())
        }
    }

    private func discardIncompleteGroupedStage(_ area: DirectoryAnchor, in group: DirectoryAnchor,
                                               descriptor: Int32, created: EntrySnapshot) throws {
        try textRequirePrivateDirectory(group)
        try textRequirePrivateDirectory(area)
        try PrivateTransferStorage.discardHeldIncompleteFile(in: area, descriptor: descriptor, created: created, keeping: [])
        try retireEmptyPrivateGroupedStage(area, in: group)
    }

    private func retireEmptyPrivateGroupedStage(_ area: DirectoryAnchor, in group: DirectoryAnchor) throws {
        try textRequirePrivateDirectory(group)
        try textRequirePrivateDirectory(area)
        guard try OperationJournal.privateDirectoryEntries(in: area, limit: 1).isEmpty else {
            throw FileOperationFailure.recoveryUncertain
        }
        let name = area.url.lastPathComponent
        try group.validate(); try area.validate()
        let discarded = "incomplete-" + UUID().uuidString
        try exclusiveRename(from: group.fd, name: name, to: group.fd, name: discarded)
        let removed = try group.openDescendant(group.url.appendingPathComponent(discarded, isDirectory: true), requiringResident: true)
        guard removed.identity.sameObject(as: area.identity),
              try OperationJournal.privateDirectoryEntries(in: removed, limit: 1).isEmpty else {
            throw FileOperationFailure.recoveryUncertain
        }
        try removed.validate()
        let cleanup = TransientPOSIXRetry.retryTransient(maxAttempts: 5, retryableErrors: [EINTR, EBUSY, EAGAIN]) {
            unlinkat(group.fd, discarded, AT_REMOVEDIR)
        }
        guard cleanup.succeeded else { throw posixFailure(cleanup.lastErrno) }
        try syncDirectory(group)
        try group.validate()
        try requireAbsent(name, in: group.fd); try requireAbsent(discarded, in: group.fd)
    }

    private func canSettleGroupedFailure(_ record: GroupedCopyRecord, unpublished: Int? = nil) -> Bool {
        do {
            let observed = try inspectGroupedCopy(record, cancellation: .init())
            let report = try GroupedCopyRecoveryClassifier.classify(record, observed: observed)
            guard report.fullyAccounted else { return false }
            return unpublished.map { report.members[$0].state == .sealedUnpublished } ?? true
        } catch { return false }
    }

    private func validateGroupedArea(_ anchor: DirectoryAnchor, recorded: GroupedCopyGroup, allowed: Set<Data>,
                                     usingBulkInventory: Bool, cancellation: OperationCancellation) throws {
        guard let identity = recorded.areaIdentity, anchor.identity.sameObject(as: identity) else { throw FileOperationFailure.recoveryUncertain }
        try anchor.validate()
        let marker = try NativeRenameEntry.observe(parent: anchor, name: GroupedCopyGroup.markerName)
        guard marker.nameBytes == Data(GroupedCopyGroup.markerName.utf8), marker.identity.size <= 256,
              try OperationJournal.readPrivateRecord(name: GroupedCopyGroup.markerName, anchor: anchor, maximumBytes: 256) == recorded.marker
        else { throw FileOperationFailure.recoveryUncertain }
        if usingBulkInventory, try GroupedCopyFilesystemEvidence.validatePrivateGroupChildren(in: anchor, allowed: allowed,
            marker: marker, cancellation: cancellation) { return }
        for name in try GroupedCopyFilesystemEvidence.children(in: anchor, cancellation: cancellation, limit: allowed.count + 1) {
            let entry = try NativeRenameEntry.observe(parent: anchor, name: name)
            guard allowed.contains(entry.nameBytes), entry.nameBytes == Data(name.utf8),
                  name == GroupedCopyGroup.markerName || entry.identity.type == S_IFDIR else { throw FileOperationFailure.recoveryUncertain }
        }
    }

    private func requireLiteralGroupedChild(_ child: DirectoryAnchor, in parent: DirectoryAnchor) throws {
        let name = child.url.lastPathComponent
        let entry = try NativeRenameEntry.observe(parent: parent, name: name)
        guard entry.nameBytes.elementsEqual(name.utf8), entry.identity.sameObject(as: child.identity)
        else { throw FileOperationFailure.recoveryUncertain }
    }
}
