import Darwin
import Foundation
import SQLite3
import CryptoKit
@testable import FileOperations
import Testing

private struct NameRenameFixture {
    let root: URL
    let journal: URL
    init() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let base = package.appendingPathComponent(".build/rename-protocol-fixtures")
        guard base.resolvingSymlinksInPath().path == base.path else { throw FileOperationFailure.invalidRequest }
        try FileManager().createDirectory(at: base, withIntermediateDirectories: true)
        root = base.appendingPathComponent(UUID().uuidString)
        try FileManager().createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        journal = root.appendingPathComponent("journal")
    }
    func file(_ name: String = "before.txt", bytes: Data = Data("original".utf8)) throws -> URL {
        let url = root.appendingPathComponent(name)
        // Foundation file creation can normalize Unicode path bytes. This fixture
        // deliberately creates the requested native spelling for namespace tests.
        let parent = try DirectoryAnchor(root)
        let fd = openat(parent.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        let count = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard count == bytes.count else { throw FileOperationFailure.ioFailure }
        return url
    }
    func service(_ hooks: RecoveryHooks = RecoveryHooks()) -> RecoverableFileOperations { RecoverableFileOperations(journalDirectory: journal, hooks: hooks) }
    func remove() { try? FileManager().removeItem(at: root) }
    func record(_ id: UUID) throws -> JournalRecord {
        let record = try OperationJournal(journal).inspectRecord(id)
        return try #require(record)
    }
    func sql(_ sql: String) throws -> [Int64] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(journal.appendingPathComponent(SQLiteJournalStore.name).path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK, let db else { throw FileOperationFailure.ioFailure }
        defer { sqlite3_close(db) }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw FileOperationFailure.ioFailure }
        defer { sqlite3_finalize(stmt) }
        var rows: [Int64] = []
        while true { let rc = sqlite3_step(stmt); if rc == SQLITE_DONE { return rows }; guard rc == SQLITE_ROW else { throw FileOperationFailure.ioFailure }; rows.append(sqlite3_column_int64(stmt, 0)) }
    }
}

@Test func ordinaryRenameRefusesCloudPathsInBothEngines() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let cloud = f.root.appendingPathComponent("cLoUdStOrAgE", isDirectory: true)
    let alias = f.root.appendingPathComponent("Shared Location", isDirectory: true)
    try FileManager().createDirectory(at: cloud, withIntermediateDirectories: false)
    try FileManager().createSymbolicLink(at: alias, withDestinationURL: cloud)
    let original = cloud.appendingPathComponent("before.txt")
    let sibling = cloud.appendingPathComponent("other.txt")
    let body = Data("generated cloud-shaped fixture".utf8)
    try body.write(to: original, options: .withoutOverwriting)
    try body.write(to: sibling, options: .withoutOverwriting)
    let fast = LocalFileOperations(), recoverable = f.service()
    for folder in [cloud, alias] {
        let request = FileOperationRequest.rename(source: folder.appendingPathComponent("before.txt"), name: "after.txt")
        let simple = await fast.perform(request)
        let journaled = await recoverable.perform(request)
        #expect(simple.items.first?.status == .failed(.cloudRenameUnsupported))
        #expect(journaled.result.items.first?.status == .failed(.cloudRenameUnsupported) && journaled.recordID == nil)
    }
    let selection = try await recoverable.observeSelection([original, sibling], preventingMaterialization: true)
    await #expect(throws: FileOperationFailure.cloudRenameUnsupported) {
        try await recoverable.prepareBatchRename(sources: [original, sibling],
            rule: .addText(prefix: "Renamed ", suffix: "", preserveExtension: true), observing: selection)
    }
    #expect(try Data(contentsOf: original) == body)
    #expect(try Data(contentsOf: sibling) == body)
    #expect(!FileManager().fileExists(atPath: cloud.appendingPathComponent("after.txt").path))
}

@Test func ordinarySelectionGroupRefusesAnItemWithinAChosenSyncRoot() async throws {
    let fixture = try NameRenameFixture()
    defer { fixture.remove() }
    let group = fixture.root.appendingPathComponent("Generated Group", isDirectory: true)
    let chosen = group.appendingPathComponent("Custom Sync", isDirectory: true)
    try FileManager().createDirectory(at: group, withIntermediateDirectories: false)
    try FileManager().createDirectory(at: chosen, withIntermediateDirectories: false)
    let file = chosen.appendingPathComponent("Generated.txt")
    let bytes = Data("generated cloud-shaped fixture".utf8)
    try bytes.write(to: file, options: .withoutOverwriting)
    let engine = fixture.service()
    let selection = try await engine.observeSelection([group], preventingMaterialization: true)
    await #expect(throws: FileOperationFailure.cloudOperationUnsupported) {
        try await engine.prepareSelectionGroup(selection: selection, name: "New Group", chosenCloudRoots: [chosen])
    }
    #expect(try Data(contentsOf: file) == bytes)
    #expect(!FileManager().fileExists(atPath: fixture.root.appendingPathComponent("New Group").path))

    let history = try await engine.recoveryRecords()
    if [.available(catalogVersion: 3), .available(catalogVersion: 4)].contains(history.readiness) {
        try await engine.upgradeSelectionGroupHistory(backup: fixture.root.appendingPathComponent("Generated History Backup"))
    }
    let local = try fixture.file("Local.txt", bytes: bytes)
    let localSelection = try await engine.observeSelection([local], preventingMaterialization: true)
    let plan = try await engine.prepareSelectionGroup(selection: localSelection, name: "Local Group", chosenCloudRoots: [chosen])
    let result = await engine.performSelectionGroup(plan)
    #expect(result.state == .grouped && result.status == .succeeded)
    #expect(try Data(contentsOf: plan.destination.appendingPathComponent(local.lastPathComponent)) == bytes)
    #expect(!FileManager().fileExists(atPath: local.path))
}

