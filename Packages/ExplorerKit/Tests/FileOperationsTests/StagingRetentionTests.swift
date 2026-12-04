import Darwin
import Foundation
@_spi(ApplicationOwnership) @testable import FileOperations
import Testing

private struct StageFixture: Sendable {
    let root: URL
    let source: URL
    let destination: URL
    let journal: URL
    let trash: URL
    let usesPrivateStorage: Bool
    init() throws {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/test-fixtures")
        guard base.resolvingSymlinksInPath() == base else { throw FileOperationFailure.invalidRequest }
        try FileManager().createDirectory(at: base, withIntermediateDirectories: true)
        root = base.appendingPathComponent("staging-" + UUID().uuidString)
        usesPrivateStorage = false
        source = root.appendingPathComponent("source"); destination = root.appendingPathComponent("destination")
        journal = root.appendingPathComponent("journal"); trash = root.appendingPathComponent("fixture-trash")
        for url in [root, source, destination, trash] {
            try FileManager().createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
    }
    init(workerRoot: URL, creating: Bool, privateStorage: Bool) throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let base = repository.appendingPathComponent(".build/test-fixtures")
        guard base.resolvingSymlinksInPath() == base, workerRoot.deletingLastPathComponent() == base,
              workerRoot.lastPathComponent.hasPrefix("staging-crash-"),
              UUID(uuidString: String(workerRoot.lastPathComponent.dropFirst("staging-crash-".count))) != nil else {
            throw FileOperationFailure.invalidRequest
        }
        root = workerRoot
        usesPrivateStorage = privateStorage
        source = root.appendingPathComponent("source"); destination = root.appendingPathComponent("destination")
        let state = privateStorage ? root.appendingPathComponent("app-state") : root
        journal = state.appendingPathComponent("journal"); trash = root.appendingPathComponent("fixture-trash")
        let marker = root.appendingPathComponent(".staging-crash-owned-v1")
        let ownership = "Mac Explorer owned staging crash fixture\n\(root.lastPathComponent)\n"
        let expected = Data((ownership + (privateStorage ? "Private staging\n" : "")).utf8)
        if creating {
            try FileManager().createDirectory(at: base, withIntermediateDirectories: true)
            for url in [root, source, destination, trash] {
                try FileManager().createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            if privateStorage {
                try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            try expected.write(to: marker, options: .withoutOverwriting)
        } else {
            guard root.resolvingSymlinksInPath() == root, try Data(contentsOf: marker) == expected else {
                throw FileOperationFailure.invalidRequest
            }
        }
    }
    func remove() { try? FileManager().removeItem(at: root) }
    func file(_ name: String = "file", in parent: URL? = nil) throws -> URL {
        let url = (parent ?? source).appendingPathComponent(name)
        try Data("complete fixture content".utf8).write(to: url, options: .withoutOverwriting)
        return url
    }
    func service(_ hooks: RecoveryHooks = RecoveryHooks()) -> RecoverableFileOperations {
        let targetDirectory = trash
        return RecoverableFileOperations(journalDirectory: journal, hooks: hooks,
            legacy: LocalFileOperations(trash: { url in
                let from = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
                let to = try DirectoryAnchor(targetDirectory, resolve: false)
                try exclusiveRename(from: from.fd, name: url.lastPathComponent, to: to.fd, name: url.lastPathComponent)
                return targetDirectory.appendingPathComponent(url.lastPathComponent)
            }), protecting: usesPrivateStorage ? [journal.deletingLastPathComponent()] : [],
            prefersPrivateTransferStorage: usesPrivateStorage)
    }
    func record(_ id: UUID) throws -> JournalRecord {
        try #require(try OperationJournal(journal).inspectRecord(id))
    }
    func staged(_ input: URL) async throws -> UUID {
        let gate = StageGate()
        let operation = service(RecoveryHooks(beforeCommit: { gate.block() }))
        let task = Task { await operation.perform(.copy(sources: [input], destinationDirectory: destination)) }
        await Task.detached { gate.waitUntilEntered() }.value
        task.cancel(); gate.release.signal()
        let result = await task.value
        #expect(result.result.cancellationRequested && result.transferIsSettled)
        #expect(result.continuation?.remainingSources == [input])
        return try #require(result.recordID)
    }
}

@Test func stagingVerifiedStoppedPayloadReopensAndCleansThroughTrash() async throws {
    let f = try StageFixture(); defer { f.remove() }
    let input = try f.file()
    let id = try await f.staged(input)
    let record = try f.record(id)
    #expect(record.areas.first?.stagingProof != nil)
    #expect(record.steps.isEmpty)
    let history = try await f.service().inspectExistingHistory()
    #expect(history.unfinishedCount == 0 && history.records.first?.transferStoppedBeforePublication == true)
    #expect(history.records.first?.canUndo == false)
    #expect(try await f.service().retentionRecord(recordID: id).canCleanup)
    #expect(await f.service().cleanupRecovery(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: input) == Data("complete fixture content".utf8))
    #expect(!FileManager().fileExists(atPath: f.destination.appendingPathComponent("file").path))
    #expect(try f.record(id).state == "cleaned")
}

@Test func registeredExternalStageIsQuietInColdHistoryWithoutAnAttachedDrive() async throws {
    let fixture = try StageFixture(); defer { fixture.remove() }
    let adjacentID = try await fixture.staged(fixture.file())
    let adjacent = try fixture.record(adjacentID)
    let original = try #require(adjacent.areas.first)
    let volume = try #require(adjacent.persistentVolumes?.binding(for: original.identity.device))
    let proof = try #require(original.stagingProof)
    try #require(proof.version == 2 && proof.stepCount == 0 && proof.nodeCount == 1)

    // Model the durable stage and private approval. The historical mount
    // name does not exist and inspection must not create or open it.
    let absentMount = fixture.root.appendingPathComponent("Unavailable Drive", isDirectory: true)
    let areaURL = absentMount.appendingPathComponent(ExternalCopyStorage.rootPrefix + adjacent.owner.uuidString, isDirectory: true)
        .appendingPathComponent(original.url.lastPathComponent, isDirectory: true)
    var pending = JournalRecord(version: 3, owner: adjacent.owner, id: UUID(), operation: "Copy",
        failureStage: JournalRecord.singlePrivateCopyStage, locations: [areaURL],
        areas: [.init(url: areaURL, identity: original.identity, stagingProof: proof)],
        persistentVolumes: adjacent.persistentVolumes)
    let approval = ExternalCopyStorage.Registration(owner: adjacent.owner, volumeID: volume.uuidValue,
        mountIdentity: try DirectoryAnchor(fixture.destination, resolve: false).identity, rootIdentity: original.identity)
    let registryName = "drive-\(volume.uuidValue.uuidString).json"
    let registry: URL
    do {
        let journal = try OperationJournal(fixture.journal)
        try journal.saveSnapshot(&pending)
        let storage = try #require(PrivateTransferStorage.prepare(for: journal.anchor, journal: journal,
            cloud: .init(chosenCloudRoots: [])))
        registry = storage.root.url.appendingPathComponent(registryName)
        try OperationJournal.writeExclusive(JSONEncoder().encode(approval), name: registryName, anchor: storage.root)
    }

