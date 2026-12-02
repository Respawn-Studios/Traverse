import Darwin
import Foundation

extension RecoverableFileOperations {
    func canVerifyPublishedOutput(_ record: JournalRecord) -> Bool {
        guard archiveFixtureRoot == nil, ["mutating", "needsReview"].contains(record.state),
              record.areas.count == 1,
              record.steps.count == 1, record.steps[0].after == nil, !record.steps[0].undone else { return false }
        if record.version == 3 { return privateV3OutputStorage(in: record) != nil }
        guard record.areas[0].privateProductionRoot != nil else { return false }
        switch record.version {
        case 14: return receivedDownloadPublicQuarantinePolicy == .sourceQualification
        case 15: return zipOneFilePublicExtractionPolicy == .sourceQualification
        case 17: return tarOneFilePublicExtractionPolicy == .sourceQualification
        case 16:
            switch record.producedTreeV16 {
            case .receivedFolder: return receivedFolderPublicQuarantinePolicy == .sourceQualification
            case .zipExtraction: return zipTreePublicExtractionPolicy == .sourceQualification
            case .tarExtraction: return tarTreePublicExtractionPolicy == .sourceQualification
            case nil: return false
            }
        default: return false
        }
    }

    func canFinishStagedOutput(_ record: JournalRecord) -> Bool {
        record.failureStage != JournalRecord.singlePrivateCopyStage
            && !JournalRecord.isAuthoredArchiveCreation(record.operation) && canVerifyPublishedOutput(record)
    }

    private func privateV3OutputStorage(in record: JournalRecord) -> (area: JournalArea, root: URL)? {
        // A transfer's last rename usually says nothing about work still to
        // come. Only the one-file Copy recorded by its forward writer is eligible.
        let checkedCopy = record.failureStage == JournalRecord.singlePrivateCopyStage && record.operation == "Copy"
        let authoredArchive = JournalRecord.isAuthoredArchiveCreation(record.operation)
        guard record.version == 3, JournalRecord.isLocalCreation(record.operation) || authoredArchive || checkedCopy,
              record.trashIntents.isEmpty, record.areas.count == 1, let area = record.areas.first,
              area.privateProductionRoot == nil,
              record.steps.count == 1, let step = record.steps.first,
              recoveryAreaID(for: area.url.lastPathComponent) != nil,
              step.sourceParent.sameObject(as: area.identity),
              OperationJournal.sameURLRepresentation(step.source,
                  area.url.appendingPathComponent("payload", isDirectory: step.before.identity.isDirectory))
        else { return nil }
        let root: URL
        if checkedCopy && ExternalCopyStorage.contains(area.url) {
            root = area.url.deletingLastPathComponent()
        } else if let applicationRoot = PrivateTransferStorage.applicationRoot(for: area, journalDirectory: directory,
            protecting: protectedLocations) {
            root = applicationRoot
        } else { return nil }
        let item = step.before.identity
        if checkedCopy {
            guard let proof = area.stagingProof, proof.version == 2, proof.nodeCount == 1, proof.stepCount == 0,
                  proof.payload.matches(step.before), item.type == S_IFREG, item.size >= 0,
                  let volume = record.persistentVolumes?.binding(for: item.device), volume.uuid == proof.volumeUUID
            else { return nil }
            return (area, root)
        }
        guard area.stagingProof == nil else { return nil }
        switch record.operation {
        case "New Folder":
            guard item.isDirectory else { return nil }
        case ReceivedItemOrigin.diskImageCreation.fileHistoryTitle:
            // The raw image is capped at 1 GiB. Allow the bounded authored
            // read-only DMG map and footer beyond the guest's end.
            let maximumBytes = Int64(BlankDiskImageOptions.Size.maximumMiB + 1) << 20
            guard item.type == S_IFREG, item.mode & 0o7777 == 0o600, (1...maximumBytes).contains(item.size) else { return nil }
        default:
            // ZIP can exceed its 1 GiB input bound by its headers and codec overhead.
            let maximumBytes: Int64 = authoredArchive ? 1_088 << 20 : Int64(TextDocumentValue.maximumBytes)
            guard item.type == S_IFREG, (0...maximumBytes).contains(item.size) else { return nil }
        }
        return (area, root)
    }

