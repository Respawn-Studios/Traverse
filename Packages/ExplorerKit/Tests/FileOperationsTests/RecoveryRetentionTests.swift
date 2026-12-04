import Darwin
import ExplorerCore
import Foundation
@_spi(ApplicationOwnership) @testable import FileOperations
import Testing

private struct RetentionFixture: Sendable {
    let root: URL
    let source: URL
    let destination: URL
    let journal: URL
    let trash: URL

    init(isolatedProfile: Bool = false) throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let base = package.appendingPathComponent(".build/test-fixtures", isDirectory: true)
        guard base.resolvingSymlinksInPath() == base else { throw FileOperationFailure.invalidRequest }
        try FileManager().createDirectory(at: base, withIntermediateDirectories: true)
        root = base.appendingPathComponent("retention-" + UUID().uuidString)
        source = root.appendingPathComponent("source")
        destination = root.appendingPathComponent("destination")
        let profile = isolatedProfile ? root.appendingPathComponent("profile", isDirectory: true) : root
        journal = profile.appendingPathComponent("journal")
        trash = root.appendingPathComponent("fixture-trash")
        for directory in [root, source, destination, trash] + (isolatedProfile ? [profile] : []) {
            try FileManager().createDirectory(at: directory, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        }
    }

    init(workerRoot: URL, creating: Bool) throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let repository = package.deletingLastPathComponent().deletingLastPathComponent()
        let base = repository.appendingPathComponent(".build/test-fixtures", isDirectory: true)
        guard base.resolvingSymlinksInPath() == base, workerRoot.deletingLastPathComponent() == base,
              workerRoot.lastPathComponent.hasPrefix("retention-crash-"),
              UUID(uuidString: String(workerRoot.lastPathComponent.dropFirst("retention-crash-".count))) != nil else {
            throw FileOperationFailure.invalidRequest
        }
        root = workerRoot
        source = root.appendingPathComponent("source")
        destination = root.appendingPathComponent("destination")
        journal = root.appendingPathComponent("journal")
        trash = root.appendingPathComponent("fixture-trash")
        let marker = root.appendingPathComponent(".retention-crash-owned-v1")
        let expected = Data("Mac Explorer owned retention crash fixture\n\(root.lastPathComponent)\n".utf8)
        if creating {
            try FileManager().createDirectory(at: base, withIntermediateDirectories: true)
            for directory in [root, source, destination, trash] {
                try FileManager().createDirectory(at: directory, withIntermediateDirectories: false,
                                                  attributes: [.posixPermissions: 0o700])
            }
            try expected.write(to: marker, options: .withoutOverwriting)
        } else {
            guard root.resolvingSymlinksInPath() == root, try Data(contentsOf: marker) == expected else {
                throw FileOperationFailure.invalidRequest
            }
        }
    }

    func file(_ name: String, in directory: URL, text: String = "fixture") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url, options: .withoutOverwriting)
        return url
    }

    func service(afterTrash: (@Sendable () throws -> Void)? = nil, hooks: RecoveryHooks = RecoveryHooks(),
                 prefersPrivateTransferStorage: Bool = false) -> RecoverableFileOperations {
        let trash = self.trash
        let legacy = LocalFileOperations(trash: { source in
            let target = trash.appendingPathComponent(source.lastPathComponent)
            let from = try DirectoryAnchor(source.deletingLastPathComponent(), resolve: false)
            let to = try DirectoryAnchor(trash, resolve: false)
            try exclusiveRename(from: from.fd, name: source.lastPathComponent, to: to.fd, name: target.lastPathComponent)
            try afterTrash?()
            return target
        })
        return RecoverableFileOperations(journalDirectory: journal, hooks: hooks, legacy: legacy,
            protecting: prefersPrivateTransferStorage ? [journal.deletingLastPathComponent()] : [],
            prefersPrivateTransferStorage: prefersPrivateTransferStorage)
    }

    func replacedRecord(inputs: Int = 1) async throws -> UUID {
        var sources: [URL] = []
        for index in 0..<inputs {
            let name = index == 0 ? "one" : "item-\(index)"
            sources.append(try file(name, in: source, text: "incoming"))
            _ = try file(name, in: destination, text: "displaced")
        }
        let service = service()
        let plan = try await service.prepareTransfer(sources: sources, destinationDirectory: destination, move: false)
        let result = await service.perform(plan, resolutions: Dictionary(uniqueKeysWithValues: plan.conflicts.map { ($0.id, .replace) }))
        #expect(result.result.disposition == .succeeded)
        return try #require(result.recordID)
    }

    func remove() { try? FileManager().removeItem(at: root) }
}