    let cold = fixture.service()
    let history = try await cold.inspectExistingHistory()
    let summary = try #require(history.records.first { $0.id == pending.id })
    let attention = try await cold.inspectExistingHistory(page: .attention)
    #expect(history.unfinishedCountIsComplete && history.unfinishedCount == 0)
    #expect(summary.stagedCopyInterruptedBeforePublication && !summary.requiresReviewAttention)
    #expect(!summary.canUndo && !summary.canRecover && summary.locationCheck == nil)
    #expect(attention.records.isEmpty)
    #expect(!FileManager().fileExists(atPath: absentMount.path))

    try FileManager().removeItem(at: registry)
    let unresolved = try await cold.inspectExistingHistory(page: .attention)
    #expect(unresolved.unfinishedCount == 1 && unresolved.records.first?.id == pending.id)
    #expect(unresolved.records.first?.stagedCopyInterruptedBeforePublication == false)
    #expect(try fixture.record(pending.id).steps.isEmpty)
    #expect(!FileManager().fileExists(atPath: absentMount.path))
}

@Test func stagingUnsealedPartialWriteAndSyncFailureStayProtected() async throws {
    for failSync in [false, true] {
        let f = try StageFixture(); defer { f.remove() }
        let input = try f.file()
        var hooks = RecoveryHooks()
        if failSync { hooks.beforeSync = { _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) } }
        else {
            hooks.copyFaults = CopyFaultHooks(beforeNativeCopy: { _, destination in
                let bytes = Data("half".utf8)
                _ = bytes.withUnsafeBytes { Darwin.write(destination, $0.baseAddress, $0.count) }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
            })
        }
        let result = await f.service(hooks).perform(.copy(sources: [input], destinationDirectory: f.destination))
        let id = try #require(result.recordID)
        #expect(try f.record(id).areas.allSatisfy { $0.stagingProof == nil })
        #expect(try await f.service().retentionRecord(recordID: id).canCleanup == false)
        #expect(await f.service().cleanupRecovery(recordID: id).result.disposition == .failed)
        #expect(try Data(contentsOf: input) == Data("complete fixture content".utf8))
        #expect(try FileManager().contentsOfDirectory(atPath: f.trash.path).isEmpty)
    }
}

@Test func stagingEditedPayloadAndUnknownAreaChildRefuseCleanup() async throws {
    for unknownChild in [false, true] {
        let f = try StageFixture(); defer { f.remove() }
        let id = try await f.staged(f.file())
        let area = try #require(try f.record(id).areas.first)
        let target = area.url.appendingPathComponent(unknownChild ? "user-added" : "payload")
        try Data("user change".utf8).write(to: target)
        #expect(try await f.service().retentionRecord(recordID: id).canCleanup == false)
        #expect(await f.service().cleanupRecovery(recordID: id).result.disposition == .failed)
        #expect(try Data(contentsOf: target) == Data("user change".utf8))
        #expect(try FileManager().contentsOfDirectory(atPath: f.trash.path).isEmpty)
    }
}

@Test func stagingEqualContentSubstitutedDescendantFailsIdentityProof() async throws {
    let f = try StageFixture(); defer { f.remove() }
    let input = f.source.appendingPathComponent("tree", isDirectory: true)
    try FileManager().createDirectory(at: input, withIntermediateDirectories: false)
    _ = try f.file("leaf", in: input)
    let id = try await f.staged(input)
    let area = try #require(try f.record(id).areas.first)
    let proof = try #require(area.stagingProof)
    let payload = area.url.appendingPathComponent("payload")
    let leaf = payload.appendingPathComponent("leaf")
    var metadata = stat()
    #expect(lstat(payload.path, &metadata) == 0)
    let kept = f.root.appendingPathComponent("original-created-leaf")
    try FileManager().moveItem(at: leaf, to: kept)
    try FileManager().copyItem(at: kept, to: leaf)
    var times = [metadata.st_atimespec, metadata.st_mtimespec]
    #expect(utimensat(AT_FDCWD, payload.path, &times, AT_SYMLINK_NOFOLLOW) == 0)
    #expect(try verifiedTree(payload, cancellation: OperationCancellation()).digest == proof.payload.digest)
    #expect(try await f.service().retentionRecord(recordID: id).canCleanup == false)
    #expect(await f.service().cleanupRecovery(recordID: id).result.disposition == .failed)
    #expect(FileManager().fileExists(atPath: leaf.path))
}

@Test func stagingUnknownChildCannotBeAdoptedBeforeSeal() async throws {
    let f = try StageFixture(); defer { f.remove() }
    let input = f.source.appendingPathComponent("tree")
    try FileManager().createDirectory(at: input, withIntermediateDirectories: false)
    _ = try f.file("leaf", in: input)
    let hooks = RecoveryHooks(beforeSync: { payload in
        try Data("foreign".utf8).write(to: payload.appendingPathComponent("foreign"), options: .withoutOverwriting)
    })
    let result = await f.service(hooks).perform(.copy(sources: [input], destinationDirectory: f.destination))
    let id = try #require(result.recordID)
    #expect(try f.record(id).areas.first?.stagingProof == nil)
    #expect(try await f.service().retentionRecord(recordID: id).canCleanup == false)
}