@Test func selectionGroupingKeepsSameVolumeCustodyPrivateAndPreservesOlderJobs() async throws {
    let fixture = try NameRenameFixture()
    defer { fixture.remove() }
    let state = fixture.root.appendingPathComponent("Private State", isDirectory: true)
    let local = fixture.root.appendingPathComponent("Items", isDirectory: true)
    let previous = fixture.root.appendingPathComponent("Older Items", isDirectory: true)
    let trash = fixture.root.appendingPathComponent("Generated Trash", isDirectory: true)
    for url in [state, local, previous, trash] {
        try FileManager().createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    let journal = state.appendingPathComponent("history", isDirectory: true)
    let privateRoot = PrivateTransferStorage.url(for: journal)
    let priorEngine = RecoverableFileOperations(journalDirectory: journal, protecting: [state])
    let history = try await priorEngine.recoveryRecords()
    if [.available(catalogVersion: 3), .available(catalogVersion: 4)].contains(history.readiness) {
        #expect(await priorEngine.upgradeSelectionGroupHistory().status == .succeeded)
    }
    func group(_ folder: URL, using engine: RecoverableFileOperations) async throws -> (SelectionGroupResult, original: URL, grouped: URL) {
        let original = folder.appendingPathComponent("Member.txt")
        try Data("member data".utf8).write(to: original, options: .withoutOverwriting)
        let selected = try await engine.observeSelection([original], preventingMaterialization: true)
        let plan = try await engine.prepareSelectionGroup(selection: selected, name: "Group")
        let result = await engine.performSelectionGroup(plan)
        #expect(result.state == .grouped && result.status == .succeeded)
        return (result, original, plan.destination.appendingPathComponent(original.lastPathComponent))
    }
    let (prior, priorSource, _) = try await group(previous, using: priorEngine)
    let priorID = try #require(prior.recordID)
    #expect(prior.knownLocations.contains { $0.deletingLastPathComponent() == previous && $0.lastPathComponent.hasPrefix(".mac-explorer-selection-") })

    var hooks = RecoveryHooks()
    hooks.selectionGroup.trash = { source in
        let output = trash.appendingPathComponent(source.lastPathComponent)
        try FileManager().moveItem(at: source, to: output)
        return .init(url: output)
    }
    let engine = RecoverableFileOperations(journalDirectory: journal, hooks: hooks, protecting: [state], prefersPrivateTransferStorage: true)
    let (result, source, grouped) = try await group(local, using: engine)
    let id = try #require(result.recordID)
    let area = try #require(result.knownLocations.first { $0.lastPathComponent.hasPrefix(".mac-explorer-selection-") })
    #expect(area.deletingLastPathComponent() == privateRoot)
    #expect(try FileManager().contentsOfDirectory(atPath: local.path) == ["Group"])
    #expect(try Data(contentsOf: grouped) == Data("member data".utf8))

    let inherited = fixture.root.appendingPathComponent("Group Inheritance", isDirectory: true)
    try FileManager().createDirectory(at: inherited, withIntermediateDirectories: false)
    try #require(chmod(inherited.path, 0o2700) == 0)
    let (inheritingResult, _, _) = try await group(inherited, using: engine)
    #expect(inheritingResult.knownLocations.contains {
        $0.deletingLastPathComponent() == inherited && $0.lastPathComponent.hasPrefix(".mac-explorer-selection-")
    })

    let cold = RecoverableFileOperations(journalDirectory: journal, hooks: hooks, protecting: [state], prefersPrivateTransferStorage: true)
    let unmodified = try await cold.inspectSelectionGroup(recordID: id)
    #expect(unmodified.canUndo && unmodified.requiredAccessRoots == [local])
    let displaced = state.appendingPathComponent("Displaced Private Root")
    try FileManager().moveItem(at: privateRoot, to: displaced)
    try FileManager().createDirectory(at: privateRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let changed = try await cold.inspectSelectionGroup(recordID: id)
    #expect(!changed.canUndo && changed.problem != nil)
    #expect(await cold.undoSelectionGroup(unmodified).status != .succeeded)
    #expect(try Data(contentsOf: grouped) == Data("member data".utf8))
    try FileManager().removeItem(at: privateRoot)
    try FileManager().moveItem(at: displaced, to: privateRoot)

    let restored = await cold.undoSelectionGroup(try await cold.inspectSelectionGroup(recordID: id))
    #expect(restored.state == .undone && restored.status == .succeeded)
    #expect(try FileManager().contentsOfDirectory(atPath: local.path) == ["Member.txt"])
    #expect(try Data(contentsOf: source) == Data("member data".utf8))
    let retained = try await cold.retentionRecord(recordID: id)
    #expect(retained.canCleanup && retained.areas.map(\.url) == [area])
    #expect(await cold.cleanupRecovery(recordID: id).result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: area.path))
    #expect(FileManager().fileExists(atPath: trash.appendingPathComponent(area.lastPathComponent).path))

    let olderUndo = await cold.undoSelectionGroup(try await cold.inspectSelectionGroup(recordID: priorID))
    #expect(olderUndo.state == .undone && olderUndo.status == .succeeded)
    #expect(try Data(contentsOf: priorSource) == Data("member data".utf8))
}