@Test func recoveryFolderLookupRequiresTheListedRecordedFolder() async throws {
    let fixture = try RetentionFixture()
    defer { fixture.remove() }
    let id = try await fixture.replacedRecord()
    let service = fixture.service()
    let retained = try await service.retentionRecord(recordID: id)
    let folder = try #require(retained.areas.first?.url)
    func list(_ url: URL) throws -> FileEntry {
        var stat = stat()
        guard lstat(url.path, &stat) == 0 else { throw posixFailure() }
        var row = FileEntry(url: url, name: url.lastPathComponent, kind: .directory)
        row.recordListedIdentity(stat)
        return row
    }
    let listed = try list(folder)
    #expect(try await service.recoveryRecordID(for: listed, excluding: []) == id)
    await #expect(throws: FileOperationFailure.cloudOperationUnsupported) {
        try await service.recoveryRecordID(for: listed, excluding: [fixture.destination])
    }
    let kept = fixture.root.appendingPathComponent("Retained Original")
    try FileManager.default.moveItem(at: folder, to: kept)
    try FileManager.default.copyItem(at: kept, to: folder)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await service.recoveryRecordID(for: listed, excluding: [])
    }
    #expect(try await service.recoveryRecordID(for: list(folder), excluding: []) == nil)
    let displaced = kept.appendingPathComponent("displaced")
    #expect(try String(contentsOf: displaced, encoding: .utf8) == "displaced")
    #expect(try String(contentsOf: fixture.destination.appendingPathComponent("one"), encoding: .utf8) == "incoming")
    let observed = try await service.inspectExistingHistory()
    #expect(observed.records.count == 1 && observed.records.first?.id == id && observed.unfinishedCount == 0)
}

@Test func retentionConfirmedCleanupPreservesPublishedFilesAndReopensCleaned() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let id = try await fixture.replacedRecord()
    let before = try await fixture.service().retentionInspection()
    let record = try #require(before.records.first)
    #expect(record.canCleanup)
    #expect(record.areas.allSatisfy { $0.verified })
    #expect(!record.holdsOnlyEmptyStaging && record.areas.contains { $0.containsRetainedItems == true })
    #expect(record.logicalBytes != nil)
    #expect(!before.automaticExpiryEnabled)
    let result = await fixture.service().cleanupRecovery(recordID: id)
    #expect(result.result.disposition == .succeeded)
    #expect(try String(contentsOf: fixture.destination.appendingPathComponent("one"), encoding: .utf8) == "incoming")
    #expect(try String(contentsOf: fixture.source.appendingPathComponent("one"), encoding: .utf8) == "incoming")
    #expect(record.areas.allSatisfy { !FileManager().fileExists(atPath: $0.url.path) })
    let reopened = try await fixture.service().retentionInspection()
    #expect(reopened.records.first?.state == "cleaned")
    #expect(reopened.records.first?.canCleanup == false)
    #expect(await fixture.service().undo(recordID: id).result.disposition == .failed)
    #expect(await fixture.service().recover(recordID: id).result.disposition == .failed)
    let compacted = try await fixture.service().compactJournal()
    #expect(compacted.databaseBytes > 0)
    #expect(try await fixture.service().retentionInspection().records.first?.state == "cleaned")
}

