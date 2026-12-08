import Darwin
@_spi(ApplicationOwnership) import ExplorerCore
import Foundation

public struct RecoveryRetentionArea: Sendable {
    public let url: URL
    /// Logical file sizes, including hard-link paths; not guaranteed reclaimable disk space.
    public let logicalBytes: Int64?
    public let verified: Bool
    public let protectionReason: String?
    /// True or false only when the area's retained payloads were verified.
    public let containsRetainedItems: Bool?

    init(url: URL, logicalBytes: Int64?, verified: Bool, protectionReason: String?, containsRetainedItems: Bool? = nil) {
        self.url = url
        self.logicalBytes = logicalBytes
        self.verified = verified
        self.protectionReason = protectionReason
        self.containsRetainedItems = containsRetainedItems
    }
}

public struct RecoveryRetentionRecord: Identifiable, Sendable {
    public let id: UUID
    public let operation: String
    public let createdAt: Date
    public let state: String
    public let areas: [RecoveryRetentionArea]
    public let logicalBytes: Int64?
    public let canCleanup: Bool
    public let protectionReason: String?
    var cleanupSelection: RecoveryRetentionSelection? = nil

    public var holdsOnlyEmptyStaging: Bool {
        !areas.isEmpty && areas.allSatisfy { $0.verified && $0.containsRetainedItems == false }
    }
}

struct RecoveryRetentionSelection: Equatable, Sendable {
    private enum Kind: Equatable, Sendable { case ordinary(Int), groupedCopy, selectionGroup }

    private let session: UUID
    private let owner: UUID
    private let revision: Int
    private let kind: Kind

    init?(record: OperationCatalogRecord, session: UUID) {
        self.session = session
        switch record {
        case .groupedCopyV1(let group):
            owner = group.head.owner; revision = group.head.revision; kind = .groupedCopy
        case .selectionGroupV2(let group):
            owner = group.manifest.owner; revision = group.revision; kind = .selectionGroup
        default:
            guard let ordinary = record.legacy else { return nil }
            owner = ordinary.owner; revision = ordinary.revision; kind = .ordinary(ordinary.version)
        }
    }

    func belongs(to session: UUID) -> Bool { self.session == session }
}

public struct RecoveryRetentionInspection: Sendable {
    public let records: [RecoveryRetentionRecord]
    public let refusedEntries: [URL]
    public let nextRecordID: UUID?
    public let automaticExpiryEnabled = false
}

public struct RecoveryJournalMaintenance: Sendable {
    public let databaseBytes: Int64
    public let eventCount: Int64
    public let freePages: Int64
}

extension RecoverableFileOperations {
    @_spi(ApplicationOwnership)
    public static func canLookUpRecoveryFolder(_ entry: FileEntry) -> Bool {
        entry.url.isFileURL && entry.hasListedDirectoryIdentity && !entry.isDataless
            && recoveryAreaID(for: entry.url.lastPathComponent) != nil
    }