@Test func nameRenameUsesVersionedNamespaceGuardAndKeepsFileEdits() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file()
    let result = await f.service().perform(.rename(source: source, name: "after.txt"))
    #expect(result.result.disposition == .succeeded)
    let id = try #require(result.recordID), record = try f.record(id)
    #expect(record.version == 4 && record.nameRename?.phase == .forwardApplied)
    #expect(record.steps.isEmpty && record.areas.isEmpty && record.trashIntents.isEmpty)
    #expect(try f.sql("PRAGMA user_version") == [3])
    let target = f.root.appendingPathComponent("after.txt")
    let handle = try FileHandle(forWritingTo: target)
    try handle.truncate(atOffset: 0); try handle.write(contentsOf: Data("edited after Rename".utf8)); try handle.close()
    let metadata = Data("edited metadata".utf8)
    #expect(metadata.withUnsafeBytes { setxattr(target.path, "com.macexplorer.rename-test", $0.baseAddress, $0.count, 0, 0) } == 0)
    #expect(chmod(target.path, 0o640) == 0)
    let summary = try await f.service().recoveryRecords().records.first
    #expect(summary?.canUndo == true && summary?.operation == "Rename (keeps edits)")
    #expect(await f.service().undo(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: source) == Data("edited after Rename".utf8))
    var attributes = stat(); #expect(lstat(source.path, &attributes) == 0 && attributes.st_mode & 0o777 == 0o640)
    var savedMetadata = Data(count: metadata.count)
    #expect(savedMetadata.withUnsafeMutableBytes { getxattr(source.path, "com.macexplorer.rename-test", $0.baseAddress, $0.count, 0, 0) } == metadata.count)
    #expect(savedMetadata == metadata)
    #expect(try f.record(id).nameRename?.phase == .reversed)
    #expect(try await f.service().retentionRecord(recordID: id).canCleanup == false)
}

@Test(arguments: [("README", "Readme"), ("Étude.txt", "étude.txt"), ("A\u{30a}.txt", "a\u{30a}.txt"), ("é.txt", "e\u{301}.txt")])
func nameRenameCaseAndNormalizationHaveExactStoredSpelling(names: (String, String)) async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file(names.0)
    let result = await f.service().perform(.rename(source: source, name: names.1))
    #expect(result.result.disposition == .succeeded)
    let id = try #require(result.recordID)
    let anchor = try DirectoryAnchor(f.root)
    #expect(try NativeRenameEntry.observe(parent: anchor, name: names.0).nameBytes == Data(names.1.utf8))
    #expect(await f.service().undo(recordID: id).result.disposition == .succeeded)
    #expect(try NativeRenameEntry.observe(parent: anchor, name: names.1).nameBytes == Data(names.0.utf8))
}

@Test func nameRenameNoopHasNoJournalOrUndo() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file()
    let result = await f.service().perform(.rename(source: source, name: "before.txt"))
    #expect(result.result.disposition == .succeeded && result.recordID == nil)
    #expect(!FileManager().fileExists(atPath: f.journal.path))
}

@Test func nameRenameFolderUndoKeepsCurrentChildren() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = f.root.appendingPathComponent("Folder")
    try FileManager().createDirectory(at: source, withIntermediateDirectories: false)
    try Data("old".utf8).write(to: source.appendingPathComponent("old"))
    let result = await f.service().perform(.rename(source: source, name: "folder"))
    #expect(result.result.disposition == .succeeded)
    let target = f.root.appendingPathComponent("folder")
    try FileManager().removeItem(at: target.appendingPathComponent("old"))
    try Data("new".utf8).write(to: target.appendingPathComponent("new"))
    #expect(await f.service().undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
    #expect(try FileManager().contentsOfDirectory(atPath: source.path) == ["new"])
}

@Test func nameRenameDoesNotFollowDanglingSymlink() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = f.root.appendingPathComponent("Link")
    #expect(symlink("missing-generated-target", source.path) == 0)
    let result = await f.service().perform(.rename(source: source, name: "link"))
    #expect(result.result.disposition == .succeeded)
    let recordID = try #require(result.recordID)
    #expect(try f.record(recordID).nameRename?.entry.identity.type == S_IFLNK)
    #expect(await f.service().undo(recordID: recordID).result.disposition == .succeeded)
    #expect(try FileManager().destinationOfSymbolicLink(atPath: source.path) == "missing-generated-target")
}

@Test func nameRenameRejectsDistinctHardLinkAndTopologyChange() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file()
    let other = f.root.appendingPathComponent("other.txt")
    #expect(link(source.path, other.path) == 0)
    let conflict = await f.service().perform(.rename(source: source, name: "other.txt"))
    #expect(conflict.result.items.first?.status == .failed(.conflict) && conflict.recordID == nil)
    let renamed = await f.service().perform(.rename(source: source, name: "after.txt"))
    #expect(renamed.result.disposition == .succeeded)
    #expect(unlink(other.path) == 0)
    #expect(await f.service().undo(recordID: try #require(renamed.recordID)).result.disposition == .failed)
    #expect(try Data(contentsOf: f.root.appendingPathComponent("after.txt")) == Data("original".utf8))
}

@Test func nameRenameRejectsSafeSaveWithCopiedBirthtime() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file()
    let renamed = await f.service().perform(.rename(source: source, name: "after.txt"))
    let id = try #require(renamed.recordID), target = f.root.appendingPathComponent("after.txt")
    var before = stat(); #expect(lstat(target.path, &before) == 0)
    let replacement = try f.file("replacement", bytes: Data("replacement".utf8))
    let fd = open(replacement.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC); defer { if fd >= 0 { close(fd) } }
    #expect(fd >= 0)
    var attrs = attrlist(); attrs.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT); attrs.commonattr = UInt32(ATTR_CMN_CRTIME)
    #expect(fsetattrlist(fd, &attrs, &before.st_birthtimespec, MemoryLayout<timespec>.size, 0) == 0)
    #expect(rename(replacement.path, target.path) == 0)
    #expect(await f.service().undo(recordID: id).result.disposition == .failed)
    #expect(try Data(contentsOf: target) == Data("replacement".utf8))
    #expect(!FileManager().fileExists(atPath: source.path))
}