@Test func stagingRefusesAnIdenticalMemberReplacedAfterSync() async throws {
    let fixture = try StageFixture()
    defer { fixture.remove() }
    let input = fixture.source.appendingPathComponent("tree", isDirectory: true)
    try FileManager().createDirectory(at: input, withIntermediateDirectories: false)
    let original = try fixture.file("leaf", in: input)
    let hooks = RecoveryHooks(beforeStagingProof: { _ in
        let areas = try FileManager().contentsOfDirectory(at: fixture.destination, includingPropertiesForKeys: nil)
        try #require(areas.count == 1)
        let area = try #require(areas.first)
        let staged = area.appendingPathComponent("payload/leaf")
        let kept = fixture.root.appendingPathComponent("kept-stage-member")
        try FileManager().moveItem(at: staged, to: kept)
        try FileManager().copyItem(at: kept, to: staged)
    })
    let result = await fixture.service(hooks).perform(.copy(sources: [input], destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let record = try fixture.record(id)
    #expect(result.result.disposition == .failed && !result.transferIsSettled)
    #expect(!record.areas.isEmpty && record.areas.allSatisfy { $0.stagingProof == nil } && record.steps.isEmpty)
    #expect(try Data(contentsOf: original) == Data("complete fixture content".utf8))
    #expect(!FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("tree").path))
    #expect(try await fixture.service().retentionRecord(recordID: id).canCleanup == false)
}

private enum PrivateDirectoryStageChange: CaseIterable, Sendable {
    case none, badBytesFromCopy, addedBeforeSync, replacedAfterSync
}

@Test(arguments: PrivateDirectoryStageChange.allCases)
private func privateDirectoryCopySealsOnlyTheSyncedReceiptTree(_ change: PrivateDirectoryStageChange) async throws {
    let fixture = try StageFixture()
    defer { fixture.remove() }
    let input = fixture.source.appendingPathComponent("Checked folder", isDirectory: true)
    let nested = input.appendingPathComponent("Nested", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let leaf = try fixture.file("Leaf.txt", in: nested)
    let bytes = try Data(contentsOf: leaf)
    let source = try DirectoryAnchor(nested, resolve: false)
    let original = try EntrySnapshot(parent: source.fd, name: leaf.lastPathComponent)
    let state = fixture.root.appendingPathComponent("directory-copy-state", isDirectory: true)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let journal = state.appendingPathComponent("journal", isDirectory: true)
    let storage = PrivateTransferStorage.url(for: journal)
    let synced = StageCounter()
    let injected = StageCounter()
    var hooks = RecoveryHooks()
    hooks.copyFaults.afterNativeCopy = { input, output in
        guard change == .badBytesFromCopy, try EntrySnapshot(fd: input).sameObject(as: original) else { return }
        let known = try EntrySnapshot(fd: output)
        let stage = try #require(entryURL(for: output, matching: known))
        try editStageAndRestoreTimes(stage)
        _ = injected.advance()
    }
    hooks.beforeSync = { payload in
        guard change == .addedBeforeSync, payload.lastPathComponent == "payload" else { return }
        try bytes.write(to: payload.appendingPathComponent("Nested/Extra.txt"), options: .withoutOverwriting)
        _ = injected.advance()
    }
    hooks.beforeStagingProof = { _ in
        _ = synced.advance()
        guard change == .replacedAfterSync else { return }
        let areas = try FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".mac-explorer-recovery-") }
        try #require(areas.count == 1)
        let staged = try #require(areas.first).appendingPathComponent("payload/Nested/Leaf.txt")
        let retained = fixture.root.appendingPathComponent("retained-staged-file")
        try FileManager.default.moveItem(at: staged, to: retained)
        try FileManager.default.copyItem(at: retained, to: staged)
        _ = injected.advance()
    }
    let engine = RecoverableFileOperations(journalDirectory: journal, hooks: hooks,
        protecting: [state], prefersPrivateTransferStorage: true)
    let result = await engine.perform(.copy(sources: [input], destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let record = try #require(try OperationJournal(journal).inspectRecord(id))
    let area = try #require(record.areas.first)
    let target = fixture.destination.appendingPathComponent(input.lastPathComponent)
    #expect(area.url.deletingLastPathComponent() == storage)
    #expect(synced.value == (change == .addedBeforeSync ? 0 : 1))
    #expect(injected.value == (change == .none ? 0 : 1))
    let cold = RecoverableFileOperations(journalDirectory: journal, protecting: [state], prefersPrivateTransferStorage: true)
    if change == .none {
        #expect(result.result.disposition == .succeeded && result.transferIsSettled)
        #expect(area.stagingProof?.version == 2 && area.stagingProof?.nodeCount == 3)
        #expect(try Data(contentsOf: target.appendingPathComponent("Nested/Leaf.txt")) == bytes)
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    } else {
        #expect(result.result.disposition == .failed && !result.transferIsSettled)
        let failure: FileOperationFailure = change == .badBytesFromCopy ? .copyContentMismatch : .sourceChanged
        #expect(result.result.items.contains { $0.status == .failed(failure) })
        #expect(record.steps.isEmpty && area.stagingProof == nil)
        #expect(try await cold.retentionRecord(recordID: id).canCleanup == false)
    }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(try Data(contentsOf: leaf) == bytes)
}

private enum PrivateRegularStagingFault: CaseIterable, Sendable {
    case none, largeFile, largeStageChanged, replacedSourceBeforeCopy, replacedSourceWithUnknownStage, beforeSyncEdit
    case afterSyncEdit, afterSyncReplacement, afterSealMetadata, afterSealSourceEdit
}

@Test(arguments: PrivateRegularStagingFault.allCases, [false, true])
private func privateRegularCopySealsOnlyTheExactSyncedFile(_ fault: PrivateRegularStagingFault, keepingBoth: Bool) async throws {
    let fixture = try StageFixture()
    defer { fixture.remove() }
    let state = fixture.root.appendingPathComponent("app-state", isDirectory: true)
    try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let journal = state.appendingPathComponent("journal", isDirectory: true)
    let storage = PrivateTransferStorage.url(for: journal)
    let input = try fixture.file()
    if fault == .largeFile || fault == .largeStageChanged { try Data(repeating: 0x3a, count: 8 << 20).write(to: input) }
    let bytes = try Data(contentsOf: input)
    let originalName = fixture.destination.appendingPathComponent(input.lastPathComponent)
    let occupant = Data("Existing conflict bytes".utf8)
    if keepingBoth { try occupant.write(to: originalName, options: .withoutOverwriting) }
    let occupantBefore = keepingBoth ? try verifiedTree(originalName, cancellation: .init()) : nil
    let target = keepingBoth ? fixture.destination.appendingPathComponent("file (1)") : originalName
    let sourceParent = try DirectoryAnchor(fixture.source, resolve: false)
    let original = try EntrySnapshot(parent: sourceParent.fd, name: input.lastPathComponent)
    try #require(PersistentVolumeBinding.qualified(in: sourceParent) != nil)

    let staged: @Sendable () throws -> URL = {
        let areas = try FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".mac-explorer-recovery-") }
        try #require(areas.count == 1)
        return try #require(areas.first).appendingPathComponent("payload")
    }
    let injected = StageCounter()
    var hooks = RecoveryHooks()
    let replacedSource = fault == .replacedSourceBeforeCopy || fault == .replacedSourceWithUnknownStage
    if replacedSource {
        let retained = fixture.root.appendingPathComponent("retained-source")
        hooks.beforeTransferStaging = { payload in
            try FileManager.default.moveItem(at: input, to: retained)
            try bytes.write(to: input, options: .withoutOverwriting)
            if fault == .replacedSourceWithUnknownStage {
                try bytes.write(to: payload.deletingLastPathComponent().appendingPathComponent("unrecognized"),
                    options: .withoutOverwriting)
            }
            _ = injected.advance()
        }
        hooks.copyFaults.beforeNativeCopy = { _, _ in Issue.record("Read a replacement for a checked Copy source") }
    }
    hooks.beforeSync = { payload in
        if (fault == .beforeSyncEdit || fault == .largeStageChanged) && payload.lastPathComponent == "payload" {
            try editStageAndRestoreTimes(payload)
            _ = injected.advance()
        }
    }
    hooks.beforeStagingProof = { _ in
        if fault == .afterSyncEdit {
            try editStageAndRestoreTimes(staged())
            _ = injected.advance()
        } else if fault == .afterSyncReplacement {
            let payload = try staged()
            let parked = fixture.root.appendingPathComponent("original-staged-file")
            let contents = try Data(contentsOf: payload)
            try FileManager.default.moveItem(at: payload, to: parked)
            try contents.write(to: payload, options: .withoutOverwriting)
            _ = injected.advance()
        }
    }
    hooks.afterStagingProof = {
        if fault == .afterSealSourceEdit {
            try editStageAndRestoreTimes(input)
            _ = injected.advance()
        }
        if fault == .afterSealMetadata {
            let payload = try staged()
            var mark: UInt8 = 0x5d
            guard setxattr(payload.path, "com.traverse.generated", &mark, 1, 0, XATTR_NOFOLLOW) == 0 else { throw posixFailure() }
            _ = injected.advance()
        }
    }
    let warm = RecoverableFileOperations(journalDirectory: journal, hooks: hooks,
        protecting: [state], prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: false)
    let plan = try await warm.prepareTransfer(sources: [input], destinationDirectory: fixture.destination, move: false)
    try #require(plan.groupedCopy == nil && plan.conflicts.count == (keepingBoth ? 1 : 0))
    let choices: [UUID: TransferConflictResolution] = if let conflict = plan.conflicts.first { [conflict.id: .keepBoth] } else { [:] }
    let copied = await warm.perform(plan, resolutions: choices)
    let expectsSuccess = fault == .none || fault == .largeFile
    #expect(injected.value == (expectsSuccess ? 0 : 1))
    let id = try #require(copied.recordID)
    let inspected = try OperationJournal(journal).inspectRecord(id)
    let record = try #require(inspected)
    let area = try #require(record.areas.first)
    #expect(record.version == 3 && record.areas.count == 1)
    #expect(area.url.deletingLastPathComponent() == storage)
    if fault == .afterSealSourceEdit {
        let updated = try EntrySnapshot(parent: sourceParent.fd, name: input.lastPathComponent)
        #expect(updated.sameObject(as: original) && updated.size == original.size)
        #expect(try Data(contentsOf: input) != bytes)
    } else if replacedSource {
        #expect(try !EntrySnapshot(parent: sourceParent.fd, name: input.lastPathComponent).sameObject(as: original))
        #expect(try Data(contentsOf: input) == bytes)
        #expect(try Data(contentsOf: fixture.root.appendingPathComponent("retained-source")) == bytes)
        #expect(!FileManager.default.fileExists(atPath: area.url.appendingPathComponent("payload").path))
        if fault == .replacedSourceWithUnknownStage {
            #expect(try Data(contentsOf: area.url.appendingPathComponent("unrecognized")) == bytes)
        }
    } else {
        #expect(try Data(contentsOf: input) == bytes)
        #expect(try EntrySnapshot(parent: sourceParent.fd, name: input.lastPathComponent) == original)
    }

    let cold = RecoverableFileOperations(journalDirectory: journal, protecting: [state], prefersPrivateTransferStorage: true)
    if expectsSuccess {
        #expect(copied.result.disposition == .succeeded && copied.transferIsSettled && record.state == "committed")
        #expect(area.stagingProof?.version == 2 && area.stagingProof?.nodeCount == 1)
        #expect(try Data(contentsOf: target) == bytes)
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try Data(contentsOf: input) == bytes)
    } else if fault == .afterSealSourceEdit || fault == .replacedSourceBeforeCopy {
        #expect(copied.result.disposition == .failed && copied.transferIsSettled)
        #expect(copied.result.items.contains { $0.status == .failed(.sourceChanged) && $0.recoveryURLs.isEmpty })
        #expect(record.steps.isEmpty && record.state == "committed" && record.failureStage == JournalRecord.transferRefusedStage)
        #expect((area.stagingProof != nil) == (fault == .afterSealSourceEdit))
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try await cold.inspectExistingHistory().unfinishedCount == 0)
        if fault == .afterSealSourceEdit {
            #expect(try Data(contentsOf: area.url.appendingPathComponent("payload")) == bytes)
        }
    } else {
        #expect(copied.result.disposition == .failed && !copied.transferIsSettled)
        #expect(copied.result.items.contains { $0.status == .failed(.sourceChanged) })
        #expect(record.steps.isEmpty && record.state == "needsReview")
        #expect((area.stagingProof != nil) == (fault == .afterSealMetadata))
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(try await cold.retentionRecord(recordID: id).canCleanup == false)
    }
    if let occupantBefore {
        #expect(try Data(contentsOf: originalName) == occupant)
        #expect(occupantBefore.matches(try verifiedTree(originalName, cancellation: .init())))
    }
}