    /// Recognize a selected legacy staging folder without opening its backups.
    @_spi(ApplicationOwnership)
    public func recoveryRecordID(for folder: FileEntry, excluding chosenCloudRoots: [URL]) async throws -> UUID? {
        guard Self.canLookUpRecoveryFolder(folder) else { return nil }
        let cloud = OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots)
        return try await worker(archiveAction: .read, preventingMaterialization: true) { cancellation in
            try cancellation.check()
            try cloud.requirePath(folder.url)
            let anchor = try DirectoryAnchor(folder.url, resolve: false)
            func requireSelectedFolder() throws {
                try textRequirePrivateDirectory(anchor)
                try cloud.requireDirectory(anchor)
                var current = stat()
                guard fstat(anchor.fd, &current) == 0, folder.matchesListedDirectory(current)
                else { throw FileOperationFailure.sourceChanged }
            }
            try requireSelectedFolder()
            let maximum = recoveryMarker(for: UUID()).count
            let marker: Data
            do {
                marker = try OperationJournal.readPrivateRecord(name: recoveryMarkerName, anchor: anchor, maximumBytes: maximum)
            } catch FileOperationFailure.notFound { return nil }
            let lines = String(decoding: marker, as: UTF8.self).split(separator: "\n")
            guard lines.count == 3, let id = UUID(uuidString: String(lines[1])), marker == recoveryMarker(for: id),
                  let record = try OperationHistoryInspector.recordIfPresent(self.directory, id: id, cancellation: cancellation)?.legacy,
                  let area = try retainedAreas(record, cancellation: cancellation).first(where: {
                      OperationJournal.sameURLRepresentation($0.url, anchor.url)
                  }),
                  try record.matchesPersisted(area.identity, anchor.identity, in: anchor) else { return nil }
            try cancellation.check()
            guard try OperationJournal.readPrivateRecord(name: recoveryMarkerName, anchor: anchor, maximumBytes: maximum) == marker
            else { throw FileOperationFailure.sourceChanged }
            try requireSelectedFolder()
            return id
        }
    }

    /// Verify only the selected job; opening the summary list need not hash every backup.
    public func retentionRecord(recordID: UUID) async throws -> RecoveryRetentionRecord {
        try await worker { cancellation in
            let record = try OperationHistoryInspector.record(self.directory, id: recordID, cancellation: cancellation)
            return try self.retentionRecord(record, cancellation: cancellation)
        }
    }

    public func retentionInspection(after: UUID? = nil, limit: Int = 64) async throws -> RecoveryRetentionInspection {
        try await worker { cancellation in
            let inspection = try OperationHistoryInspector.inspect(self.directory, after: after, limit: limit, cancellation: cancellation)
            guard inspection.readiness == .absent || { if case .available = inspection.readiness { return true }; return false }() else {
                throw FileOperationFailure.unavailable
            }
            let records = try inspection.records.map { summary in
                try cancellation.check()
                let record = try OperationHistoryInspector.record(self.directory, id: summary.id, cancellation: cancellation)
                return try self.retentionRecord(record, cancellation: cancellation)
            }
            return RecoveryRetentionInspection(records: records, refusedEntries: inspection.refusedEntries, nextRecordID: inspection.nextCursor)
        }
    }

    /// Metadata maintenance preserves current recovery records and legacy evidence.
    public func compactJournal() async throws -> RecoveryJournalMaintenance {
        try await worker { cancellation in
            try cancellation.check()
            let journal = try OperationJournal(self.directory, cancellation: cancellation)
            let summary = try journal.maintenance(compact: true)
            return RecoveryJournalMaintenance(databaseBytes: summary.databaseBytes,
                                              eventCount: summary.eventCount, freePages: summary.freePages)
        }
    }

    /// Call only after explicit selection and confirmation. Moves owned recovery areas
    /// to system Trash; never permanently deletes, automatically expires or resumes them.
    public func cleanupRecovery(recordID: UUID,
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        await cleanupRecovery(recordID: recordID, progress: progress, journalHooks: hooks.journalHooks)
    }

    /// Use the exact report shown for review. A later journal revision needs a
    /// fresh check and separate confirmation before any Undo authority ends.
    public func cleanupRecovery(_ reviewed: RecoveryRetentionRecord,
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        guard reviewed.canCleanup, let selection = reviewed.cleanupSelection,
              selection.belongs(to: continuationSession) else {
            return cleanupFailure(reviewed.id, error: FileOperationFailure.sourceChanged)
        }
        return await cleanupRecovery(recordID: reviewed.id, progress: progress, journalHooks: hooks.journalHooks, expecting: selection)
    }

    internal func cleanupRecovery(recordID: UUID, progress: (@Sendable (OperationProgress) -> Void)?,
        journalHooks: JournalStorageHooks, expecting selection: RecoveryRetentionSelection? = nil) async -> RecoverableOperationResult {
        let reporter = OperationProgressReporter(jobID: recordID, callback: progress)
        do {
            let result = try await worker(progress: reporter) { cancellation in
                guard self.nativeTrashPolicy == .existingVerifiedPaths || self.nativeTrashPolicy == .regularFilesAndDirectories else { throw FileOperationFailure.unsupported }
                return try self.cleanupRetainedRecord(recordID, expecting: selection, cancellation: cancellation, journalHooks: journalHooks)
            }
            reporter.finish(success: result.result.disposition == .succeeded)
            return result
        } catch {
            reporter.finish(success: false)
            return cleanupFailure(recordID, error: error)
        }
    }

    private func cleanupFailure(_ id: UUID, error: any Error) -> RecoverableOperationResult {
        RecoverableOperationResult(result: FileOperationResult(items: [
            FileOperationOutcome(source: nil, destination: nil, status: operationStatus(error), recoveryURLs: [])
        ], cancellationRequested: error is CancellationError), recordID: id)
    }

    private func retentionRecord(_ record: OperationCatalogRecord, cancellation: OperationCancellation) throws -> RecoveryRetentionRecord {
        var reviewed: RecoveryRetentionRecord
        switch record {
        case .treeV1(let ordinary), .nameRenameV2(let ordinary),
             .treeV3(let ordinary), .nameRenameV4(let ordinary),
             .archiveUpdateV5(let ordinary), .archiveStrictCloneV6(let ordinary),
             .nativeArchiveUpdate(let ordinary),
             .receivedPublicDownloadV14(let ordinary),
             .publicZIPExtractionFileV15(let ordinary),
             .publicProducedTreeV16(let ordinary),
             .publicTARExtractionFileV17(let ordinary),
             .downloadAdoptionV7(let ordinary), .treeTrashRootAddV9(let ordinary),
             .treeNativeTrashV11(let ordinary), .treeNativeTrashV12(let ordinary):
            reviewed = try retentionRecord(ordinary, cancellation: cancellation)
        case .groupedCopyV1(let grouped):
            reviewed = try groupedRetentionRecord(grouped, cancellation: cancellation)
        case .selectionGroupV2(let grouped):
            reviewed = try selectionRetentionRecord(grouped, cancellation: cancellation)
        case .textRevisionV3(let record):
            reviewed = try textRetentionRecord(record, cancellation: cancellation)
        case .ownedTrashV8(let record), .ownedTrashRootAddDeleteV10(let record):
            reviewed = RecoveryRetentionRecord(id: record.id, operation: record.operation, createdAt: record.createdAt,
                state: record.state, areas: [], logicalBytes: nil, canCleanup: false,
                protectionReason: "This Trash group has a separate permanent-deletion review.")
        }
        if reviewed.canCleanup {
            reviewed.cleanupSelection = RecoveryRetentionSelection(record: record, session: continuationSession)
        }
        return reviewed
    }

    private func retentionRecord(_ record: JournalRecord, cancellation: OperationCancellation) throws -> RecoveryRetentionRecord {
        let reason = cleanupEligibilityReason(record)
        if let reason {
            // Protected states are inspection-only. Do not rehash their bodies just to
            // redisplay a refusal, and never treat recorded locations as cleanup inputs.
            let projected = try? retainedAreas(record, cancellation: cancellation)
            try cancellation.check()
            let areas = (projected?.map(\.url) ?? record.areas.map(\.url)).map {
                RecoveryRetentionArea(url: $0, logicalBytes: nil, verified: false, protectionReason: reason)
            }
            return RecoveryRetentionRecord(id: record.id, operation: record.operation, createdAt: record.createdAt,
                state: record.state, areas: areas, logicalBytes: nil, canCleanup: false, protectionReason: reason)
        }
        var areas: [RecoveryRetentionArea] = []
        var outerBytes: Int64 = 0
        var protected = reason
        do {
            let projected = try retainedAreas(record, cancellation: cancellation)
            let outer = outermost(projected.map(\.url))
            let budget = TraversalBudget()
            for area in projected {
                try cancellation.check()
                do {
                    try requireExternalRetentionArea(at: area.url, record: record)
                    let counted = outer.contains(area.url)
                    let start = budget.bytes
                    let validated = try validateRetainedArea(area, record: record, cancellation: cancellation,
                        measuring: counted ? budget : nil)
                    var bytes: Int64?
                    if counted {
                        let measured = budget.bytes - start
                        bytes = measured
                        let (sum, overflow) = outerBytes.addingReportingOverflow(measured)
                        guard !overflow else { throw FileOperationFailure.unsupported }
                        outerBytes = sum
                    }
                    areas.append(RecoveryRetentionArea(url: area.url, logicalBytes: bytes, verified: true,
                        protectionReason: nil, containsRetainedItems: validated.containsRetainedItems))
                } catch {
                    if error is CancellationError { throw error }
                    protected = "A retained area is changed, unavailable or cannot be verified safely."
                    areas.append(RecoveryRetentionArea(url: area.url, logicalBytes: nil, verified: false,
                                                       protectionReason: protected))
                }
            }
        } catch {
            if error is CancellationError { throw error }
            protected = "Recovery-area locations cannot be resolved safely."
            areas = record.areas.map { RecoveryRetentionArea(url: $0.url, logicalBytes: nil, verified: false,
                                                             protectionReason: protected) }
        }
        if areas.isEmpty { protected = protected ?? "This job has no retained recovery area." }
        return RecoveryRetentionRecord(id: record.id, operation: record.operation, createdAt: record.createdAt,
            state: record.state, areas: areas, logicalBytes: protected == nil ? outerBytes : nil,
            canCleanup: protected == nil, protectionReason: protected)
    }

    private func requireExternalRetentionArea(at url: URL, record: JournalRecord) throws {
        guard ExternalCopyStorage.contains(url) else { return }
        guard let saved = record.areas.first(where: { $0.url == url }) else { throw FileOperationFailure.recoveryUncertain }
        try withoutMaterialization { try ExternalCopyStorage.validateOwnedArea(saved, record: record, journalDirectory: directory) }
    }

    private func privateEmptyCleanupStorage(_ area: RetainedArea, record: JournalRecord,
                                            journal: OperationJournal) throws -> PrivateTransferStorage? {
        guard prefersPrivateTransferStorage, record.version == 3, record.operation == "Copy",
              record.state == "committed", record.trashIntents.isEmpty, record.areas.count == 1,
              let saved = record.areas.first, saved.privateProductionRoot == nil,
              OperationJournal.sameURLRepresentation(saved.url, area.url),
              !ExternalCopyStorage.contains(area.url),
              let url = PrivateTransferStorage.applicationRoot(for: saved,
                  journalDirectory: directory, protecting: protectedLocations) else { return nil }
        return try withoutMaterialization {
            let profile = try DirectoryAnchor(directory.deletingLastPathComponent(), resolve: false)
            let root = try profile.openDescendant(url, requiringResident: true)
            guard root.device == journal.anchor.device,
                  let volume = try PersistentVolumeBinding.qualified(in: root),
                  try PersistentVolumeBinding.qualified(in: journal.anchor) == volume,
                  record.persistentVolumes?.binding(for: saved.identity.device)?.uuid == volume.uuid else { return nil }
            let storage = PrivateTransferStorage(root: root, owner: record.owner)
            try storage.validateRoot()
            try root.validate()
            return storage
        }
    }

    private func cleanupRetainedRecord(_ id: UUID, expecting selection: RecoveryRetentionSelection?, cancellation: OperationCancellation,
                                       journalHooks: JournalStorageHooks) throws -> RecoverableOperationResult {
        let journal = try OperationJournal(directory, hooks: journalHooks, cancellation: cancellation)
        try journal.validateWritableCatalog()
        let current = try journal.inspectCatalogRecord(id)
        if let selection {
            guard let current, RecoveryRetentionSelection(record: current, session: continuationSession) == selection else {
                throw FileOperationFailure.sourceChanged
            }
        }
        if case .textRevisionV3? = current { throw FileOperationFailure.unsupported }
        if case .selectionGroupV2(let grouped)? = current {
            return cleanupSelectionGroupRecord(grouped, journal: journal, cancellation: cancellation)
        }
        if case .groupedCopyV1(let record)? = current {
            let applicationStage = record.head.privateStage?.location == .application
            guard !applicationStage || (automaticallyGroupsPrivateCopies && selection != nil) else {
                throw FileOperationFailure.unsupported
            }
            guard let grouped = try journal.openGroupedEdit(id) else { throw FileOperationFailure.recoveryUncertain }
            if applicationStage {
                return try withoutMaterialization {
                    self.cleanupGroupedRecord(grouped, journal: journal, cancellation: cancellation)
                }
            }
            return cleanupGroupedRecord(grouped, journal: journal, cancellation: cancellation)
        }
        if current?.legacy.map({ [8, 10].contains($0.version) }) == true {
            throw FileOperationFailure.unsupported
        }
        guard let record = try journal.openEdit(id), cleanupEligibilityReason(record.snapshot) == nil else {
            throw FileOperationFailure.recoveryUncertain
        }
        // The Copy record proves original stage ownership. Cleanup adds its
        // own Trash intents, which are evidence of cleanup rather than Copy.
        let retentionBasis = record.snapshot
        let areas = try retainedAreas(retentionBasis, cancellation: cancellation)
        guard !areas.isEmpty else { throw FileOperationFailure.invalidRequest }
        var privateStorage: PrivateTransferStorage?
        // Verify every nested area as well as its container before the first mutation.
        for area in areas {
            try requireExternalRetentionArea(at: area.url, record: retentionBasis)
            let checked = try validateRetainedArea(area, record: record.snapshot, cancellation: cancellation)
            if areas.count == 1, !checked.containsRetainedItems {
                privateStorage = try? privateEmptyCleanupStorage(area, record: retentionBasis, journal: journal)
            }
        }
        let roots = outermost(areas.map(\.url))
        try OperationJournal.validateCapacity(steps: record.steps.count + roots.count, areas: record.areas.count,
            locations: record.locations.count + roots.count * 2, trashIntents: record.trashIntents.count + roots.count)
        try cancellation.check()
        enum CleanupBoundary { case unchanged, savingFirstIntent, recorded }
        var boundary = CleanupBoundary.unchanged
        if privateStorage == nil {
            record.setState("cleanupReview")
            record.setFailureStage("cleanup-prepared")
            try journal.save(record)
            boundary = .recorded
        }
        var outcomes: [FileOperationOutcome] = []
        do {
            for (index, url) in roots.enumerated() {
                try cancellation.check()
                cancellation.progress?.begin(.retaining, source: url, index: index + 1, count: roots.count,
                                              items: roots.count)
                guard let area = areas.first(where: { $0.url == url }) else { throw FileOperationFailure.recoveryUncertain }
                #if DEBUG
                if privateStorage != nil { try hooks.beforePrivateEmptyCleanupIntent?() }
                #endif
                // Fresh recursive guards are required at each mutation boundary.
                let checked = try validateRetainedArea(area, record: record.snapshot, cancellation: cancellation)
                let before = checked.tree
                let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
                guard before.identity.device == parent.identity.device else { throw FileOperationFailure.unsupported }
                if let privateStorage {
                    guard !checked.containsRetainedItems,
                          parent.identity.sameObject(as: privateStorage.root.identity) else {
                        throw FileOperationFailure.sourceChanged
                    }
                    try withoutMaterialization { try privateStorage.validateRoot() }
                    // One owned empty area can end Undo in the same transaction as its intent.
                    record.setState("cleanupReview")
                }
                record.setFailureStage("cleanup-trash-intent")
                try record.bindPersistentVolume(in: parent)
                try record.appendTrashIntent(JournalTrashIntent(source: url, sourceParent: parent.identity, before: before))
                if case .unchanged = boundary {
                    try cancellation.check()
                    boundary = .savingFirstIntent
                }
                try journal.save(record)
                boundary = .recorded
                hooks.afterIntent?()
                // Journal synchronization can take time. Recheck the full retained tree
                // after the durable intent, immediately before admission to native Trash.
                guard before.matches(try validateRetainedArea(area, record: record.snapshot, cancellation: cancellation).tree) else {
                    throw FileOperationFailure.sourceChanged
                }
                try requireExternalRetentionArea(at: area.url, record: retentionBasis)
                try parent.validate()
                try cancellation.check()
                // Once the native call starts, drain its returned location, validation and
                // durable recording even when Stop arrives. Check Stop before the next area.
                let draining = cancellation.draining()
                record.setFailureStage("cleanup-native-trash")
                let native = legacy.execute(.trash(sources: [url]),
                    observing: FileOperationSelection(urls: [url], identities: [before.identity]), cancellation: draining) {
                        try self.requireExternalRetentionArea(at: area.url, record: retentionBasis)
                        if let privateStorage {
                            try withoutMaterialization { try privateStorage.validateRoot() }
                        }
                    }
                guard let item = native.items.first else { throw FileOperationFailure.recoveryUncertain }
                let known = [item.destination].compactMap { $0 } + item.recoveryURLs
                try record.appendNewLocations(known)
                record.setFailureStage("cleanup-record-native-result")
                try journal.save(record)
                if case .failed(let failure) = item.status { throw failure }
                if item.status == .cancelled { throw CancellationError() }
                guard item.status == .succeeded, let target = item.destination else { throw FileOperationFailure.recoveryUncertain }
                let targetParent = try DirectoryAnchor(target.deletingLastPathComponent(), resolve: false)
                try record.bindPersistentVolume(in: targetParent)
                let after = try verifyNativeTrashResult(target, before: before, cancellation: draining)
                try parent.validate(); try targetParent.validate()
                try requireAbsent(url.lastPathComponent, in: parent.fd)
                try record.appendStep(JournalStep(source: url, destination: target, sourceParent: parent.identity,
                    destinationParent: targetParent.identity, before: before, after: after))
                record.setFailureStage("cleanup-sync")
                try syncDirectory(parent); try syncDirectory(targetParent)
                try journal.save(record)
                outcomes.append(FileOperationOutcome(source: url, destination: target, status: .succeeded, recoveryURLs: []))
                cancellation.progress?.advance(items: 1)
            }
            record.setState("cleaned"); record.setFailureStage(nil)
            try journal.save(record)
        } catch {
            let status: FileOperationStatus
            let recoveryURLs: [URL]
            switch boundary {
            case .unchanged:
                status = operationStatus(error)
                recoveryURLs = []
            case .savingFirstIntent:
                // SQLite may have committed before the acknowledgement failed.
                // Leave either durable head intact and require fresh inspection.
                status = .failed(.recoveryUncertain)
                recoveryURLs = record.locations
            case .recorded:
                record.setState("cleanupReview")
                try? journal.save(record)
                status = operationStatus(error)
                recoveryURLs = record.locations
            }
            outcomes.append(FileOperationOutcome(source: nil, destination: nil, status: status, recoveryURLs: recoveryURLs))
        }
        return RecoverableOperationResult(result: FileOperationResult(items: outcomes,
            cancellationRequested: cancellation.isCancelled), recordID: id)
    }
}