@Test func nameRenameRevalidatesSourceAfterDurableIntent() throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file(), backup = f.root.appendingPathComponent("original-backup")
    let service = f.service(RecoveryHooks(beforeExclusiveRename: { _, _ in
        try FileManager().moveItem(at: source, to: backup)
        try Data("replacement".utf8).write(to: source, options: .withoutOverwriting)
    }))
    let result = try #require(service.sameParentRename(source: source, name: "after.txt", observing: nil, cancellation: OperationCancellation()))
    #expect(result.result.disposition == .failed)
    #expect(try Data(contentsOf: source) == Data("replacement".utf8))
    #expect(try Data(contentsOf: backup) == Data("original".utf8))
    #expect(!FileManager().fileExists(atPath: f.root.appendingPathComponent("after.txt").path))
}

@Test(arguments: [false, true])
func nameRenameSettlesLateOccupiedNameWithOriginalStillInPlace(atExclusiveCall: Bool) async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file()
    let occupied = f.root.appendingPathComponent("occupied.txt")
    let occupant = Data("independent item".utf8)
    var hooks = RecoveryHooks()
    if atExclusiveCall {
        hooks.beforeRename = { try! occupant.write(to: occupied, options: .withoutOverwriting) }
    } else {
        hooks.beforeExclusiveRename = { _, _ in try occupant.write(to: occupied, options: .withoutOverwriting) }
    }
    let result = await f.service(hooks).perform(.rename(source: source, name: occupied.lastPathComponent))
    #expect(result.result.items.first?.status == .failed(.conflict))
    #expect(result.result.items.first?.recoveryURLs == [] && result.transferIsSettled)
    #expect(try Data(contentsOf: source) == Data("original".utf8))
    #expect(try Data(contentsOf: occupied) == occupant)
    let id = try #require(result.recordID)
    let cold = f.service()
    let history = try await cold.inspectExistingHistory()
    let entry = try #require(history.records.first(where: { $0.id == id }))
    #expect(history.unfinishedCount == 0)
    #expect(entry.state == "undone" && entry.renameRefusedBeforePublication && !entry.canRecover && !entry.canUndo)
    #expect(try f.record(id).nameRename?.phase == .notApplied)
    let refused = await cold.perform(.rename(source: source, name: occupied.lastPathComponent))
    #expect(refused.result.items.first?.status == .failed(.conflict) && refused.transferIsSettled && refused.recordID == nil)
    #expect(try await cold.inspectExistingHistory().records.map(\.id) == [id])
}

@Test func nameRenameKeepsAConflictAfterPublicationInReview() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file()
    let target = f.root.appendingPathComponent("target.txt")
    let hooks = RecoveryHooks(beforeSync: { _ in throw FileOperationFailure.conflict })
    let result = await f.service(hooks).perform(.rename(source: source, name: target.lastPathComponent))
    #expect(result.result.items.first?.status == .failed(.recoveryUncertain) && !result.transferIsSettled)
    #expect(!FileManager.default.fileExists(atPath: source.path))
    #expect(try Data(contentsOf: target) == Data("original".utf8))
    let history = try await f.service().inspectExistingHistory()
    let id = try #require(result.recordID)
    let entry = try #require(history.records.first(where: { $0.id == id }))
    #expect(history.unfinishedCount == 1)
    #expect(entry.state == "needsReview" && !entry.renameRefusedBeforePublication && entry.canRecover)
}

@Test func nameRenameCancellationBeforeAndAfterMutation() async throws {
    for afterMutation in [false, true] {
        let f = try NameRenameFixture(); defer { f.remove() }
        let source = try f.file(), cancellation = OperationCancellation()
        var hooks = RecoveryHooks()
        if afterMutation { hooks.afterRename = { cancellation.cancel() } }
        else { hooks.afterIntent = { cancellation.cancel() } }
        let result = try #require(f.service(hooks).sameParentRename(source: source, name: "after.txt", observing: nil, cancellation: cancellation))
        #expect(result.result.cancellationRequested)
        let record = try f.record(#require(result.recordID))
        if afterMutation {
            #expect(result.result.disposition == .succeeded && record.state == "committed")
            #expect(!FileManager().fileExists(atPath: source.path))
        } else {
            #expect(result.result.disposition == .cancelled && result.transferIsSettled && record.state == "undone"
                && record.nameRename?.phase == .notApplied)
            #expect(FileManager().fileExists(atPath: source.path))
            #expect(!FileManager().fileExists(atPath: f.root.appendingPathComponent("after.txt").path))
            let history = try await f.service().inspectExistingHistory()
            #expect(history.unfinishedCount == 0)
            #expect(history.records.first?.renameStoppedBeforePublication == true
                && history.records.first?.canRecover == false && history.records.first?.locationCheck == nil)
        }
    }
}

@Test func nameRenameSyncFailureReopensAndRecoversCaseOnlyAfterEdit() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file("Case.txt")
    let failed = await f.service(RecoveryHooks(beforeSync: { _ in throw FileOperationFailure.ioFailure })).perform(.rename(source: source, name: "case.txt"))
    #expect(failed.result.disposition == .failed)
    let id = try #require(failed.recordID), record = try f.record(id)
    #expect(record.nameRename?.phase == .forwardIntent && record.state == "needsReview")
    let handle = try FileHandle(forWritingTo: f.root.appendingPathComponent("case.txt"))
    try handle.truncate(atOffset: 0); try handle.write(contentsOf: Data("edited".utf8)); try handle.close()
    #expect(try await f.service().recoveryRecords().records.first?.canRecover == true)
    #expect(await f.service().recover(recordID: id).result.disposition == .succeeded)
    #expect(try NativeRenameEntry.observe(parent: DirectoryAnchor(f.root), name: "case.txt").nameBytes == Data("Case.txt".utf8))
    #expect(try Data(contentsOf: source) == Data("edited".utf8))
}