@Test func reviewedCleanupRequiresTheSameEngineAndJournalRevision() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let id = try await fixture.replacedRecord()
    let engine = fixture.service()
    let reviewed = try await engine.retentionRecord(recordID: id)
    try #require(reviewed.canCleanup)
    let differentEngine = await fixture.service().cleanupRecovery(reviewed)
    #expect(differentEngine.result.items.first?.status == .failed(.sourceChanged))
    func changeRevision() throws {
        let journal = try OperationJournal(fixture.journal)
        var current = try #require(try journal.inspectCatalogRecord(id)?.legacy)
        try journal.saveSnapshot(&current)
    }
    try changeRevision()
    let stale = await engine.cleanupRecovery(reviewed)
    #expect(stale.result.items.first?.status == .failed(.sourceChanged))
    #expect(try await engine.inspectExistingHistory().records.first?.canUndo == true)
    #expect(reviewed.areas.allSatisfy { FileManager().fileExists(atPath: $0.url.path) })
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.trash.path).isEmpty)
    let refreshed = try await engine.retentionRecord(recordID: id)
    #expect(await engine.cleanupRecovery(refreshed).result.disposition == .succeeded)
    #expect(try await engine.inspectExistingHistory().records.first?.canUndo == false)
}

@Test func retentionRefusesEditedBackupAndUnrecordedAreaChildren() async throws {
    for edited in [false, true] {
        let fixture = try RetentionFixture(); defer { fixture.remove() }
        let id = try await fixture.replacedRecord()
        let record = try #require(try await fixture.service().retentionInspection().records.first)
        let backupArea = try #require(record.areas.first { FileManager().fileExists(atPath: $0.url.appendingPathComponent("displaced").path) })
        if edited {
            try Data("edited backup".utf8).write(to: backupArea.url.appendingPathComponent("displaced"))
        } else {
            _ = try fixture.file("unrecorded", in: backupArea.url)
        }
        #expect(try await fixture.service().retentionInspection().records.first?.canCleanup == false)
        #expect(await fixture.service().cleanupRecovery(recordID: id).result.disposition == .failed)
        #expect(FileManager().fileExists(atPath: backupArea.url.path))
        #expect(try FileManager().contentsOfDirectory(atPath: fixture.trash.path).isEmpty)
    }
}

@Test func retentionRefusesCopiedAreaWithMatchingMarker() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let id = try await fixture.replacedRecord()
    let record = try #require(try await fixture.service().retentionInspection().records.first)
    let area = try #require(record.areas.first)
    let old = area.url.appendingPathExtension("preserved")
    try FileManager().moveItem(at: area.url, to: old)
    try FileManager().copyItem(at: old, to: area.url)
    #expect(try await fixture.service().retentionInspection().records.first?.canCleanup == false)
    #expect(await fixture.service().cleanupRecovery(recordID: id).result.disposition == .failed)
    #expect(FileManager().fileExists(atPath: old.path))
    #expect(FileManager().fileExists(atPath: area.url.path))
}

private final class RetentionSaveFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var saves = 0
    let failAt: Int
    init(failAt: Int) { self.failAt = failAt }
    func beforeCommit() throws {
        try lock.withLock {
            saves += 1
            if saves >= failAt { throw FileOperationFailure.ioFailure }
        }
    }
}

@Test func retentionStorageFailureBeforeCleanupLeavesFilesAndCommittedHead() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let id = try await fixture.replacedRecord()
    let failed = await fixture.service().cleanupRecovery(recordID: id, progress: nil,
        journalHooks: JournalStorageHooks(beforeSaveCommit: { throw FileOperationFailure.ioFailure }))
    #expect(failed.result.disposition == .failed)
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.trash.path).isEmpty)
    let reopened = try #require(try await fixture.service().retentionInspection().records.first)
    #expect(reopened.state == "committed")
    #expect(reopened.canCleanup)
}