private struct RetainedArea {
    let url: URL
    let identity: EntrySnapshot
    let stagingProof: JournalStagingProof?
    let requiresMaterialization: Bool
}

/// Every inverse needs durable materialization evidence; flags alone do not locate objects.
private func cleanupEligibilityReason(_ record: JournalRecord) -> String? {
    if record.version == 7 { return "Traverse keeps this download’s recovery data to verify its outcome." }
    if record.version == 13 { return "The earlier ZIP archive is kept here for Undo." }
    if ArchiveUpdateProfile.isNativeUpdate(record.version) {
        return "The earlier TAR archive is kept here for Undo."
    }
    if JournalRecord.isPublicProduction(record.version) {
        return "Traverse keeps this operation’s recovery folder for verification and Undo."
    }
    if record.nameRename != nil { return "This name-only Rename retains no backup data. Undo keeps current contents while identity remains verifiable." }
    if [5, 6].contains(record.version) && !["committed", "undone"].contains(record.state) {
        return "This ZIP update is unresolved. Its retained original may be the only surviving copy."
    }
    guard ["committed", "undone", "needsReview", "preparing", "mutating"].contains(record.state) else {
        return "This job has an unfinished recovery or cleanup boundary."
    }
    if record.state == "undone" {
        guard !record.steps.isEmpty, record.steps.allSatisfy({ $0.undone }) else {
            return "The journal does not prove completed Undo."
        }
    } else if !record.creationDidNotPublish && !record.steps.allSatisfy({ step in
        !step.undone && step.after != nil || record.hasSettledTransferBeforePublication && step.undone && step.after == nil
    }) {
        return "The journal contains an uncertain operation boundary."
    }
    guard record.trashIntents.allSatisfy({ intent in
        record.steps.contains { $0.source == intent.source && $0.after != nil }
    }) else { return "The journal contains an uncertain native Trash boundary." }
    return nil
}