private enum InterruptedRenameLocation: String, CaseIterable, Sendable { case refusedBeforeCall, published, differentSpelling }

@Test(arguments: InterruptedRenameLocation.allCases)
private func interruptedRenameChecksRecordedNamesWithoutChangingHistory(scenario: InterruptedRenameLocation) async throws {
    let fixture = try NameRenameFixture()
    defer { fixture.remove() }
    let parent = fixture.root.appendingPathComponent("Generated Folder", isDirectory: true)
    let source = parent.appendingPathComponent("Before.txt")
    let target = parent.appendingPathComponent(scenario == .differentSpelling ? "before.txt" : "After.txt")
    let original = Data("original".utf8), occupant = Data("unrelated".utf8)
    try FileManager().createDirectory(at: parent, withIntermediateDirectories: false)
    try original.write(to: source, options: .withoutOverwriting)
    let resolvesOtherSpelling = scenario == .differentSpelling && FileManager.default.fileExists(atPath: target.path)

    var hooks = RecoveryHooks()
    if scenario == .refusedBeforeCall {
        hooks.beforeExclusiveRename = { _, _ in
            try occupant.write(to: target, options: .withoutOverwriting)
            throw FileOperationFailure.ioFailure
        }
    } else {
        hooks.beforeSync = { _ in throw FileOperationFailure.ioFailure }
    }
    let interrupted = await fixture.service(hooks).perform(.rename(source: source, name: target.lastPathComponent))
    let recordID = try #require(interrupted.recordID)
    let engine = fixture.service()
    let before = try await engine.inspectExistingHistory()
    let row = try #require(before.records.first(where: { $0.id == recordID }))
    let request = try #require(row.locationCheck)
    let checked = try await engine.checkRecoveryLocations(request)
    #expect(checked.from.url == source && checked.to.url == target)
    #expect(!checked.from.isRecoveryStorage && !checked.to.isRecoveryStorage)
    let oldStatus: OperationRecoveryLocationReport.Location.Status = if scenario == .refusedBeforeCall { .recordedItem }
        else if resolvesOtherSpelling { .recordedItemAtAnotherSpelling }
        else { .vacant }
    #expect(checked.from.status == oldStatus)
    #expect(checked.to.status == (scenario == .refusedBeforeCall ? .differentItem : .recordedItem))
    #expect(try Data(contentsOf: target) == (scenario == .refusedBeforeCall ? occupant : original))
    if scenario == .refusedBeforeCall { #expect(try Data(contentsOf: source) == original) }
    else {
        let handle = try FileHandle(forWritingTo: target)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("changed in place".utf8))
        try handle.close()
        #expect(try await engine.checkRecoveryLocations(request).to.status == .recordedItemWithChangedMetadata)
    }

    try FileManager().moveItem(at: parent, to: fixture.root.appendingPathComponent("Previous Folder"))
    try FileManager().createDirectory(at: parent, withIntermediateDirectories: false)
    let replaced = try await engine.checkRecoveryLocations(request)
    #expect(replaced.from.status == .unavailable && replaced.to.status == .unavailable)
    let after = try await engine.inspectExistingHistory()
    #expect(after.unfinishedCount == before.unfinishedCount)
    #expect(after.records.first(where: { $0.id == recordID })?.locationCheck == request)
    let stale = OperationRecoveryLocationRequest(recordID: recordID, owner: request.owner, revision: request.revision + 1)
    await #expect(throws: FileOperationFailure.sourceChanged) { try await engine.checkRecoveryLocations(stale) }
}

private enum CompletedRenameReviewCase: CaseIterable, Sendable { case exact, caseOnly, edited, replaced, occupied, chosenSyncFolder }

@Test(arguments: CompletedRenameReviewCase.allCases)
private func keepsTheCheckedNewNameWithoutRepeatingRename(_ scenario: CompletedRenameReviewCase) async throws {
    let fixture = try NameRenameFixture()
    defer { fixture.remove() }
    let source = try fixture.file("Before.txt")
    let target = fixture.root.appendingPathComponent(scenario == .caseOnly ? "before.txt" : "After.txt")
    let interrupted = await fixture.service(RecoveryHooks(beforeSync: { _ in throw FileOperationFailure.ioFailure }))
        .perform(.rename(source: source, name: target.lastPathComponent))
    let id = try #require(interrupted.recordID)
    let cold = fixture.service()
    let before = try await cold.inspectExistingHistory()
    let request = try #require(before.records.first { $0.id == id }?.locationCheck)
    #expect(try await cold.checkRecoveryLocations(request).verification == .keepNewName)

    let original = Data("original".utf8), update = Data("Edited after Rename".utf8), canary = Data("Separate item".utf8)
    if scenario == .edited {
        let handle = try FileHandle(forWritingTo: target)
        try handle.truncate(atOffset: 0); try handle.write(contentsOf: update); try handle.close()
        #expect(try await cold.checkRecoveryLocations(request).to.status == .recordedItemWithChangedMetadata)
    } else if scenario == .replaced {
        try FileManager.default.moveItem(at: target, to: fixture.root.appendingPathComponent("Unrelated location.txt"))
        try original.write(to: target, options: .withoutOverwriting)
        #expect(try await cold.checkRecoveryLocations(request).verification == nil)
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await cold.verifyCompletedRecoveryRename(request, excluding: [])
        }
    } else if scenario == .occupied {
        try canary.write(to: source, options: .withoutOverwriting)
        #expect(try await cold.checkRecoveryLocations(request).verification == nil)
        await #expect(throws: FileOperationFailure.conflict) {
            try await cold.verifyCompletedRecoveryRename(request, excluding: [])
        }
        #expect(try Data(contentsOf: source) == canary)
    } else if scenario == .chosenSyncFolder {
        await #expect(throws: FileOperationFailure.cloudRenameUnsupported) {
            try await cold.verifyCompletedRecoveryRename(request, excluding: [fixture.root])
        }
    }

    let bytes = scenario == .edited ? update : original
    #expect(try Data(contentsOf: target) == bytes)
    if [.replaced, .occupied, .chosenSyncFolder].contains(scenario) {
        #expect(try await cold.inspectExistingHistory().records.first { $0.id == id }?.locationCheck == request)
        return
    }
    try await cold.verifyCompletedRecoveryRename(request, excluding: [])
    let recorded = try await cold.inspectExistingHistory()
    #expect(recorded.unfinishedCount == 0 && recorded.records.contains { $0.id == id && $0.state == "committed" && $0.canUndo })
    #expect(try NativeRenameEntry.observe(parent: DirectoryAnchor(fixture.root), name: target.lastPathComponent).nameBytes
        == Data(target.lastPathComponent.utf8) && Data(contentsOf: target) == bytes)
    await #expect(throws: FileOperationFailure.sourceChanged) { try await cold.verifyCompletedRecoveryRename(request, excluding: []) }
    #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
    #expect(try NativeRenameEntry.observe(parent: DirectoryAnchor(fixture.root), name: source.lastPathComponent).nameBytes
        == Data(source.lastPathComponent.utf8) && Data(contentsOf: source) == bytes)
}