@Test private func keepBothDoesNotReplaceAnOccupantCreatedAtPublication() async throws {
    let fixture = try StageFixture()
    defer { fixture.remove() }
    let input = try fixture.file()
    let original = try Data(contentsOf: input)
    let oldTarget = fixture.destination.appendingPathComponent("file")
    let newTarget = fixture.destination.appendingPathComponent("file (1)")
    let oldBytes = Data("Existing conflict".utf8), lateBytes = Data("Late occupant".utf8)
    try oldBytes.write(to: oldTarget, options: .withoutOverwriting)
    let state = fixture.root.appendingPathComponent("app-state", isDirectory: true)
    try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let journal = state.appendingPathComponent("journal", isDirectory: true)
    var hooks = RecoveryHooks()
    hooks.beforeRename = {
        do { try lateBytes.write(to: newTarget, options: .withoutOverwriting) }
        catch { Issue.record("The late occupant could not be created: \(error)") }
    }
    let engine = RecoverableFileOperations(journalDirectory: journal, hooks: hooks, protecting: [state], prefersPrivateTransferStorage: true)
    let plan = try await engine.prepareTransfer(sources: [input], destinationDirectory: fixture.destination, move: false)
    let conflict = try #require(plan.conflicts.first)
    let result = await engine.perform(plan, resolutions: [conflict.id: .keepBoth])
    #expect(result.transferIsSettled && result.result.items.map(\.status) == [.failed(.conflict)])
    #expect(try Data(contentsOf: input) == original && Data(contentsOf: oldTarget) == oldBytes && Data(contentsOf: newTarget) == lateBytes)
    let cold = RecoverableFileOperations(journalDirectory: journal, protecting: [state], prefersPrivateTransferStorage: true)
    #expect(try await cold.inspectExistingHistory().unfinishedCount == 0)
}

@Test private func privateRegularCloneRequiresPlainSourceAndNeverReplacesStage() throws {
    let fixture = try StageFixture()
    defer { fixture.remove() }
    let source = try fixture.file()
    let bytes = Data(repeating: 0x31, count: 8 << 20)
    try bytes.write(to: source)
    try #require(chmod(source.path, 0o600) == 0)
    let parent = try DirectoryAnchor(fixture.source, resolve: false)
    let area = try DirectoryAnchor(fixture.destination, resolve: false)
    try #require(PersistentVolumeBinding.qualified(in: parent) != nil)
    let ordinary = OrdinaryCloudAccess(chosenCloudRoots: [])
    let original = try EntrySnapshot(parent: parent.fd, name: source.lastPathComponent)
    let cloned = try clonePrivateRegularCopy(from: parent, name: source.lastPathComponent,
        expecting: original, into: area, cloud: ordinary, cancellation: .init())
    let receipt = try #require(cloned)
    #expect(receipt.permitsSecurityTransition())
    #expect(receipt.source == original && receipt.destination.inode != original.inode)
    #expect(throws: FileOperationFailure.conflict) {
        try clonePrivateRegularCopy(from: parent, name: source.lastPathComponent,
            expecting: original, into: area, cloud: ordinary, cancellation: .init())
    }
    try editStageAndRestoreTimes(source)
    #expect(try Data(contentsOf: area.url.appendingPathComponent("payload")) == bytes)
    #expect(try EntrySnapshot(parent: area.fd, name: "payload") == receipt.destination)

    let richSource = try fixture.file("rich-source")
    try bytes.write(to: richSource)
    var marker: UInt8 = 0x7a
    try #require(setxattr(richSource.path, "com.traverse.generated", &marker, 1, 0, XATTR_NOFOLLOW) == 0)
    let richFacts = try EntrySnapshot(parent: parent.fd, name: richSource.lastPathComponent)
    #expect(try clonePrivateRegularCopy(from: parent, name: richSource.lastPathComponent,
        expecting: richFacts, into: area, cloud: ordinary, cancellation: .init()) == nil)
    #expect(try EntrySnapshot(parent: area.fd, name: "payload") == receipt.destination)
}