@Test func retentionStorageFailureAfterNativeTrashPreservesDurableIntent() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let id = try await fixture.replacedRecord()
    // cleanupReview and the native intent commit; recording the returned location fails.
    let failure = RetentionSaveFailure(failAt: 3)
    let failed = await fixture.service().cleanupRecovery(recordID: id, progress: nil,
        journalHooks: JournalStorageHooks(beforeSaveCommit: { try failure.beforeCommit() }))
    #expect(failed.result.disposition == .failed)
    #expect(!(try FileManager().contentsOfDirectory(atPath: fixture.trash.path)).isEmpty)
    let reopened = try #require(try await fixture.service().retentionInspection().records.first)
    #expect(reopened.state == "cleanupReview")
    #expect(!reopened.canCleanup)
    #expect(await fixture.service().undo(recordID: id).result.disposition == .failed)
    #expect(await fixture.service().recover(recordID: id).result.disposition == .failed)
    #expect(failed.result.items.flatMap(\.recoveryURLs).contains { $0.path.hasPrefix(fixture.trash.path + "/") })
}

@Test func retentionFreshGuardAfterDurableIntentRefusesAreaEdit() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let id = try await fixture.replacedRecord()
    let record = try #require(try await fixture.service().retentionInspection().records.first)
    let area = try #require(record.areas.sorted { $0.url.path < $1.url.path }.first)
    let marker = area.url.appendingPathComponent(".mac-explorer-recovery-v1")
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(afterIntent: {
        try? Data("changed after durable intent".utf8).write(to: marker)
    }), legacy: LocalFileOperations(trash: { _ in throw FileOperationFailure.ioFailure }))
    let failed = await service.cleanupRecovery(recordID: id)
    #expect(failed.result.disposition == .failed)
    #expect(FileManager().fileExists(atPath: area.url.path))
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.trash.path).isEmpty)
    #expect(try await fixture.service().retentionInspection().records.first?.state == "cleanupReview")
}

@Test func retentionUnknownNativeOutcomeRemainsReviewOnlyAcrossReopen() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let id = try await fixture.replacedRecord()
    let result = await fixture.service(afterTrash: { throw FileOperationFailure.ioFailure }).cleanupRecovery(recordID: id)
    #expect(result.result.disposition == .failed)
    let record = try #require(try await fixture.service().retentionInspection().records.first)
    #expect(record.state == "cleanupReview")
    #expect(!record.canCleanup)
    #expect(await fixture.service().cleanupRecovery(recordID: id).result.disposition == .failed)
    #expect(await fixture.service().undo(recordID: id).result.disposition == .failed)
    #expect(await fixture.service().recover(recordID: id).result.disposition == .failed)
    #expect(!(try FileManager().contentsOfDirectory(atPath: fixture.trash.path)).isEmpty)
}

private final class RetentionGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    func waitUntilEntered(until deadline: DispatchTime = .distantFuture) -> Bool {
        entered.wait(timeout: deadline) == .success
    }
}

@Test func retentionStopDrainsNativeOutcomeAndProtectsRemainingAreas() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let id = try await fixture.replacedRecord(inputs: 2)
    let gate = RetentionGate()
    let service = fixture.service(afterTrash: { gate.entered.signal(); gate.release.wait() })
    let task = Task { await service.cleanupRecovery(recordID: id) }
    _ = await Task.detached { gate.waitUntilEntered() }.value
    task.cancel(); gate.release.signal()
    let result = await task.value
    #expect(result.result.disposition == .partial)
    #expect(result.result.cancellationRequested)
    let record = try #require(try await fixture.service().retentionInspection().records.first)
    #expect(record.state == "cleanupReview")
    #expect(!record.canCleanup)
    #expect(result.result.items.first?.destination != nil)
}