@Test(arguments: CompletedRenameReviewCase.allCases)
private func keepsTheCheckedOriginalNameWithoutMovingIt(_ scenario: CompletedRenameReviewCase) async throws {
    let fixture = try NameRenameFixture()
    defer { fixture.remove() }
    let source = try fixture.file("Before.txt")
    let target = fixture.root.appendingPathComponent(scenario == .caseOnly ? "before.txt" : "After.txt")
    let interrupted = await fixture.service(RecoveryHooks(beforeExclusiveRename: { _, _ in throw FileOperationFailure.ioFailure }))
        .perform(.rename(source: source, name: target.lastPathComponent))
    let id = try #require(interrupted.recordID)
    let cold = fixture.service()
    let before = try await cold.inspectExistingHistory()
    let request = try #require(before.records.first { $0.id == id }?.locationCheck)
    #expect(try await cold.checkRecoveryLocations(request).verification == .keepOriginalName)

    let original = Data("original".utf8), edited = Data("Edited in place".utf8), occupant = Data("Other item".utf8)
    var expectedFailure: FileOperationFailure?
    var cloudRoots: [URL] = []
    switch scenario {
    case .edited:
        let handle = try FileHandle(forWritingTo: source)
        try handle.truncate(atOffset: 0); try handle.write(contentsOf: edited); try handle.close()
        #expect(try await cold.checkRecoveryLocations(request).from.status == .recordedItemWithChangedMetadata)
    case .replaced:
        try FileManager.default.moveItem(at: source, to: fixture.root.appendingPathComponent("Old occupant.txt"))
        try original.write(to: source, options: .withoutOverwriting)
        expectedFailure = .sourceChanged
    case .occupied:
        try occupant.write(to: target, options: .withoutOverwriting)
        expectedFailure = .conflict
    case .chosenSyncFolder:
        cloudRoots = [fixture.root]
        expectedFailure = .cloudRenameUnsupported
    case .caseOnly, .exact:
        break
    }
    if let expectedFailure {
        if scenario != .chosenSyncFolder { #expect(try await cold.checkRecoveryLocations(request).verification == nil) }
        await #expect(throws: expectedFailure) {
            try await cold.verifyCompletedRecoveryRename(request, keepingOriginalName: true, excluding: cloudRoots)
        }
        #expect(try await cold.inspectExistingHistory().records.first { $0.id == id }?.locationCheck == request)
        #expect(try Data(contentsOf: source) == original)
        if scenario == .occupied { #expect(try Data(contentsOf: target) == occupant) }
        return
    }

    try await cold.verifyCompletedRecoveryRename(request, keepingOriginalName: true, excluding: [])
    let history = try await fixture.service().inspectExistingHistory()
    let row = try #require(history.records.first { $0.id == id })
    #expect(history.unfinishedCount == 0 && row.renameOriginalNameVerified && !row.canUndo && !row.canRecover && row.locationCheck == nil)
    #expect(try NativeRenameEntry.observe(parent: DirectoryAnchor(fixture.root), name: source.lastPathComponent).nameBytes == Data("Before.txt".utf8))
    #expect(try Data(contentsOf: source) == (scenario == .edited ? edited : original))
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await cold.verifyCompletedRecoveryRename(request, keepingOriginalName: true, excluding: [])
    }
}

@Test func nameRenameLegacyRecordStillRefusesEditedContents() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file(), target = f.root.appendingPathComponent("after.txt")
    let parent = try DirectoryAnchor(f.root), before = try verifiedTree(source, cancellation: OperationCancellation())
    try exclusiveRename(from: parent.fd, name: source.lastPathComponent, to: parent.fd, name: target.lastPathComponent)
    let id: UUID
    do {
        let journal = try OperationJournal(f.journal)
        var old = JournalRecord(version: 1, owner: journal.owner, id: UUID(), operation: "Rename")
        old.steps = [JournalStep(source: source, destination: target, sourceParent: parent.identity, destinationParent: parent.identity, before: before, after: before)]
        old.state = "committed"; old.locations = [source, target]; id = old.id
        try journal.saveSnapshot(&old)
    }
    try Data("changed".utf8).write(to: target)
    #expect(try await f.service().recoveryRecords().records.first?.operation == "Rename (unchanged contents required)")
    #expect(await f.service().undo(recordID: id).result.disposition == .failed)
}