private enum PrivateCopyOutcomeBoundary: CaseIterable, Sendable {
    case completed, occupiedNext, missingNext, combinedRollback, combinedLostAcknowledgement, finalRollback
}

@Test(arguments: PrivateCopyOutcomeBoundary.allCases)
private func privateSameVolumeCopyCommitsEachConfirmedOutcomeBeforeNextStaging(_ boundary: PrivateCopyOutcomeBoundary) async throws {
    let fixture = try StageFixture(); defer { fixture.remove() }
    let state = fixture.root.appendingPathComponent("app-state", isDirectory: true)
    try FileManager().createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    let journal = state.appendingPathComponent("journal")
    let privateRoot = PrivateTransferStorage.url(for: journal)
    let parent = try DirectoryAnchor(fixture.destination, resolve: false)
    try #require(PersistentVolumeBinding.qualified(in: parent) != nil)
    do {
        let store = try OperationJournal(journal)
        try store.validateWritableCatalog()
        let storage = try #require(PrivateTransferStorage.prepare(for: parent, journal: store, cloud: .init(chosenCloudRoots: [])))
        #expect(storage.root.url == privateRoot)
    }

    let inputs = try ["first", "second", "third"].map { try fixture.file($0) }
    let originals = try inputs.map { try verifiedTree($0, cancellation: .init()) }
    let targets = inputs.map { fixture.destination.appendingPathComponent($0.lastPathComponent) }
    let first = targets[0], second = targets[1], third = targets[2]
    let movedSecond = fixture.root.appendingPathComponent("held second")
    let occupant = Data("unrelated occupant".utf8)
    let metrics = JournalMetrics()
    var hooks = RecoveryHooks()
    hooks.beforeSync = { url in
        guard url == first else { return }
        if boundary == .occupiedNext {
            try occupant.write(to: second, options: .withoutOverwriting)
        } else if boundary == .missingNext {
            try FileManager().moveItem(at: inputs[1], to: movedSecond)
        }
    }
    hooks.journalHooks.metrics = metrics
    hooks.journalHooks.beforeSaveCommit = {
        let manager = FileManager()
        if boundary == .combinedRollback, manager.fileExists(atPath: first.path), !manager.fileExists(atPath: second.path) {
            throw FileOperationFailure.ioFailure
        }
        if boundary == .finalRollback, manager.fileExists(atPath: third.path) {
            throw FileOperationFailure.ioFailure
        }
    }
    hooks.journalHooks.afterCommitBeforeAcknowledgement = {
        let manager = FileManager()
        if boundary == .combinedLostAcknowledgement, manager.fileExists(atPath: first.path), !manager.fileExists(atPath: second.path) {
            throw FileOperationFailure.ioFailure
        }
    }
    let warm = RecoverableFileOperations(journalDirectory: journal, hooks: hooks, protecting: [state],
        prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: false)
    let copied = await warm.perform(.copy(sources: inputs, destinationDirectory: fixture.destination))
    let id = try #require(copied.recordID)
    let record = try #require(try OperationJournal(journal).inspectRecord(id))
    let cold = RecoverableFileOperations(journalDirectory: journal, protecting: [state], prefersPrivateTransferStorage: true)
    let history = try await cold.inspectExistingHistory()
    let summary = try #require(history.records.first { $0.id == id })
    let expected = Data("complete fixture content".utf8)

    #expect(record.version == 3)
    #expect(record.areas.allSatisfy {
        $0.url.deletingLastPathComponent() == privateRoot && $0.stagingProof?.version == 2 && $0.stagingProof?.nodeCount == 1
    })
    for (index, input) in inputs.enumerated() {
        let location = boundary == .missingNext && index == 1 ? movedSecond : input
        #expect(originals[index].matches(try verifiedTree(location, cancellation: .init())))
    }
    #expect(try Data(contentsOf: first) == expected)

    switch boundary {
    case .completed, .occupiedNext, .missingNext:
        #expect(copied.transferIsSettled && record.state == "committed" && summary.canUndo)
        #expect(record.steps.allSatisfy { $0.after != nil })
        #expect(try Data(contentsOf: third) == expected)
        if boundary == .completed {
            #expect(copied.result.disposition == .succeeded && record.steps.count == 3)
            // Existing catalog, one initial save, four per member, one terminal save.
            #expect(metrics.snapshot.stages["commit"]?.calls == 14)
        } else {
            #expect(record.steps.count == 2 && summary.transferRefusedBeforePublication)
            #expect(copied.result.items.contains { $0.destination == second && $0.status != .succeeded })
        }
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    case .combinedRollback, .combinedLostAcknowledgement, .finalRollback:
        #expect(!copied.transferIsSettled && copied.continuation == nil)
        #expect(summary.canRecover && !summary.canUndo)
        let pending = boundary == .finalRollback ? third : first
        #expect(copied.result.items.contains {
            $0.destination == pending && $0.status == .failed(.recoveryUncertain) && $0.recoveryURLs.contains(pending)
        })
        let unusedLocations = record.locations.filter { location in
            location.deletingLastPathComponent() == privateRoot && !record.areas.contains { $0.url == location }
        }
        if boundary == .finalRollback {
            #expect(record.steps.count == 3 && record.steps.dropLast().allSatisfy { $0.after != nil } && record.steps.last?.after == nil)
            #expect(unusedLocations.isEmpty)
        } else {
            #expect(record.steps.count == 1 && record.areas.count == 1)
            #expect(!FileManager().fileExists(atPath: second.path) && !FileManager().fileExists(atPath: third.path))
            if boundary == .combinedRollback {
                #expect(record.steps.first?.after == nil && unusedLocations.isEmpty)
            } else {
                #expect(record.steps.first?.after != nil && unusedLocations.count == 1)
                #expect(unusedLocations.allSatisfy { !FileManager().fileExists(atPath: $0.path) })
            }
        }
        #expect(await cold.recover(recordID: id).result.disposition == .succeeded)
    }
    #expect(!FileManager().fileExists(atPath: first.path) && !FileManager().fileExists(atPath: third.path))
    if boundary == .occupiedNext {
        #expect(try Data(contentsOf: second) == occupant)
    } else {
        #expect(!FileManager().fileExists(atPath: second.path))
    }
    for (index, input) in inputs.enumerated() {
        let location = boundary == .missingNext && index == 1 ? movedSecond : input
        #expect(originals[index].matches(try verifiedTree(location, cancellation: .init())))
    }
}