/// Replay the actual forward materializations, then completed inverse renames.
/// A never-executed intent (undone, without after) has no forward mutation.
private func relocated(_ original: URL, through steps: ArraySlice<JournalStep>,
                       reversing inverseSteps: ArraySlice<JournalStep>? = nil,
                       cancellation: OperationCancellation? = nil) throws -> URL {
    var url = original
    func move(_ source: URL, _ destination: URL) {
        if url.path == source.path || url.path.hasPrefix(source.path + "/") {
            url = URL(fileURLWithPath: destination.path + String(url.path.dropFirst(source.path.count)))
        }
    }
    for (index, step) in steps.enumerated() {
        if index % 64 == 0 { try cancellation?.check() }
        guard step.after != nil else {
            if step.undone { continue }
            throw FileOperationFailure.recoveryUncertain
        }
        move(step.source, step.destination)
    }
    for (index, step) in (inverseSteps ?? steps).reversed().enumerated() {
        if index % 64 == 0 { try cancellation?.check() }
        if step.undone && step.after != nil { move(step.destination, step.source) }
    }
    return url
}

func recoveryAreaID(for name: String) -> UUID? {
    let prefix = ".mac-explorer-recovery-"
    guard name.hasPrefix(prefix) else { return nil }
    return UUID(uuidString: String(name.dropFirst(prefix.count)))
}