@Test func nameRenameCatalogUpgradeIsAtomicAndPreservesLegacyPayload() throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let id: UUID, bytes: Data
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    do {
        let journal = try OperationJournal(f.journal)
        var old = JournalRecord(version: 1, owner: journal.owner, id: UUID(), operation: "Copy")
        old.state = "committed"; id = old.id; try journal.saveSnapshot(&old)
        bytes = try encoder.encode(journal.inspectRecord(id))
    }
    _ = try f.sql("UPDATE metadata SET value='2' WHERE key='version'"); _ = try f.sql("PRAGMA user_version=2")
    do {
        let rejected = try OperationJournal(f.journal, hooks: JournalStorageHooks(beforeCatalogUpgradeCommit: { throw FileOperationFailure.ioFailure }))
        #expect(try rejected.inspect().records.isEmpty)
        #expect(throws: FileOperationFailure.ioFailure) { try rejected.validateWritableCatalog() }
    }
    #expect(try f.sql("PRAGMA user_version") == [2])
    #expect(try f.sql("SELECT CAST(value AS INTEGER) FROM metadata WHERE key='version'") == [2])
    do {
        let upgraded = try OperationJournal(f.journal)
        #expect(try encoder.encode(upgraded.inspectRecord(id)) == bytes)
    }
    #expect(try f.sql("PRAGMA user_version") == [3])
    #expect(try f.sql("SELECT CAST(value AS INTEGER) FROM metadata WHERE key='version'") == [3])
}

@Test func nameRenameCatalogUpgradeUnknownAcknowledgementStaysUpgraded() throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    do { _ = try OperationJournal(f.journal) }
    _ = try f.sql("UPDATE metadata SET value='2' WHERE key='version'"); _ = try f.sql("PRAGMA user_version=2")
    do {
        let uncertain = try OperationJournal(f.journal, hooks: JournalStorageHooks(afterCatalogUpgradeCommit: { throw FileOperationFailure.ioFailure }))
        #expect(throws: FileOperationFailure.ioFailure) { try uncertain.validateWritableCatalog() }
    }
    #expect(try f.sql("PRAGMA user_version") == [3])
    #expect(try OperationJournal(f.journal).inspect().refused.isEmpty)
}

@Test(arguments: ["checksum", "semantics", "new-record"])
func nameRenameCatalogUpgradeValidatesLegacyRecordsBeforeWriting(damage: String) async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    if damage == "new-record" {
        _ = await f.service().perform(.rename(source: try f.file(), name: "after.txt"))
    } else {
        let result = await f.service().perform(.createFolder(parent: f.root, name: "folder"))
        #expect(result.result.disposition == .succeeded)
        if damage == "checksum" { _ = try f.sql("UPDATE locations SET checksum='invalid' WHERE ordinal=0") }
        else {
            let payload = try JSONEncoder().encode(URL(string: "https://generated.invalid/not-a-local-location")!)
            let hex = payload.map { String(format: "%02x", $0) }.joined()
            let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            _ = try f.sql("UPDATE jobs SET bytes=bytes+\(payload.count)-(SELECT length(payload) FROM locations WHERE job=jobs.id AND ordinal=0)")
            _ = try f.sql("UPDATE locations SET payload=X'\(hex)',checksum='\(digest)' WHERE ordinal=0")
        }
    }
    _ = try f.sql("UPDATE metadata SET value='2' WHERE key='version'"); _ = try f.sql("PRAGMA user_version=2")
    let database = f.journal.appendingPathComponent(SQLiteJournalStore.name)
    let before = try Data(contentsOf: database)
    do {
        let refused = try OperationJournal(f.journal)
        let listing = try refused.inspect()
        #expect(listing.records.isEmpty && !listing.refused.isEmpty)
        #expect(throws: (any Error).self) { try refused.validateWritableCatalog() }
    }
    #expect(try f.sql("PRAGMA user_version") == [2])
    #expect(try f.sql("SELECT CAST(value AS INTEGER) FROM metadata WHERE key='version'") == [2])
    #expect(try Data(contentsOf: database) == before)
}

@Test func nameRenameRequiresSourceInProvidedSelection() throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file(), parent = try DirectoryAnchor(f.root)
    let selections = [FileOperationSelection(urls: [], identities: []),
                      FileOperationSelection(urls: [f.root], identities: [parent.identity])]
    for selection in selections {
        let result = try #require(f.service().sameParentRename(source: source, name: "after.txt", observing: selection, cancellation: OperationCancellation()))
        #expect(result.result.items.first?.status == .failed(.invalidRequest) && result.recordID == nil)
        #expect(FileManager().fileExists(atPath: source.path))
    }
    let observed = try EntrySnapshot(parent: parent.fd, name: source.lastPathComponent)
    let handle = try FileHandle(forWritingTo: source)
    try handle.write(contentsOf: Data("different generated bytes".utf8)); try handle.close()
    let result = try #require(f.service().sameParentRename(source: source, name: "after.txt", observing: FileOperationSelection(urls: [source], identities: [observed]), cancellation: OperationCancellation()))
    #expect(result.result.items.first?.status == .failed(.sourceChanged) && result.recordID == nil)
}

private final class RenameSaveCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
}

@Test(arguments: [1, 2, 3, 4]) func nameRenameFailedSavePreservesLastDurableState(save: Int) async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file(), counter = RenameSaveCounter()
    let hooks = RecoveryHooks(journalHooks: JournalStorageHooks(beforeSaveCommit: {
        if counter.next() >= save { throw FileOperationFailure.outOfSpace }
    }))
    let result = await f.service(hooks).perform(.rename(source: source, name: "after.txt"))
    #expect(result.result.disposition == .failed)
    let summaries = try await f.service().recoveryRecords()
    #expect(summaries.refusedEntries.isEmpty)
    if save == 1 { #expect(summaries.records.isEmpty && result.recordID == nil) }
    else {
        let id = try #require(summaries.records.first?.id)
        #expect(await f.service().recover(recordID: id).result.disposition == .succeeded)
    }
    #expect(try Data(contentsOf: source) == Data("original".utf8))
    #expect(!FileManager().fileExists(atPath: f.root.appendingPathComponent("after.txt").path))
}