private func editStageAndRestoreTimes(_ url: URL) throws {
    let fd = open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw posixFailure() }
    defer { close(fd) }
    var facts = stat(), newByte: UInt8 = 0x7d
    guard fstat(fd, &facts) == 0, facts.st_size > 0 else { throw posixFailure() }
    let before = EntrySnapshot(facts)
    var times = [facts.st_atimespec, facts.st_mtimespec]
    guard pwrite(fd, &newByte, 1, 0) == 1, futimens(fd, &times) == 0, fsync(fd) == 0 else { throw posixFailure() }
    let after = try EntrySnapshot(fd: fd)
    try #require(after.sameObject(as: before) && after.size == before.size
        && after.modifiedSeconds == before.modifiedSeconds && after.modifiedNanos == before.modifiedNanos)
}

@Test func stagingUndoneCopyAndNewFolderUseDurableMaterialization() async throws {
    for folder in [false, true] {
        let f = try StageFixture(); defer { f.remove() }
        let service = f.service()
        let result: RecoverableOperationResult
        if folder { result = await service.perform(.createFolder(parent: f.destination, name: "new")) }
        else { result = await service.perform(.copy(sources: [try f.file()], destinationDirectory: f.destination)) }
        let id = try #require(result.recordID)
        #expect(await service.undo(recordID: id).result.disposition == .succeeded)
        #expect(try await service.retentionRecord(recordID: id).canCleanup)
        #expect(await service.cleanupRecovery(recordID: id).result.disposition == .succeeded)
        #expect(try f.record(id).state == "cleaned")
    }
}

@Test func stagingOlderUnsealedPayloadIsNotRetrospectivelyAdopted() async throws {
    let f = try StageFixture(); defer { f.remove() }
    let id = try await f.staged(f.file())
    do {
        let journal = try OperationJournal(f.journal)
        var record = try #require(try journal.inspectRecord(id))
        record.areas[0].stagingProof = nil
        try journal.saveSnapshot(&record)
    }
    #expect(try await f.service().retentionRecord(recordID: id).canCleanup == false)
    #expect(await f.service().cleanupRecovery(recordID: id).result.disposition == .failed)
}

@Test func stagingUndoneEditedPayloadRemainsProtected() async throws {
    let f = try StageFixture(); defer { f.remove() }
    let input = try f.file()
    let result = await f.service().perform(.copy(sources: [input], destinationDirectory: f.destination))
    let id = try #require(result.recordID)
    #expect(await f.service().undo(recordID: id).result.disposition == .succeeded)
    let payload = try #require(try f.record(id).areas.first).url.appendingPathComponent("payload")
    try Data("user edit after Undo".utf8).write(to: payload)
    #expect(try await f.service().retentionRecord(recordID: id).canCleanup == false)
    #expect(await f.service().cleanupRecovery(recordID: id).result.disposition == .failed)
    #expect(try String(contentsOf: payload, encoding: .utf8) == "user edit after Undo")
}

@Test func stagingNestedMoveMergeUndoProjectsAndCleansEveryOwnedArea() async throws {
    let f = try StageFixture(); defer { f.remove() }
    let sourceTree = f.source.appendingPathComponent("tree")
    let sourceDeep = sourceTree.appendingPathComponent("inner/deep")
    let targetTree = f.destination.appendingPathComponent("tree")
    let targetDeep = targetTree.appendingPathComponent("inner/deep")
    for url in [sourceDeep, targetDeep] {
        try FileManager().createDirectory(at: url, withIntermediateDirectories: true)
    }
    let movedLeaf = try f.file("moved", in: sourceDeep)
    let publicSibling = try f.file("untouched", in: targetDeep)
    let originalLeaf = try verifiedTree(movedLeaf, cancellation: OperationCancellation())
    let untouched = try verifiedTree(publicSibling, cancellation: OperationCancellation())
    let originalDirectories = try [sourceTree, sourceTree.appendingPathComponent("inner"), sourceDeep]
        .map { try DirectoryAnchor($0, resolve: false).identity }
    let service = f.service()
    let plan = try await service.prepareTransfer(sources: [sourceTree], destinationDirectory: f.destination, move: true)
    let choices = Dictionary(uniqueKeysWithValues: plan.conflicts.map { ($0.id, TransferConflictResolution.merge) })
    let result = await service.perform(plan, resolutions: choices)
    try #require(result.result.disposition == .succeeded)
    let id = try #require(result.recordID)
    #expect(!FileManager().fileExists(atPath: sourceTree.path))
    try #require(await service.undo(recordID: id).result.disposition == .succeeded)
    #expect(originalLeaf.matches(try verifiedTree(movedLeaf, cancellation: OperationCancellation())))
    #expect(untouched.matches(try verifiedTree(publicSibling, cancellation: OperationCancellation())))
    #expect(!FileManager().fileExists(atPath: targetDeep.appendingPathComponent("moved").path))
    let inspection = try await service.retentionRecord(recordID: id)
    try #require(inspection.canCleanup)
    #expect(inspection.areas.count >= 3)
    #expect(inspection.areas.contains { $0.url.path.hasPrefix(sourceDeep.deletingLastPathComponent().path + "/") })
    try #require(await service.cleanupRecovery(recordID: id).result.disposition == .succeeded)
    #expect(try f.record(id).state == "cleaned")
    #expect(originalLeaf.matches(try verifiedTree(movedLeaf, cancellation: OperationCancellation())))
    #expect(untouched.matches(try verifiedTree(publicSibling, cancellation: OperationCancellation())))
    for (url, identity) in zip([sourceTree, sourceTree.appendingPathComponent("inner"), sourceDeep], originalDirectories) {
        #expect(try DirectoryAnchor(url, resolve: false).identity.sameObject(as: identity))
    }
    #expect(try FileManager().contentsOfDirectory(atPath: sourceTree.path) == ["inner"])
    #expect(try FileManager().contentsOfDirectory(atPath: sourceTree.appendingPathComponent("inner").path) == ["deep"])
    #expect(try FileManager().contentsOfDirectory(atPath: sourceDeep.path) == ["moved"])
    #expect(try FileManager().contentsOfDirectory(atPath: f.trash.path).count == inspection.areas.count)
}

@Test func stagingRecoveredNeverExecutedIntentUsesBeforeMaterialization() async throws {
    let f = try StageFixture(); defer { f.remove() }
    let input = try f.file()
    let service = f.service(RecoveryHooks(beforeExclusiveRename: { _, _ in
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENODEV))
    }))
    let result = await service.perform(.copy(sources: [input], destinationDirectory: f.destination))
    let id = try #require(result.recordID)
    let before = try f.record(id)
    #expect(before.steps.count == 1)
    #expect(before.steps.first?.after == nil)
    #expect(try await f.service().retentionRecord(recordID: id).canCleanup == false)
    #expect(await f.service().recover(recordID: id).result.disposition == .succeeded)
    let reconciled = try f.record(id)
    #expect(reconciled.state == "undone")
    #expect(reconciled.steps.first?.undone == true)
    #expect(reconciled.steps.first?.after == nil)
    #expect(try await f.service().retentionRecord(recordID: id).canCleanup)
    #expect(await f.service().cleanupRecovery(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: input) == Data("complete fixture content".utf8))
}