    func validatePublishedOutputStorage(_ record: JournalRecord) throws {
        if record.version == 3 {
            guard let (area, root) = privateV3OutputStorage(in: record) else {
                throw FileOperationFailure.recoveryUncertain
            }
            if ExternalCopyStorage.contains(area.url) {
                try ExternalCopyStorage.validateRecordedAreas(record, journalDirectory: directory)
            } else { try PrivateTransferStorage.validateRecordedV3Area(area, root: root, record: record) }
        } else {
            try PrivateTransferStorage.validateRecordedProductionArea(record, journalDirectory: directory,
                protecting: protectedLocations)
        }
    }

    /// A review can acknowledge an existing output after full verification.
    /// The only write here advances the operation journal.
    public func verifyPublishedRecoveryOutput(_ request: OperationRecoveryLocationRequest, excluding chosenCloudRoots: [URL]) async throws {
        try await resolveRecoveryOutput(request, finishingStagedOutput: false, excluding: chosenCloudRoots)
    }

    /// Completes one recorded publication of an already verified private stage.
    /// The original vacant name and exact staged object are required.
    public func finishStagedRecoveryOutput(_ request: OperationRecoveryLocationRequest, excluding chosenCloudRoots: [URL]) async throws {
        try await resolveRecoveryOutput(request, finishingStagedOutput: true, excluding: chosenCloudRoots)
    }