@Test func retentionLateStopCanFinishAfterOnlyOwnedEmptyAreaIsTrashed() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let source = try fixture.file("one", in: fixture.source)
    let result = await fixture.service().perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let checked = try await fixture.service().retentionRecord(recordID: id)
    #expect(checked.holdsOnlyEmptyStaging && checked.canCleanup)
    let gate = RetentionGate()
    let service = fixture.service(afterTrash: { gate.entered.signal(); gate.release.wait() })
    let task = Task { await service.cleanupRecovery(recordID: id) }
    _ = await Task.detached { gate.waitUntilEntered() }.value
    task.cancel(); gate.release.signal()
    let cleaned = await task.value
    #expect(cleaned.result.disposition == .succeeded)
    #expect(cleaned.result.cancellationRequested)
    #expect(try await fixture.service().retentionInspection().records.first?.state == "cleaned")
}

#if DEBUG
private func privateEmptyRetentionCopy(_ fixture: RetentionFixture) async throws -> (record: JournalRecord, area: URL) {
    let source = try fixture.file("one", in: fixture.source)
    let engine = fixture.service(prefersPrivateTransferStorage: true)
    let copied = await engine.perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    try #require(copied.result.disposition == .succeeded)
    let id = try #require(copied.recordID)
    let retained = try await engine.retentionRecord(recordID: id)
    try #require(retained.holdsOnlyEmptyStaging && retained.canCleanup && retained.areas.count == 1)
    let area = try #require(retained.areas.first?.url)
    try #require(OperationJournal.sameURLRepresentation(area.deletingLastPathComponent(),
        PrivateTransferStorage.url(for: fixture.journal)))
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    try #require(record.state == "committed" && record.trashIntents.isEmpty)
    return (record, area)
}

@Test func retentionPrivateEmptyCleanupStopBeforeIntentPreservesColdUndo() async throws {
    let fixture = try RetentionFixture(isolatedProfile: true); defer { fixture.remove() }
    let (record, area) = try await privateEmptyRetentionCopy(fixture)
    let gate = RetentionGate()
    var hooks = RecoveryHooks()
    hooks.beforePrivateEmptyCleanupIntent = {
        gate.entered.signal()
        guard gate.release.wait(timeout: .now() + 15) == .success else { throw FileOperationFailure.ioFailure }
    }
    let engine = fixture.service(hooks: hooks, prefersPrivateTransferStorage: true)
    let reviewed = try await engine.retentionRecord(recordID: record.id)
    let task = Task { await engine.cleanupRecovery(reviewed) }
    let entered = await Task.detached { gate.waitUntilEntered(until: .now() + 10) }.value
    task.cancel()
    gate.release.signal()
    let stopped = await task.value
    try #require(entered)
    #expect(stopped.result.disposition == .cancelled && stopped.result.cancellationRequested)
    #expect(stopped.result.items.flatMap(\.recoveryURLs).isEmpty)
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.trash.path).isEmpty)
    let reopened = try #require(try OperationJournal(fixture.journal).inspectRecord(record.id))
    #expect(reopened.revision == record.revision && reopened.state == record.state
        && reopened.failureStage == record.failureStage && reopened.trashIntents.isEmpty)
    let cold = fixture.service(prefersPrivateTransferStorage: true)
    #expect(await cold.undo(recordID: record.id).result.disposition == .succeeded)
    #expect(try String(contentsOf: area.appendingPathComponent("payload"), encoding: .utf8) == "fixture")
    #expect(try String(contentsOf: fixture.source.appendingPathComponent("one"), encoding: .utf8) == "fixture")
    #expect(!FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("one").path))
}