@Test func stagingMalformedProofFailsClosedAndOldAreaDecodes() throws {
    let f = try StageFixture(); defer { f.remove() }
    let anchor = try DirectoryAnchor(f.source)
    let old = JournalArea(url: f.source, identity: anchor.identity)
    let decoded = try JSONDecoder().decode(JournalArea.self, from: JSONEncoder().encode(old))
    #expect(decoded.stagingProof == nil)
    let input = try f.file()
    let tree = try verifiedTree(input, cancellation: OperationCancellation())
    let proof = JournalStagingProof(version: 99, payload: tree, identityDigest: String(repeating: "0", count: 64), nodeCount: 1, stepCount: 0)
    #expect(throws: FileOperationFailure.recoveryUncertain) { try proof.validate(area: old, stepCount: 0) }
}

private final class StageGate: @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    func block() { entered.signal(); release.wait() }
    func waitUntilEntered() { entered.wait() }
}

private final class StageCounter: @unchecked Sendable {
    let lock = NSLock()
    private var count = 0
    func advance() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}

@Test func stagingSealCommitFailureLeavesUnsealedEvidenceProtected() async throws {
    let f = try StageFixture(); defer { f.remove() }
    let input = try f.file()
    let active = StageCounter()
    let hooks = RecoveryHooks(beforeSync: { _ in _ = active.advance() },
        journalHooks: JournalStorageHooks(beforeSaveCommit: {
            if active.value > 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        }))
    let result = await f.service(hooks).perform(.copy(sources: [input], destinationDirectory: f.destination))
    #expect(result.result.items.contains { $0.status == .failed(.outOfSpace) })
    let id = try #require(result.recordID)
    let area = try #require(try f.record(id).areas.first)
    #expect(area.stagingProof == nil)
    #expect(FileManager().fileExists(atPath: area.url.appendingPathComponent("payload").path))
    #expect(try await f.service().retentionRecord(recordID: id).canCleanup == false)
    #expect(await f.service().cleanupRecovery(recordID: id).result.disposition == .failed)
}

@Test func stagingPartialBatchKeepsPublishedItemAndCleansOnlyProvenAreas() async throws {
    let f = try StageFixture(); defer { f.remove() }
    let first = try f.file("first"), second = try f.file("second")
    let count = StageCounter()
    let hooks = RecoveryHooks(afterStagingProof: { if count.advance() == 2 { throw CancellationError() } })
    let result = await f.service(hooks).perform(.copy(sources: [first, second], destinationDirectory: f.destination))
    let id = try #require(result.recordID)
    let record = try f.record(id)
    #expect(record.steps.count == 1)
    #expect(record.areas.count == 2)
    #expect(record.state == "committed" && record.transferStoppedBeforePublication)
    let history = try await f.service().inspectExistingHistory()
    #expect(history.unfinishedCount == 0 && history.records.first?.canUndo == true)
    #expect(result.transferIsSettled && result.continuation?.remainingSources == [second])
    #expect(try await f.service().retentionRecord(recordID: id).canCleanup)
    #expect(await f.service().cleanupRecovery(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: f.destination.appendingPathComponent("first")) == Data(contentsOf: first))
    #expect(!FileManager().fileExists(atPath: f.destination.appendingPathComponent("second").path))
    #expect(FileManager().fileExists(atPath: second.path))
}

private enum StoppedTransferBoundary: CaseIterable, Sendable {
    case copyIntent, moveIntent, unsealed, submitted, changedStage
}

@Test(arguments: StoppedTransferBoundary.allCases)
private func stoppedTransferRequiresProofThatNothingPublished(_ boundary: StoppedTransferBoundary) async throws {
    let f = try StageFixture(); defer { f.remove() }
    let input = try f.file(), output = f.destination.appendingPathComponent(input.lastPathComponent)
    let calls = StageCounter()
    var hooks = RecoveryHooks()
    switch boundary {
    case .copyIntent, .moveIntent:
        hooks.beforeExclusiveRename = { _, _ in if calls.advance() == 1 { throw CancellationError() } }
    case .unsealed: hooks.copyFaults = CopyFaultHooks(beforeNativeCopy: { _, _ in throw CancellationError() })
    case .submitted: hooks.beforeSync = { url in if url == output { throw CancellationError() } }
    case .changedStage:
        hooks.beforeExclusiveRename = { source, _ in
            try Data("unknown".utf8).write(to: source.deletingLastPathComponent().appendingPathComponent("Unknown.txt"),
                options: .withoutOverwriting)
            throw CancellationError()
        }
    }
    let engine = f.service(hooks)
    let request: FileOperationRequest = boundary == .moveIntent
        ? .move(sources: [input], destinationDirectory: f.destination) : .copy(sources: [input], destinationDirectory: f.destination)
    let result = await engine.perform(request)
    let id = try #require(result.recordID), cold = f.service()
    let review = try await cold.inspectExistingHistory()
    let verified = boundary == .copyIntent || boundary == .moveIntent
    let record = try f.record(id)
    #expect(result.transferIsSettled == verified)
    #expect(result.continuation?.remainingSources == (verified ? [input] : nil))
    #expect(review.unfinishedCount == (verified ? 0 : 1))
    #expect(review.records.first?.transferStoppedBeforePublication == verified)
    #expect(review.records.first?.canUndo == false)
    #expect(record.steps.last?.undone == (boundary == .unsealed ? nil : verified))
    #expect(FileManager().fileExists(atPath: output.path) == (boundary == .submitted))
    #expect(try Data(contentsOf: input) == Data("complete fixture content".utf8))
    if verified {
        let continuation = try #require(result.continuation)
        let ready = try await engine.prepareContinuation(continuation)
        let completed = await engine.perform(ready)
        #expect(completed.result.disposition == .succeeded && calls.value == 2)
        #expect(try Data(contentsOf: output) == Data("complete fixture content".utf8))
        #expect(await cold.undo(recordID: try #require(completed.recordID)).result.disposition == .succeeded)
        #expect(try Data(contentsOf: input) == Data("complete fixture content".utf8))
        #expect(!FileManager().fileExists(atPath: output.path))
    }
}


private func stagingWorkerReceipt(_ values: [String: String], root: URL, name: String) throws {
    let receipt = root.appendingPathComponent(name)
    try JSONSerialization.data(withJSONObject: values, options: [.sortedKeys]).write(to: receipt, options: .withoutOverwriting)
    try FileManager().setAttributes([.posixPermissions: 0o600], ofItemAtPath: receipt.path)
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_STAGING_CRASH_PHASE"] != nil,
               "Explicit dedicated staging interruption worker only."))