@Test(arguments: [1, 2, 3, 4]) func nameRenameUnknownSaveAcknowledgementReopensAuthoritativeState(save: Int) async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file(), counter = RenameSaveCounter()
    let hooks = RecoveryHooks(journalHooks: JournalStorageHooks(afterSaveCommit: {
        if counter.next() == save { throw FileOperationFailure.ioFailure }
    }))
    let result = await f.service(hooks).perform(.rename(source: source, name: "after.txt"))
    #expect(result.result.disposition == .failed)
    let id = try #require(result.recordID)
    #expect(await f.service().recover(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: source) == Data("original".utf8))
}

@Test func nameRenameDoesNotTraverseFolderAndUnreadableFileFailsClosed() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let folder = f.root.appendingPathComponent("Folder")
    try FileManager().createDirectory(at: folder, withIntermediateDirectories: false)
    let fifo = folder.appendingPathComponent("unreadable-special-child")
    #expect(mkfifo(fifo.path, 0o000) == 0)
    let renamed = await f.service().perform(.rename(source: folder, name: "folder"))
    #expect(renamed.result.disposition == .succeeded)
    #expect(await f.service().undo(recordID: try #require(renamed.recordID)).result.disposition == .succeeded)
    let file = try f.file()
    #expect(chmod(file.path, 0o000) == 0)
    let result = await f.service().perform(.rename(source: file, name: "after.txt"))
    #expect(result.result.items.first?.status == .failed(.accessDenied))
    #expect(result.recordID == nil && FileManager().fileExists(atPath: file.path))
}

@Test func nameRenameRefusesOccupiedUndoNameAndChangedParent() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file()
    let result = await f.service().perform(.rename(source: source, name: "after.txt"))
    _ = try f.file(bytes: Data("new occupant".utf8))
    let undo = await f.service().undo(recordID: try #require(result.recordID))
    #expect(undo.result.items.first?.status == .failed(.conflict))
    #expect(try Data(contentsOf: source) == Data("new occupant".utf8))
    let parent = f.root.appendingPathComponent("scope"), held = f.root.appendingPathComponent("held-scope")
    try FileManager().createDirectory(at: parent, withIntermediateDirectories: false)
    let child = parent.appendingPathComponent("child")
    try Data("child".utf8).write(to: child)
    let hooks = RecoveryHooks(beforeSync: { _ in
        try FileManager().moveItem(at: parent, to: held)
        try FileManager().createDirectory(at: parent, withIntermediateDirectories: false)
    })
    let movedParent = await f.service(hooks).perform(.rename(source: child, name: "renamed"))
    #expect(movedParent.result.disposition == .failed)
    #expect(try Data(contentsOf: held.appendingPathComponent("renamed")) == Data("child".utf8))
    #expect(try FileManager().contentsOfDirectory(atPath: parent.path).isEmpty)
    #expect(movedParent.result.items.flatMap(\.recoveryURLs).contains(held.appendingPathComponent("renamed")))
}

@Test func nameRenameUndoReportsMovedParentAfterMutation() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let parent = f.root.appendingPathComponent("scope"), held = f.root.appendingPathComponent("held-scope")
    try FileManager().createDirectory(at: parent, withIntermediateDirectories: false)
    let child = parent.appendingPathComponent("child")
    try Data("child".utf8).write(to: child)
    let forward = await f.service().perform(.rename(source: child, name: "renamed"))
    let hooks = RecoveryHooks(beforeSync: { _ in
        try FileManager().moveItem(at: parent, to: held)
        try FileManager().createDirectory(at: parent, withIntermediateDirectories: false)
    })
    let result = await f.service(hooks).undo(recordID: try #require(forward.recordID))
    #expect(result.result.disposition == .failed)
    #expect(try Data(contentsOf: held.appendingPathComponent("child")) == Data("child".utf8))
    #expect(try FileManager().contentsOfDirectory(atPath: parent.path).isEmpty)
    #expect(result.result.items.flatMap(\.recoveryURLs).contains(held.appendingPathComponent("child")))
    let forwardRecordID = try #require(forward.recordID)
    #expect(try f.record(forwardRecordID).locations.contains(held.appendingPathComponent("child")))
}

@Test func nameRenameRejectsMixedProtocolAndPhaseHeaders() async throws {
    let f = try NameRenameFixture(); defer { f.remove() }
    let source = try f.file()
    let result = await f.service().perform(.rename(source: source, name: "after.txt"))
    let record = try f.record(#require(result.recordID))
    var legacy = JournalRecord(version: 1, owner: record.owner, id: UUID(), operation: "Rename")
    legacy.nameRename = record.nameRename
    #expect(throws: FileOperationFailure.recoveryUncertain) { try OperationJournal.validate(legacy) }
    var wrongPhase = record; wrongPhase.state = "preparing"
    #expect(throws: FileOperationFailure.recoveryUncertain) { try OperationJournal.validate(wrongPhase) }
    var mixed = record
    let tree = try verifiedTree(f.root.appendingPathComponent("after.txt"), cancellation: OperationCancellation())
    mixed.steps = [JournalStep(source: source, destination: f.root.appendingPathComponent("after.txt"), sourceParent: tree.identity, destinationParent: tree.identity, before: tree)]
    #expect(throws: FileOperationFailure.recoveryUncertain) { try OperationJournal.validate(mixed) }
}