@Test func retentionPrivateEmptyCleanupChangedAreaBeforeIntentPreservesOriginalHead() async throws {
    let fixture = try RetentionFixture(isolatedProfile: true); defer { fixture.remove() }
    let (record, area) = try await privateEmptyRetentionCopy(fixture)
    let intruder = area.appendingPathComponent("unrecorded")
    let body = Data("keep this unrelated entry".utf8)
    var hooks = RecoveryHooks()
    hooks.beforePrivateEmptyCleanupIntent = { try body.write(to: intruder, options: .withoutOverwriting) }
    let engine = fixture.service(hooks: hooks, prefersPrivateTransferStorage: true)
    let reviewed = try await engine.retentionRecord(recordID: record.id)
    let refused = await engine.cleanupRecovery(reviewed)
    #expect(refused.result.items.map(\.status) == [.failed(.sourceChanged)])
    #expect(refused.result.items.flatMap(\.recoveryURLs).isEmpty)
    #expect(try Data(contentsOf: intruder) == body)
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.trash.path).isEmpty)
    #expect(try String(contentsOf: fixture.destination.appendingPathComponent("one"), encoding: .utf8) == "fixture")
    let reopened = try #require(try OperationJournal(fixture.journal).inspectRecord(record.id))
    #expect(reopened.revision == record.revision && reopened.state == record.state
        && reopened.failureStage == record.failureStage && reopened.trashIntents.isEmpty)
}

@Test(arguments: [false, true])
func retentionPrivateEmptyCleanupFirstIntentWriteFailureRequiresFreshHead(lostAcknowledgement: Bool) async throws {
    let fixture = try RetentionFixture(isolatedProfile: true); defer { fixture.remove() }
    let (record, area) = try await privateEmptyRetentionCopy(fixture)
    let fault: @Sendable () throws -> Void = { throw FileOperationFailure.ioFailure }
    let hooks = lostAcknowledgement ? JournalStorageHooks(afterCommitBeforeAcknowledgement: fault)
        : JournalStorageHooks(beforeSaveCommit: fault)
    let engine = fixture.service(prefersPrivateTransferStorage: true)
    let reviewed = try await engine.retentionRecord(recordID: record.id)
    let selection = try #require(reviewed.cleanupSelection)
    let failed = await engine.cleanupRecovery(recordID: record.id, progress: nil, journalHooks: hooks, expecting: selection)
    #expect(failed.result.items.map(\.status) == [.failed(.recoveryUncertain)])
    #expect(failed.result.items.flatMap(\.recoveryURLs).contains(area))
    #expect(FileManager().fileExists(atPath: area.path))
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.trash.path).isEmpty)
    let reopened = try #require(try OperationJournal(fixture.journal).inspectRecord(record.id))
    if lostAcknowledgement {
        #expect(reopened.revision == record.revision + 1 && reopened.state == "cleanupReview")
        #expect(reopened.failureStage == "cleanup-trash-intent")
        #expect(reopened.trashIntents.map(\.source) == [area] && reopened.steps.count == record.steps.count)
        #expect(await engine.undo(recordID: record.id).result.disposition == .failed)
    } else {
        #expect(reopened.revision == record.revision && reopened.state == record.state
            && reopened.failureStage == record.failureStage && reopened.trashIntents.isEmpty)
        #expect(await engine.undo(recordID: record.id).result.disposition == .succeeded)
    }
}

@Test(arguments: [false, true])
func retentionPrivateEmptyCleanupAfterNativeTrashPreservesOutcome(lostNativeResult: Bool) async throws {
    let fixture = try RetentionFixture(isolatedProfile: true); defer { fixture.remove() }
    let (record, area) = try await privateEmptyRetentionCopy(fixture)
    let engine = fixture.service(afterTrash: {
        if lostNativeResult { throw FileOperationFailure.ioFailure }
    }, prefersPrivateTransferStorage: true)
    let reviewed = try await engine.retentionRecord(recordID: record.id)
    let result = await engine.cleanupRecovery(reviewed)
    let received = fixture.trash.appendingPathComponent(area.lastPathComponent, isDirectory: true)
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.trash.path) == [area.lastPathComponent])
    #expect(!FileManager().fileExists(atPath: area.path))
    #expect(try String(contentsOf: fixture.source.appendingPathComponent("one"), encoding: .utf8) == "fixture")
    #expect(try String(contentsOf: fixture.destination.appendingPathComponent("one"), encoding: .utf8) == "fixture")
    let reopened = try #require(try OperationJournal(fixture.journal).inspectRecord(record.id))
    #expect(reopened.trashIntents.map(\.source) == [area])
    if lostNativeResult {
        #expect(result.result.disposition == .failed && reopened.state == "cleanupReview")
        #expect(reopened.steps.count == record.steps.count)
        #expect(await engine.cleanupRecovery(recordID: record.id).result.disposition == .failed)
    } else {
        #expect(result.result.disposition == .succeeded && reopened.state == "cleaned")
        #expect(result.result.items.first?.destination?.path == received.path)
        #expect(reopened.steps.last?.destination.path == received.path && reopened.steps.last?.after != nil)
    }
    #expect(await engine.undo(recordID: record.id).result.disposition == .failed)
}
#endif