    private func resolveRecoveryOutput(_ request: OperationRecoveryLocationRequest, finishingStagedOutput: Bool,
                                       excluding chosenCloudRoots: [URL]) async throws {
        try await worker(preventingMaterialization: true) { cancellation in
            let observedHistory = try SelectionGroupHistoryIdentity(self.directory)
            let history = try OperationJournal(self.directory, hooks: self.hooks.journalHooks, cancellation: cancellation,
                existingHistory: observedHistory)
            guard let edit = try history.openEdit(request.recordID), request.matches(edit.snapshot),
                  finishingStagedOutput ? self.canFinishStagedOutput(edit.snapshot) : self.canVerifyPublishedOutput(edit.snapshot),
                  let step = edit.steps.first,
                  let expected = edit.snapshot.persistentVolumes?.binding(for: step.before.identity.device) else {
                throw FileOperationFailure.sourceChanged
            }
            let record = edit.snapshot, name = step.destination.lastPathComponent, stageName = step.source.lastPathComponent
            let privateV3Output = record.version == 3
            let diskImage = privateV3Output && record.operation == ReceivedItemOrigin.diskImageCreation.fileHistoryTitle
            let authoredArchive = privateV3Output && JournalRecord.isAuthoredArchiveCreation(record.operation)
            func walkBudget() -> TraversalBudget {
                privateV3Output ? TraversalBudget(maximumObservedNodes: 1, maximumObservedLogicalBytes: max(0, step.before.identity.size))
                    : TraversalBudget()
            }
            let cloud = OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots)
            try cloud.requirePath(step.destination)
            let source = try DirectoryAnchor(step.source.deletingLastPathComponent(), resolve: false)
            let target = try DirectoryAnchor(step.destination.deletingLastPathComponent(), resolve: false)
            let protection = try HistoryProtection(self.directory, cancellation: cancellation, protecting: self.protectedLocations)
            try protection.historyOpened(history.anchor)

            func validateLocations(expectingStagedOutput staged: Bool) throws {
                try self.validatePublishedOutputStorage(record)
                try cloud.requireDirectory(target)
                try protection.requireEntry(parent: target, name: name)
                let contents: Set<String> = staged ? [recoveryMarkerName, stageName] : [recoveryMarkerName]
                guard source.identity.sameObject(as: step.sourceParent), target.identity.sameObject(as: step.destinationParent),
                      try PersistentVolumeBinding.qualified(in: source) == expected,
                      try PersistentVolumeBinding.qualified(in: target) == expected,
                      try Set(OperationJournal.privateDirectoryEntries(in: source, limit: contents.count)) == contents else {
                    throw FileOperationFailure.sourceChanged
                }
                if staged { try requireAbsent(name, in: target.fd) }
                else { try requireAbsent(stageName, in: source.fd) }
                try source.validate(); try target.validate()
            }

            try validateLocations(expectingStagedOutput: finishingStagedOutput)
            let observedParent = finishingStagedOutput ? source : target
            let observedURL = finishingStagedOutput ? step.source : step.destination
            let observedName = observedURL.lastPathComponent
            let named = try EntrySnapshot(parent: observedParent.fd, name: observedName)
            guard named.sameObject(as: step.before.identity) else { throw FileOperationFailure.sourceChanged }
            let pinned = try pinEntry(parent: observedParent.fd, name: observedName, matching: named)
            defer { close(pinned) }

            func verifyTree(at url: URL, in parent: DirectoryAnchor, exact identity: EntrySnapshot,
                            cancellation: OperationCancellation) throws -> VerifiedTree {
                let leaf = url.lastPathComponent
                let observed = try verifiedTree(parent: parent.fd, name: leaf, cancellation: cancellation, budget: walkBudget(),
                    rootURL: url, requiresMaterialized: true, osManagedSecurityV1: !privateV3Output,
                    publicTreeRequiresEveryNode: record.producedTreeV16?.requiresMarkOnEveryNode,
                    ordinarySource: OrdinaryCloudSource(root: url, access: cloud))
                guard step.before.matches(observed), observed.identity == identity,
                      try EntrySnapshot(fd: pinned) == identity,
                      try EntrySnapshot(parent: parent.fd, name: leaf) == identity else { throw FileOperationFailure.sourceChanged }
                if diskImage {
                    var attributes = stat()
                    guard fstat(pinned, &attributes) == 0, attributes.st_uid == geteuid(), attributes.st_nlink == 1,
                          attributes.st_flags == 0 else { throw FileOperationFailure.copyMetadataMismatch }
                    try requirePrivateImageProtection(pinned, preservingProvenance: false)
                    guard try EntrySnapshot(fd: pinned) == identity else { throw FileOperationFailure.sourceChanged }
                }
                if authoredArchive {
                    try self.requireNativeCreatePublicQuarantine(AuthoredZIPSecurityWitness.observe(pinned),
                        descriptor: pinned, parent: parent, name: leaf, identity: identity)
                }
                if record.version == 14 || step.publicZIPExtractionMarkRequired == true || step.publicTARExtractionMarkRequired == true {
                    try requireReceivedPublicQuarantine(parent: parent, name: leaf, descriptor: pinned, identity: identity)
                }
                if record.failureStage == JournalRecord.singlePrivateCopyStage {
                    guard let proof = record.areas.first?.stagingProof else { throw FileOperationFailure.sourceChanged }
                    try proof.requireIdentities(in: parent, name: leaf, cancellation: cancellation)
                }
                return observed
            }

            try cloud.requireTree(in: observedParent, name: observedName, matching: named, cancellation: cancellation, budget: walkBudget())
            if privateV3Output && named.isDirectory {
                let emptyFolder = try observedParent.openDescendant(observedURL, requiringResident: true)
                guard emptyFolder.identity == named else { throw FileOperationFailure.sourceChanged }
                try syncDirectory(emptyFolder)
            } else {
                try syncTree(parent: observedParent.fd, name: observedName, expectedRoot: named, cancellation: cancellation)
            }
            try syncDirectory(target); try syncDirectory(source)

            var submitted = false
            do {
                let result: VerifiedTree
                if finishingStagedOutput {
                    try self.hooks.beforeExclusiveRename?(step.source, step.destination)
                    try validateLocations(expectingStagedOutput: true)
                    _ = try verifyTree(at: step.source, in: source, exact: named, cancellation: cancellation)
                    try validateLocations(expectingStagedOutput: true)
                    guard try EntrySnapshot(fd: pinned) == named,
                          try EntrySnapshot(parent: source.fd, name: stageName) == named else { throw FileOperationFailure.sourceChanged }
                    try cancellation.beginMutation()
                    submitted = true
                    do {
                        try exclusiveRename(from: source.fd, name: stageName, to: target.fd, name: name)
                    } catch FileOperationFailure.conflict {
                        submitted = false
                        throw FileOperationFailure.conflict
                    }
                    self.hooks.afterRename?()
                    let installed = try EntrySnapshot(parent: target.fd, name: name)
                    result = try verifyTree(at: step.destination, in: target, exact: installed, cancellation: cancellation.draining())
                    try self.hooks.beforeSync?(step.destination)
                    try syncDirectory(source); try syncDirectory(target)
                } else {
                    result = try verifyTree(at: observedURL, in: observedParent, exact: named, cancellation: cancellation)
                }
                try validateLocations(expectingStagedOutput: false)
                guard try EntrySnapshot(fd: pinned) == result.identity,
                      try EntrySnapshot(parent: target.fd, name: name) == result.identity else { throw FileOperationFailure.sourceChanged }
                if !submitted { try cancellation.check() }
                try edit.setStepOutcome(result, at: 0)
                edit.setFailureStage(nil)
                edit.setState("committed")
                try history.save(edit)
            } catch {
                if submitted { throw FileOperationFailure.recoveryUncertain }
                throw error
            }
        }
    }
}