private func retainedAreas(_ record: JournalRecord, cancellation: OperationCancellation) throws -> [RetainedArea] {
    var paths = Set<String>()
    return try record.areas.map { area in
        try cancellation.check()
        let url = try relocated(area.url, through: record.steps[...], cancellation: cancellation)
        guard paths.insert(url.path).inserted, recoveryAreaID(for: url.lastPathComponent) != nil else {
            throw FileOperationFailure.recoveryUncertain
        }
        return RetainedArea(url: url, identity: area.identity, stagingProof: area.stagingProof,
            requiresMaterialization: !["committed", "undone"].contains(record.state))
    }
}

private func outermost(_ urls: [URL]) -> [URL] {
    urls.filter { url in !urls.contains { other in other != url && url.path.hasPrefix(other.path + "/") } }
        .sorted { $0.path < $1.path }
}

private func validateRetainedArea(_ area: RetainedArea, record: JournalRecord,
                                  cancellation: OperationCancellation,
                                  measuring budget: TraversalBudget? = nil) throws -> (tree: VerifiedTree, containsRetainedItems: Bool) {
    try cancellation.check()
    let anchor = try DirectoryAnchor(area.url, resolve: false)
    var attributes = stat()
    guard try record.matchesPersisted(area.identity, anchor.identity, in: anchor),
          fstat(anchor.fd, &attributes) == 0,
          attributes.st_uid == geteuid(), attributes.st_mode & 0o077 == 0 else { throw FileOperationFailure.sourceChanged }
    let markerName = ".mac-explorer-recovery-v1"
    let marker = try OperationJournal.read(name: markerName, anchor: anchor)
    guard marker == Data("MacExplorer recovery v1\n\(record.id.uuidString)\nRetained until explicit cleanup.\n".utf8) else {
        throw FileOperationFailure.recoveryUncertain
    }
    let rootBefore = try verifiedTree(area.url, cancellation: cancellation)
    var expected: [String: VerifiedTree] = [:]
    func expect(_ current: URL, _ tree: VerifiedTree) throws {
        if current.deletingLastPathComponent().path == area.url.path {
            guard current.lastPathComponent != markerName else { throw FileOperationFailure.recoveryUncertain }
            if let prior = expected[current.lastPathComponent], !record.matchesRecorded(prior, tree) {
                throw FileOperationFailure.recoveryUncertain
            }
            expected[current.lastPathComponent] = tree
        }
    }
    for index in record.steps.indices {
        let step = record.steps[index]
        guard step.after != nil || step.undone else { throw FileOperationFailure.recoveryUncertain }
        let materialized = step.after == nil ? step.source : step.destination
        let current = try relocated(materialized, through: record.steps.suffix(from: index + 1),
            reversing: record.steps[...], cancellation: cancellation)
        try expect(current, step.after ?? step.before)
    }
    var stagedCurrent: URL?
    if let proof = area.stagingProof {
        // The proof was recorded at this step frontier, before publication. Its
        // original area URL is recovered by matching the durable area identity.
        guard let original = record.areas.first(where: { $0.identity.sameObject(as: area.identity) }) else {
            throw FileOperationFailure.recoveryUncertain
        }
        let current = try relocated(original.url.appendingPathComponent("payload"),
            through: record.steps.suffix(from: proof.stepCount), reversing: record.steps[...], cancellation: cancellation)
        // A completed rename (including Undo) can qualify a new root security
        // mark. Prefer its full durable image at this exact retained location;
        // the original staging proof still binds every object's identity below.
        let latest = current.deletingLastPathComponent().path == area.url.path
            ? expected[current.lastPathComponent] : nil
        if latest.map({ record.matchesRecorded($0.identity, proof.payload.identity) }) != true {
            try expect(current, proof.payload)
        }
        if current.deletingLastPathComponent().path == area.url.path { stagedCurrent = current }
    }
    if area.requiresMaterialization && expected.isEmpty && area.stagingProof == nil {
        throw FileOperationFailure.recoveryUncertain
    }
    let fd = openat(anchor.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw posixFailure() }
    defer { close(fd) }
    let children = try childNames(in: fd, cancellation: cancellation, limit: OperationLimits.maximumNodes)
    guard Set(children) == Set(expected.keys).union([markerName]) else { throw FileOperationFailure.sourceChanged }
    for (name, after) in expected {
        let current = try verifiedTree(parent: anchor.fd, name: name, cancellation: cancellation)
        guard try record.matchesPersisted(after, current, in: anchor) else {
            throw FileOperationFailure.sourceChanged
        }
    }
    if let current = stagedCurrent, let proof = area.stagingProof {
        try proof.requireIdentities(in: anchor, name: current.lastPathComponent, cancellation: cancellation)
    }
    try anchor.validate()
    let rootAfter = try verifiedTree(area.url, cancellation: cancellation, budget: budget)
    guard rootBefore.matches(rootAfter) else { throw FileOperationFailure.sourceChanged }
    return (rootAfter, !expected.isEmpty)
}