@Test func retentionDistinguishesAZeroByteCopyFromEmptyStaging() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let source = try fixture.file("empty.txt", in: fixture.source, text: "")
    let engine = fixture.service()
    let output = await engine.perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    let id = try #require(output.recordID)
    #expect(try await engine.retentionRecord(recordID: id).holdsOnlyEmptyStaging)
    #expect(await engine.undo(recordID: id).result.disposition == .succeeded)
    let retained = try await engine.retentionRecord(recordID: id)
    #expect(!retained.holdsOnlyEmptyStaging && retained.areas.contains { $0.containsRetainedItems == true })
}

@Test func retentionVerifiedUndoneJobCanBeCleaned() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let id = try await fixture.replacedRecord()
    #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
    #expect(try await fixture.service().retentionInspection().records.first?.canCleanup == true)
    #expect(await fixture.service().cleanupRecovery(recordID: id).result.disposition == .succeeded)
    #expect(try String(contentsOf: fixture.destination.appendingPathComponent("one"), encoding: .utf8) == "displaced")
}

@Test func retentionProjectsNestedAreaAfterContainerMoveAndTrashesOuterOnly() async throws {
    let fixture = try RetentionFixture(); defer { fixture.remove() }
    let id = UUID()
    let outer = fixture.source.appendingPathComponent(".mac-explorer-recovery-" + UUID().uuidString)
    let container = fixture.source.appendingPathComponent("container")
    let inner = container.appendingPathComponent(".mac-explorer-recovery-" + UUID().uuidString)
    for directory in [outer, container, inner] {
        try FileManager().createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    for directory in [outer, inner] {
        let marker = directory.appendingPathComponent(".mac-explorer-recovery-v1")
        try Data("MacExplorer recovery v1\n\(id.uuidString)\nRetained until explicit cleanup.\n".utf8).write(to: marker)
        try FileManager().setAttributes([.posixPermissions: 0o600], ofItemAtPath: marker.path)
    }
    let original = try fixture.file("original", in: inner)
    let token = OperationCancellation()
    let innerGuard = try verifiedTree(original, cancellation: token)
    let from = try DirectoryAnchor(fixture.source)
    let to = try DirectoryAnchor(outer)
    let innerAnchor = try DirectoryAnchor(inner)
    let outerIdentity = to.identity
    let innerIdentity = innerAnchor.identity
    let before = try verifiedTree(container, cancellation: token)
    let retainedContainer = outer.appendingPathComponent("original")
    try exclusiveRename(from: from.fd, name: container.lastPathComponent, to: to.fd, name: "original")
    let after = try verifiedTree(retainedContainer, cancellation: token)
    do {
        let journal = try OperationJournal(fixture.journal)
        var record = JournalRecord(version: 1, owner: journal.owner, id: id, operation: "Nested fixture")
        record.state = "committed"
        record.areas = [JournalArea(url: inner, identity: innerIdentity), JournalArea(url: outer, identity: outerIdentity)]
        record.steps = [
            JournalStep(source: fixture.source.appendingPathComponent("former"), destination: original,
                sourceParent: from.identity, destinationParent: innerIdentity, before: innerGuard, after: innerGuard),
            JournalStep(source: container, destination: retainedContainer, sourceParent: from.identity,
                destinationParent: outerIdentity, before: before, after: after)
        ]
        try journal.saveSnapshot(&record)
    }
    let inspected = try #require(try await fixture.service().retentionInspection().records.first)
    #expect(inspected.canCleanup)
    #expect(inspected.areas.contains { $0.url == retainedContainer.appendingPathComponent(inner.lastPathComponent) })
    let cleaned = await fixture.service().cleanupRecovery(recordID: id)
    #expect(cleaned.result.disposition == .succeeded)
    #expect(cleaned.result.items.count == 1)
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.trash.path).count == 1)
}