func stagingCrashQualificationWorker() async throws {
    let environment = ProcessInfo.processInfo.environment
    let phase = try #require(environment["MAC_EXPLORER_STAGING_CRASH_PHASE"])
    let boundary = try #require(environment["MAC_EXPLORER_STAGING_CRASH_BOUNDARY"])
    let storage = environment["MAC_EXPLORER_STAGING_CRASH_STORAGE"] ?? "adjacent"
    let published = boundary == "after-publication"
    guard ["before-seal", "after-seal", "after-publication"].contains(boundary), ["adjacent", "private"].contains(storage),
          !published || storage == "private",
          phase == boundary || phase == "inspect" || published && ["verify", "undo"].contains(phase) else {
        throw FileOperationFailure.invalidRequest
    }
    let root = URL(fileURLWithPath: try #require(environment["MAC_EXPLORER_STAGING_CRASH_ROOT"]), isDirectory: true)
    let fixture = try StageFixture(workerRoot: root, creating: phase == boundary, privateStorage: storage == "private")
    let idFile = root.appendingPathComponent("job-id.txt")
    let target = fixture.destination.appendingPathComponent("file")
    if phase != boundary {
        let id = try #require(String(data: Data(contentsOf: idFile), encoding: .utf8).flatMap(UUID.init(uuidString:)))
        let record = try fixture.record(id)
        let area = try #require(record.areas.first)
        let expectedParent = fixture.usesPrivateStorage ? PrivateTransferStorage.url(for: fixture.journal) : fixture.destination
        let rootMatches = area.url.deletingLastPathComponent().path.utf8.elementsEqual(expectedParent.path.utf8)
        #expect(rootMatches)
        if published {
            try await observePublishedStageCrash(phase, fixture: fixture, id: id, target: target, rootMatches: rootMatches)
            return
        }
        let destinationNames = try FileManager().contentsOfDirectory(atPath: fixture.destination.path)
        #expect(destinationNames == (fixture.usesPrivateStorage ? [] : [area.url.lastPathComponent]))
        let service = fixture.service()
        let inspected = try await service.retentionRecord(recordID: id)
        let expectedSeal = boundary == "after-seal"
        let expectedAttention = !fixture.usesPrivateStorage || !expectedSeal
        let history = try await service.inspectExistingHistory()
        let summary = try #require(history.records.first { $0.id == id })
        let attention = try await service.inspectExistingHistory(page: .attention)
        #expect(history.unfinishedCountIsComplete && history.unfinishedCount == (expectedAttention ? 1 : 0))
        #expect(summary.requiresReviewAttention == expectedAttention && !summary.canUndo && !summary.canRecover)
        #expect(summary.stagedCopyInterruptedBeforePublication == !expectedAttention)
        #expect(attention.records.contains { $0.id == id } == expectedAttention)
        #expect((area.stagingProof != nil) == expectedSeal)
        #expect(inspected.canCleanup == expectedSeal)
        #expect(record.steps.isEmpty)
        #expect(try Data(contentsOf: fixture.source.appendingPathComponent("file")) == Data("complete fixture content".utf8))
        #expect(try Data(contentsOf: area.url.appendingPathComponent("payload")) == Data("complete fixture content".utf8))
        #expect(!FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("file").path))
        #expect(try FileManager().contentsOfDirectory(atPath: fixture.trash.path).isEmpty)
        // Inspection only: do not call cleanup, Undo, recovery or ordinary perform.
        try stagingWorkerReceipt(["phase": phase, "pid": String(getpid()), "recordID": id.uuidString, "storage": storage,
            "hasSeal": String(area.stagingProof != nil), "canCleanup": String(inspected.canCleanup),
            "expectedRoot": String(rootMatches), "requiresAttention": String(summary.requiresReviewAttention),
            "attentionCount": String(history.unfinishedCount),
            "state": record.state, "sourcePresent": "true", "payloadPresent": "true",
            "publishedPresent": "false", "trashCount": "0"], root: root, name: "inspect-summary.json")
        return
    }
    let terminate: @Sendable () throws -> Void = {
        let id = try #require(String(data: Data(contentsOf: idFile), encoding: .utf8).flatMap(UUID.init(uuidString:)))
        try stagingWorkerReceipt(["phase": phase, "pid": String(getpid()), "recordID": id.uuidString, "storage": storage,
            "terminationCode": "86"], root: root, name: "termination-summary.json")
        _exit(86)
    }
    let hooks = RecoveryHooks(beforeStagingProof: { id in
        try Data(id.uuidString.utf8).write(to: idFile, options: .withoutOverwriting)
        if boundary == "before-seal" { try terminate() }
    }, afterStagingProof: {
        if boundary == "after-seal" { try terminate() }
    }, beforeSync: { item in
        if published && item == target { try terminate() }
    })
    let input = try fixture.file()
    _ = await fixture.service(hooks).perform(.copy(sources: [input], destinationDirectory: fixture.destination))
    Issue.record("The dedicated staging worker did not reach its interruption boundary.")
}

private func observePublishedStageCrash(_ phase: String, fixture: StageFixture, id: UUID, target: URL,
                                        rootMatches: Bool) async throws {
    let service = fixture.service()
    let source = fixture.source.appendingPathComponent("file")
    let bytes = Data("complete fixture content".utf8)
    let before = try await service.inspectExistingHistory()
    let selected = try #require(before.records.first { $0.id == id })
    #expect(try Data(contentsOf: source) == bytes && Data(contentsOf: target) == bytes)
    if phase == "inspect" || phase == "verify" {
        #expect(selected.state == "mutating" && !selected.canUndo && selected.requiresReviewAttention
            && !selected.stagedCopyInterruptedBeforePublication && before.unfinishedCount == 1)
        let request = try #require(selected.locationCheck)
        let locations = try await service.checkRecoveryLocations(request)
        #expect(locations.verification == .publishedOutput && locations.from.status == .vacant)
        #expect(locations.to.status == .recordedItem && locations.to.url == target)
        if phase == "verify" { try await service.verifyPublishedRecoveryOutput(request, excluding: []) }
    } else {
        #expect(phase == "undo" && selected.state == "committed" && selected.canUndo && before.unfinishedCount == 0)
        #expect(await service.undo(recordID: id).result.disposition == .succeeded)
    }
    let after = try await service.inspectExistingHistory()
    let checked = try #require(after.records.first { $0.id == id })
    let expectedState = switch phase {
    case "inspect": "mutating"
    case "verify": "committed"
    default: "undone"
    }
    let published = FileManager().fileExists(atPath: target.path)
    let sourcePreserved = try Data(contentsOf: source) == bytes
    #expect(checked.state == expectedState && published == (phase != "undo") && sourcePreserved)
    #expect(after.unfinishedCount == (phase == "inspect" ? 1 : 0))
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path) == (phase == "undo" ? [] : ["file"]))
    try stagingWorkerReceipt(["phase": phase, "pid": String(getpid()), "recordID": id.uuidString, "storage": "private",
        "expectedRoot": String(rootMatches), "state": checked.state, "sourcePresent": String(sourcePreserved),
        "publishedPresent": String(published)], root: fixture.root, name: "\(phase)-summary.json")
}