private func retentionWorkerReceipt(_ values: [String: String], root: URL, name: String) throws {
    let receipt = root.appendingPathComponent(name)
    try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]).write(to: receipt, options: .withoutOverwriting)
    try FileManager().setAttributes([.posixPermissions: 0o600], ofItemAtPath: receipt.path)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RETENTION_CRASH_PHASE"] != nil,
               "Explicit dedicated retention interruption worker only."))
func retentionCrashQualificationWorker() async throws {
    let environment = ProcessInfo.processInfo.environment
    let phase = try #require(environment["MAC_EXPLORER_RETENTION_CRASH_PHASE"])
    let root = URL(fileURLWithPath: try #require(environment["MAC_EXPLORER_RETENTION_CRASH_ROOT"]), isDirectory: true)
    guard ["intent", "renamed", "inspect"].contains(phase) else { throw FileOperationFailure.invalidRequest }
    let fixture = try RetentionFixture(workerRoot: root, creating: phase != "inspect")
    let idFile = root.appendingPathComponent("job-id.txt")
    if phase == "inspect" {
        let data = try Data(contentsOf: idFile)
        let id = try #require(String(data: data, encoding: .utf8).flatMap(UUID.init(uuidString:)))
        let record = try await fixture.service().retentionRecord(recordID: id)
        #expect(record.state == "cleanupReview")
        #expect(!record.canCleanup)
        #expect(await fixture.service().undo(recordID: id).result.disposition == .failed)
        #expect(await fixture.service().recover(recordID: id).result.disposition == .failed)
        #expect(try String(contentsOf: fixture.destination.appendingPathComponent("one"), encoding: .utf8) == "incoming")
        #expect(try String(contentsOf: fixture.source.appendingPathComponent("one"), encoding: .utf8) == "incoming")
        let trashCount = try FileManager().contentsOfDirectory(atPath: fixture.trash.path).count
        #expect(trashCount == 0 || trashCount == 1)
        try retentionWorkerReceipt(["phase": phase, "pid": String(getpid()), "recordID": id.uuidString,
            "state": record.state, "canCleanup": String(record.canCleanup), "trashCount": String(trashCount),
            "publishedPresent": "true", "sourcePresent": "true"], root: root, name: "inspect-summary.json")
        return
    }
    let id = try await fixture.replacedRecord()
    try Data(id.uuidString.utf8).write(to: idFile, options: .withoutOverwriting)
    let terminate: @Sendable () -> Void = {
        do {
            let trashCount = try FileManager().contentsOfDirectory(atPath: fixture.trash.path).count
            try retentionWorkerReceipt(["phase": phase, "pid": String(getpid()), "recordID": id.uuidString,
                "terminationCode": "86", "trashCount": String(trashCount)], root: root, name: "termination-summary.json")
            _exit(86)
        } catch { _exit(87) }
    }
    if phase == "intent" {
        let service = RecoverableFileOperations(journalDirectory: fixture.journal,
            hooks: RecoveryHooks(afterIntent: terminate), legacy: LocalFileOperations(trash: { _ in
                throw FileOperationFailure.invalidRequest
            }))
        _ = await service.cleanupRecovery(recordID: id)
    } else {
        _ = await fixture.service(afterTrash: terminate).cleanupRecovery(recordID: id)
    }
    Issue.record("The dedicated retention worker did not reach its interruption boundary.")
}
