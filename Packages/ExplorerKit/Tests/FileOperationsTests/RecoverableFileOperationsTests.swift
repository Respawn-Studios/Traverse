import Darwin
import Foundation
import os
@_spi(ArchiveProduction) @_spi(ApplicationOwnership) @_spi(ArchiveFixtureOperations) @testable import FileOperations
import Testing

private struct RecoveryFixture {
    let root: URL
    let source: URL
    let destination: URL
    let journal: URL
    let privateState: URL?
    init(withPrivateState: Bool = false) throws {
        let base = try FileOperationTestFixtures.base()
        root = base.appendingPathComponent("recovery-" + UUID().uuidString)
        source = root.appendingPathComponent("source")
        destination = root.appendingPathComponent("destination")
        privateState = withPrivateState ? root.appendingPathComponent("state", isDirectory: true) : nil
        journal = (privateState ?? root).appendingPathComponent("journal")
        try FileManager().createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager().createDirectory(at: source, withIntermediateDirectories: false)
        try FileManager().createDirectory(at: destination, withIntermediateDirectories: false)
        if let privateState {
            try FileManager().createDirectory(at: privateState, withIntermediateDirectories: false,
                                              attributes: [.posixPermissions: 0o700])
        }
    }
    func file(_ name: String, in parent: URL? = nil, text: String = "original") throws -> URL {
        let url = (parent ?? source).appendingPathComponent(name)
        try Data(text.utf8).write(to: url, options: .withoutOverwriting)
        return url
    }
    // The existing-verified-paths policy produces an older journal entry for
    // a group containing a directory in both Debug and Release.
    func legacyTrashFolder(_ name: String) throws -> URL {
        let folder = source.appendingPathComponent(name, isDirectory: true)
        try FileManager().createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try file("member.txt", in: folder)
        return folder
    }
    func service(_ hooks: RecoveryHooks = RecoveryHooks(), prefersPrivateTransferStorage: Bool = false) -> RecoverableFileOperations {
        RecoverableFileOperations(journalDirectory: journal, hooks: hooks,
                                  protecting: privateState.map { [$0] } ?? [],
                                  prefersPrivateTransferStorage: prefersPrivateTransferStorage)
    }
    func remove() { try? FileManager().removeItem(at: root) }
}

@Test(arguments: [false, true])
func transferPlanningRejectsOverlappingSourcesAndPreservesIndependentSelectionOrder(move: Bool) async throws {
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    let engine = fixture.service()
    let folder = try fixture.legacyTrashFolder("Folder")
    let member = folder.appendingPathComponent("member.txt")
    let independent = try fixture.legacyTrashFolder("Folder extra")
    let other = independent.appendingPathComponent("member.txt")
    let link = fixture.source.appendingPathComponent("Linked member.txt")
    try FileManager().linkItem(at: other, to: link)
    for selection in [[folder, member], [member, folder], [other, link]] {
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await engine.prepareTransfer(sources: selection, destinationDirectory: fixture.destination, move: move)
        }
    }

    let observer = LocalFileOperations()
    let inputs = [other, folder]
    let selected = try await observer.observeSelection(inputs + [independent])
    let destination = try await observer.observeDirectory(fixture.destination)
    let plan = try await engine.prepareTransfer(sources: inputs, destinationDirectory: fixture.destination,
        move: move, observing: selected.combining(destination))
    #expect(plan.sources == inputs)
    #expect(plan.conflicts.isEmpty)
    #expect(!FileManager().fileExists(atPath: fixture.journal.path))
}

private struct ArchiveFixtureGateFixture {
    let caseRoot: URL
    let sourceRoot: URL
    let root: URL
    let input: URL
    let output: URL
    let file: URL
    let journal: URL

    init() throws {
        let base = try FileOperationTestFixtures.base()
        caseRoot = base.appendingPathComponent("archive-fixture-" + UUID().uuidString, isDirectory: true)
        sourceRoot = caseRoot.appendingPathComponent("source", isDirectory: true)
        root = sourceRoot.appendingPathComponent("Operation Root", isDirectory: true)
        input = root.appendingPathComponent("Input", isDirectory: true)
        output = root.appendingPathComponent("Output", isDirectory: true)
        let library = sourceRoot.appendingPathComponent("Library", isDirectory: true)
        journal = library.appendingPathComponent("operation-recovery", isDirectory: true)
        file = input.appendingPathComponent("generated.txt")
        let manager = FileManager.default
        for directory in [caseRoot, sourceRoot, root, input, output, library] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        }
        try Data("generated archive source".utf8).write(to: file, options: .withoutOverwriting)
    }

    func engine(_ phase: ArchiveFixturePhase?) -> RecoverableFileOperations {
        RecoverableFileOperations(journalDirectory: journal,
                                  archiveFixtureRoot: root,
                                  archiveFixturePhase: phase)
    }

    func remove() { try? FileManager.default.removeItem(at: caseRoot) }
}

private final class ArchiveFixtureNeverProduce: ArchiveFileProducer, @unchecked Sendable {
    let preview = ArchiveProductionPreview(files: 1, folders: 0, logicalBytes: 24, longestPathBytes: 13)
    private let lock = NSLock()
    private var productions = 0
    var productionCount: Int { lock.withLock { productions } }

    func validate(check: @Sendable () throws -> Void) throws { try check() }
    func produce(into descriptor: Int32, check: @Sendable () throws -> Void,
                 progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        lock.withLock { productions += 1 }
        throw FileOperationFailure.ioFailure
    }
}

@Suite(.serialized) struct ArchiveFixtureAdmissionTests {
    @Test func tarPromiseBudgetIncludesExactSourcesAndFinderMetadata() throws {
        let fixture = try ArchiveFixtureGateFixture(); defer { fixture.remove() }
        let baseline = UInt64(try Data(contentsOf: fixture.file).count)
        func engine(_ bytes: UInt64) -> RecoverableFileOperations {
            RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [], activity: nil,
                tarOneFilePublicExtractionPolicy: .sourceQualification,
                tarTreePublicExtractionPolicy: .sourceQualification,
                archiveFixtureRoot: fixture.root, archiveFixturePhase: .warmForward,
                archiveFixtureOperations: .publicTARExtraction, archiveFixtureBaselineBytes: bytes)
        }
        let nodes = engine(baseline)
        let one = ArchiveProductionPreview(files: 1, folders: 0, logicalBytes: 1,
            longestPathBytes: 1, largestFileBytes: 1)
        let eightySix = ArchiveProductionPreview(files: 86, folders: 0, logicalBytes: 86,
            longestPathBytes: 1, largestFileBytes: 1)
        try nodes.reserveTARFixturePreview(eightySix)
        #expect(throws: FileOperationFailure.unsupported) {
            try nodes.reserveTARFixturePreview(one)
        }
        let bytes = engine(baseline)
        let available = (4 << 20) - baseline - (256 << 10)
        let full = ArchiveProductionPreview(files: 4, folders: 0, logicalBytes: available,
            longestPathBytes: 1, largestFileBytes: 1 << 20)
        try bytes.reserveTARFixturePreview(full)
        #expect(throws: FileOperationFailure.unsupported) {
            try bytes.reserveTARFixturePreview(one)
        }
        #expect(throws: FileOperationFailure.unsupported) {
            try engine(0).requireTARFixturePreview(one)
        }
        #expect(throws: FileOperationFailure.unsupported) {
            try engine((3 << 20) + 1).requireTARFixturePreview(one)
        }
    }

    @Test func tarPromiseProfileCannotReuseAuthoredOrGenericReceiveActions() async throws {
        let fixture = try ArchiveFixtureGateFixture(); defer { fixture.remove() }
        let promise = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [], activity: nil,
            tarOneFilePublicExtractionPolicy: .sourceQualification, tarTreePublicExtractionPolicy: .sourceQualification,
            archiveFixtureRoot: fixture.root, archiveFixturePhase: .warmForward,
            archiveFixtureOperations: .publicTARExtraction,
            archiveFixtureBaselineBytes: UInt64(try Data(contentsOf: fixture.file).count))
        let authored = fixture.engine(.warmForward)
        await #expect(throws: FileOperationFailure.unsupported) {
            _ = try await authored.checkTARPromiseDestination(source: fixture.file, parent: fixture.output,
                name: "Denied.txt")
        }
        await #expect(throws: FileOperationFailure.unsupported) {
            _ = try await promise.checkReceivedFileDestination(parent: fixture.output, name: "Denied.txt")
        }
        #expect(try await promise.checkTARPromiseDestination(source: fixture.file,
            parent: fixture.output, name: "Allowed.txt").urls == [fixture.output])
        let selection = try await promise.observeSelection([fixture.file])
        await #expect(throws: FileOperationFailure.unsupported) {
            _ = try await promise.prepareArchiveCreation(sources: [fixture.file], parent: fixture.output,
                name: "Denied.tar", observing: selection) { _ in ArchiveFixtureNeverProduce() }
        }
        let generic = await promise.perform(.createFolder(parent: fixture.output, name: "Denied"))
        #expect(generic.result.items.first?.status == .failed(.unsupported))
        for _ in 0..<6 {
            #expect(try await promise.worker(archiveAction: .tarForward) { _ in 1 } == 1)
        }
        await #expect(throws: FileOperationFailure.unavailable) {
            _ = try await promise.worker(archiveAction: .tarForward) { _ in 1 }
        }
        #expect(try await promise.observeSelection([fixture.file]).urls == [fixture.file])
        let cold = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [], activity: nil,
            tarOneFilePublicExtractionPolicy: .sourceQualification, tarTreePublicExtractionPolicy: .sourceQualification,
            archiveFixtureRoot: fixture.root, archiveFixturePhase: .coldInverse,
            archiveFixtureOperations: .publicTARExtraction,
            archiveFixtureBaselineBytes: UInt64(try Data(contentsOf: fixture.file).count))
        await #expect(throws: FileOperationFailure.unsupported) {
            _ = try await cold.checkTARPromiseDestination(source: fixture.file, parent: fixture.output,
                name: "Denied.txt")
        }
        for _ in 0..<6 {
            #expect(try await cold.worker(archiveAction: .inverse) { _ in 1 } == 1)
        }
        await #expect(throws: FileOperationFailure.unavailable) {
            _ = try await cold.worker(archiveAction: .inverse) { _ in 1 }
        }
        let malformed = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: .init(),
            archiveFixtureOperations: .publicTARExtraction)
        await #expect(throws: FileOperationFailure.unsupported) {
            _ = try await malformed.observeSelection([fixture.file])
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test func phasesAdmitOnlyTheirArchiveActionsAndRetainOrdinaryBehavior() async throws {
        let fixture = try ArchiveFixtureGateFixture(); defer { fixture.remove() }
        let warm = fixture.engine(.warmForward)
        let cold = fixture.engine(.coldInverse)
        #expect(try await warm.observeSelection([fixture.file]).urls == [fixture.file])
        #expect(try await cold.observeSelection([fixture.file]).urls == [fixture.file])
        await #expect(throws: FileOperationFailure.unsupported) {
            _ = try await warm.observeDirectory(fixture.input)
        }
        await #expect(throws: FileOperationFailure.unsupported) {
            _ = try await cold.observeDirectory(fixture.input)
        }
        for engine in [warm, cold] {
            let generic = await engine.perform(.createFolder(parent: fixture.output, name: "Denied"))
            #expect(generic.result.items.first?.status == .failed(.unsupported))
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.output.appendingPathComponent("Denied").path))
        #expect((await warm.undo(recordID: UUID())).result.items.first?.status == .failed(.unsupported))
        let selection = try await cold.observeSelection([fixture.file])
        await #expect(throws: FileOperationFailure.unsupported) {
            _ = try await cold.prepareArchiveCreation(sources: [fixture.file], parent: fixture.output,
                name: "Held.zip", observing: selection) { _ in ArchiveFixtureNeverProduce() }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))

        let ordinary = RecoverableFileOperations(journalDirectory: fixture.journal)
        #expect(try await ordinary.observeDirectory(fixture.input).urls == [fixture.input])
        #expect(try await ordinary.observeSelection([fixture.file]).urls == [fixture.file])
    }

    @Test func halfConfiguredEngineRefusesEveryWorker() async throws {
        let fixture = try ArchiveFixtureGateFixture(); defer { fixture.remove() }
        let rootOnly = fixture.engine(nil)
        let phaseOnly = RecoverableFileOperations(journalDirectory: fixture.journal,
                                                   archiveFixturePhase: .warmForward)
        for engine in [rootOnly, phaseOnly] {
            await #expect(throws: FileOperationFailure.unsupported) {
                _ = try await engine.observeSelection([fixture.file])
            }
            await #expect(throws: FileOperationFailure.unsupported) {
                _ = try await engine.observeDirectory(fixture.input)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test func observationRejectsOutsideSymlinkedAndHardlinkedPaths() async throws {
        let fixture = try ArchiveFixtureGateFixture(); defer { fixture.remove() }
        let manager = FileManager.default
        let outside = fixture.caseRoot.appendingPathComponent("outside.txt")
        try Data("outside generated fixture".utf8).write(to: outside, options: .withoutOverwriting)
        let linked = fixture.input.appendingPathComponent("linked.txt")
        try manager.createSymbolicLink(at: linked, withDestinationURL: outside)
        let hardlinked = fixture.input.appendingPathComponent("hardlinked.txt")
        try manager.linkItem(at: outside, to: hardlinked)
        let alias = fixture.root.appendingPathComponent("Alias", isDirectory: true)
        try manager.createSymbolicLink(at: alias, withDestinationURL: fixture.input)
        let engine = fixture.engine(.warmForward)
        for path in [outside, linked, hardlinked, alias.appendingPathComponent("generated.txt")] {
            await #expect(throws: FileOperationFailure.invalidRequest) {
                _ = try await engine.observeSelection([path])
            }
        }
        #expect(try await engine.observeSelection([fixture.file]).urls == [fixture.file])
        #expect(try Data(contentsOf: outside) == Data("outside generated fixture".utf8))
    }

    @Test func ancestorSubstitutionAfterPrepareRefusesArchiveMutation() async throws {
        let fixture = try ArchiveFixtureGateFixture(); defer { fixture.remove() }
        let manager = FileManager.default
        let engine = fixture.engine(.warmForward)
        let selection = try await engine.observeSelection([fixture.file])
        let producer = ArchiveFixtureNeverProduce()
        let plan = try await engine.prepareArchiveCreation(sources: [fixture.file], parent: fixture.output,
            name: "Produced.zip", observing: selection) { _ in producer }
        let alternate = fixture.caseRoot.appendingPathComponent("alternate-source", isDirectory: true)
        let alternateRoot = alternate.appendingPathComponent("Operation Root", isDirectory: true)
        let alternateInput = alternateRoot.appendingPathComponent("Input", isDirectory: true)
        let alternateOutput = alternateRoot.appendingPathComponent("Output", isDirectory: true)
        for directory in [alternate, alternateRoot, alternateInput, alternateOutput] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                        attributes: [.posixPermissions: 0o700])
        }
        try Data("substituted generated source".utf8).write(
            to: alternateInput.appendingPathComponent("generated.txt"), options: .withoutOverwriting)
        let parked = fixture.caseRoot.appendingPathComponent("source-parked", isDirectory: true)
        try manager.moveItem(at: fixture.sourceRoot, to: parked)
        defer {
            try? manager.removeItem(at: fixture.sourceRoot)
            try? manager.moveItem(at: parked, to: fixture.sourceRoot)
        }
        try manager.createSymbolicLink(at: fixture.sourceRoot, withDestinationURL: alternate)
        let refused = await engine.performArchiveCreation(plan)
        #expect(refused.result.items.first?.status == .failed(.invalidRequest))
        #expect(refused.recordID == nil)
        #expect(producer.productionCount == 0)
        #expect(!manager.fileExists(atPath: alternateOutput.appendingPathComponent("Produced.zip").path))
        #expect(!manager.fileExists(atPath: parked.appendingPathComponent("Library/operation-recovery").path))
    }
}

private func setGeneratedTrashAttribute(_ bytes: Data, name: String, at url: URL) throws {
    let result = bytes.withUnsafeBytes {
        setxattr(url.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
    }
    guard result == 0 else { throw FileOperationFailure.ioFailure }
}

@Test func distributionTrashHoldRefusesBeforeSourceOrJournalMutation() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("held.txt", text: "generated held source")
    let engine = RecoverableFileOperations(journalDirectory: fixture.journal,
                                            nativeTrashPolicy: .held)
    let result = await engine.perform(.trash(sources: [source]))
    #expect(result.result.disposition != .succeeded)
    #expect(result.recordID == nil)
    #expect(try Data(contentsOf: source) == Data("generated held source".utf8))
    #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
}

@Test func distributionTrashHoldRefusesGuardedRouteBeforeSourceOrJournalMutation() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("guarded-held.txt", text: "generated guarded source")
    let engine = RecoverableFileOperations(journalDirectory: fixture.journal,
                                            nativeTrashPolicy: .held)
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.prepareGuardedTrash([source], protecting: [])
    }
    let ordinary = RecoverableFileOperations(journalDirectory: fixture.journal,
                                              nativeTrashPolicy: .existingVerifiedPaths)
    let reviewed = try await ordinary.prepareGuardedTrash([source], protecting: [])
    let result = await engine.performGuardedTrash(reviewed)
    #expect(result.result.disposition != .succeeded)
    #expect(result.result.items.first?.status == .failed(.unsupported))
    #expect(result.recordID == nil)
    #expect(try Data(contentsOf: source) == Data("generated guarded source".utf8))
    #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
}

@Test func distributionTrashHoldKeepsOlderHistoryReadableAndRefusesInverse() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = try fixture.file("older.txt", text: "generated older source")
    let folder = try fixture.legacyTrashFolder("older-folder")
    let target = fixture.destination.appendingPathComponent("older.txt")
    let forward = context.service()
    #expect(await forward.upgradeLocalTextHistory().status == .succeeded)
    let moved = await forward.perform(.trash(sources: [source, folder]))
    #expect(moved.result.disposition == .succeeded)
    let recordID = try #require(moved.recordID)
    let held = RecoverableFileOperations(journalDirectory: context.journal, protecting: [context.state],
                                          nativeTrashPolicy: .held)
    let inspection = try await held.inspectExistingHistory()
    let saved = try #require(inspection.records.first { $0.id == recordID })
    #expect(!saved.nativeRegularFileTrashContract && !saved.nativeDirectoryTrashContract)
    #expect((await held.undo(recordID: recordID)).result.disposition != .succeeded)
    #expect((await held.recover(recordID: recordID)).result.disposition != .succeeded)
    #expect((await held.cleanupRecovery(recordID: recordID)).result.disposition != .succeeded)
    for policy in [NativeTrashMutationPolicy.regularFilesOnly, .regularFilesAndDirectories] {
        let narrow = RecoverableFileOperations(journalDirectory: context.journal, protecting: [context.state],
                                               nativeTrashPolicy: policy)
        #expect((try await narrow.inspectExistingHistory()).records.contains { $0.id == recordID })
        let olderGroup = try #require(try await narrow.inspectOwnedTrash().groups.first { $0.id == recordID })
        #expect(!olderGroup.canRestoreWholeGroup && !olderGroup.canDeleteWholeGroup)
        #expect((await narrow.undo(recordID: recordID)).result.disposition != .succeeded)
        #expect((await narrow.recover(recordID: recordID)).result.disposition != .succeeded)
        #expect((await narrow.cleanupRecovery(recordID: recordID)).result.disposition != .succeeded)
        do { _ = try await narrow.prepareOwnedTrashDeletion(recordID: recordID)
            Issue.record("narrow Trash must not prepare older permanent Delete") }
        catch { }
    }
    #expect(try Data(contentsOf: target) == Data("generated older source".utf8))
    #expect(try Data(contentsOf: fixture.destination.appendingPathComponent("older-folder/member.txt")) == Data("original".utf8))
    #expect(!FileManager.default.fileExists(atPath: source.path))
    #expect(try OperationJournal(context.journal).inspectRecord(recordID)?.state == "committed")
}

@Test func regularFileTrashPolicyRefusesDirectoryAndMixedSelectionBeforeJournal() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let file = try fixture.file("ordinary.txt", text: "generated regular source")
    let folder = fixture.source.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    _ = try fixture.file("child.txt", in: folder, text: "generated folder child")
    let engine = RecoverableFileOperations(journalDirectory: fixture.journal, nativeTrashPolicy: .regularFilesOnly)
    for sources in [[folder], [file, folder]] {
        let result = await engine.perform(.trash(sources: sources))
        #expect(result.result.disposition != .succeeded)
        #expect(result.recordID == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }
    #expect(try Data(contentsOf: file) == Data("generated regular source".utf8))
    #expect(try Data(contentsOf: folder.appendingPathComponent("child.txt")) == Data("generated folder child".utf8))
}

private struct GeneratedOwnedTrashContext {
    let journal: URL
    let state: URL
    let destination: URL
    init(_ fixture: RecoveryFixture) throws {
        state = fixture.root.appendingPathComponent("private-state", isDirectory: true)
        journal = state.appendingPathComponent("operation-recovery", isDirectory: true)
        destination = fixture.destination
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }
    func service(_ hooks: RecoveryHooks = RecoveryHooks()) -> RecoverableFileOperations {
        var hooks = hooks
        #if DEBUG
        // This fixture exercises the previously admitted owned-Trash v3
        // deletion path. Native v11 has its own Trash/Undo tests below.
        if hooks.nativeTrashQualificationMode == nil { hooks.nativeTrashQualificationMode = .strict }
        #endif
        let destination = destination
        let legacy = LocalFileOperations(trash: { source in
            let returned = destination.appendingPathComponent(source.lastPathComponent,
                                                              isDirectory: source.hasDirectoryPath)
            try FileManager.default.moveItem(at: source, to: returned)
            return returned
        })
        return RecoverableFileOperations(journalDirectory: journal, hooks: hooks, legacy: legacy,
                                         protecting: [state])
    }
    func coldService() -> RecoverableFileOperations {
        RecoverableFileOperations(journalDirectory: journal, protecting: [state])
    }
}

private final class GeneratedPostRenameSaveFault: @unchecked Sendable {
    private let lock = NSLock()
    private var renamed = false
    private var fired = false
    func didRename() { lock.withLock { renamed = true } }
    func beforeSaveCommit() throws {
        let fail = lock.withLock { () -> Bool in
            guard renamed, !fired else { return false }
            fired = true
            return true
        }
        if fail { throw FileOperationFailure.ioFailure }
    }
}

@Test func ownedTrashWholeGroupDeleteIsDurableAndKeepsForeignLinkTarget() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let file = try fixture.file("one", text: "generated one")
    let outside = try fixture.file("outside", text: "preserved")
    let folder = fixture.source.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let nested = try fixture.file("nested", in: folder, text: "generated nested")
    try FileManager.default.linkItem(at: nested, to: folder.appendingPathComponent("nested-hardlink"))
    try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("outside-link"),
                                               withDestinationURL: outside)
    let service = context.service()
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [file, folder]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let page = try await service.inspectOwnedTrash()
    let group = try #require(page.groups.first { $0.id == id })
    #expect(group.entries.count == 2 && group.canRestoreWholeGroup && group.canDeleteWholeGroup)
    #expect(group.entries.first?.recordedByteCount == UInt64(Data("generated one".utf8).count))
    #expect(group.entries.last?.isDirectory == true && group.entries.last?.recordedByteCount == nil)
    let plan = try await service.prepareOwnedTrashDeletion(recordID: id)
    let result = await service.permanentlyDeleteOwnedTrash(plan)
    #expect(result.result.disposition == .succeeded)
    #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("one").path))
    #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("folder").path))
    #expect(try Data(contentsOf: outside) == Data("preserved".utf8))
    let cold = try await context.coldService().inspectOwnedTrash()
    let completed = try #require(cold.groups.first { $0.id == id })
    #expect(completed.confirmedDeletionCount == 2 && !completed.canRestoreWholeGroup && !completed.canDeleteWholeGroup)
    #expect(try OperationJournal(context.journal).inspectRecord(id)?.version == 8)
    #expect((await service.undo(recordID: id)).result.disposition != .succeeded)
    #expect((await service.permanentlyDeleteOwnedTrash(plan)).result.disposition != .succeeded)
}

@Test func ownedTrashChangedPreflightPreservesUndoAndReturnedItem() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let file = try fixture.file("changed", text: "generated original")
    let folder = try fixture.legacyTrashFolder("unchanged")
    let service = context.service()
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [file, folder]))
    let id = try #require(moved.recordID)
    let plan = try await service.prepareOwnedTrashDeletion(recordID: id)
    let returned = fixture.destination.appendingPathComponent("changed")
    try Data("changed after preparation".utf8).write(to: returned)
    let result = await service.permanentlyDeleteOwnedTrash(plan)
    #expect(result.result.disposition != .succeeded)
    #expect(try OperationJournal(context.journal).inspectRecord(id)?.version == 3)
    #expect(FileManager.default.fileExists(atPath: returned.path))
    #expect(try await service.inspectOwnedTrash().groups.first?.canRestoreWholeGroup == true)
}

@Test func ownedTrashInterruptedUnlinkStaysReviewOnlyAfterColdOpen() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let folder = fixture.source.appendingPathComponent("interrupted", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    _ = try fixture.file("one", in: folder)
    _ = try fixture.file("two", in: folder)
    var hooks = RecoveryHooks()
    hooks.afterOwnedTrashUnlink = { count in if count == 1 { throw CancellationError() } }
    let service = context.service(hooks)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [folder]))
    let id = try #require(moved.recordID)
    let plan = try await service.prepareOwnedTrashDeletion(recordID: id)
    let result = await service.permanentlyDeleteOwnedTrash(plan)
    #expect(result.result.disposition != .succeeded)
    let cold = try await context.coldService().inspectOwnedTrash()
    let group = try #require(cold.groups.first { $0.id == id })
    #expect(group.reviewRequired && !group.canRestoreWholeGroup && !group.canDeleteWholeGroup)
    #expect(group.entries.first?.state == .uncertain)
    let record: JournalRecord
    do {
        let journal = try OperationJournal(context.journal)
        let inspected = try journal.inspectRecord(id)
        record = try #require(inspected)
    }
    #expect(record.version == 8 && record.state == "trashDeleteReview")
    #expect(record.steps.first?.ownedTrashStageURL != nil)
    #expect((await service.undo(recordID: id)).result.disposition != .succeeded)
    #expect((await service.recover(recordID: id)).result.disposition != .succeeded)
    do { _ = try await service.prepareOwnedTrashDeletion(recordID: id); Issue.record("v8 must not retry") }
    catch { }
}

@Test func ownedTrashLegacyCatalogCannotPreparePermanentDelete() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let file = try fixture.file("legacy")
    let service = context.service()
    let moved = await service.perform(.trash(sources: [file]))
    let id = try #require(moved.recordID)
    #expect(try await service.inspectOwnedTrash().groups.isEmpty)
    do { _ = try await service.prepareOwnedTrashDeletion(recordID: id); Issue.record("catalog 3 must refuse") }
    catch { }
    #expect(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("legacy").path))
}

@Test func ownedTrashProtectedReturnedLocationRefusesBeforeUndoInvalidation() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let folder = try fixture.legacyTrashFolder("protected")
    let state = context.state
    let legacy = LocalFileOperations(trash: { source in
        let returned = state.appendingPathComponent("returned-protected")
        try FileManager.default.moveItem(at: source, to: returned)
        return returned
    })
    let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: RecoveryHooks(),
                                            legacy: legacy, protecting: [context.state])
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [folder]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let plan = try await service.prepareOwnedTrashDeletion(recordID: id)
    let outcome = await service.permanentlyDeleteOwnedTrash(plan)
    #expect(outcome.result.disposition != .succeeded)
    #expect(try OperationJournal(context.journal).inspectRecord(id)?.version == 3)
    #expect(try Data(contentsOf: state.appendingPathComponent("returned-protected/member.txt")) == Data("original".utf8))
}

@Test func ownedTrashWholeJobRestoreRefusesOccupiedOriginalWithoutDeletingEitherItem() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let original = try fixture.file("occupied")
    let service = context.service()
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [original]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    _ = try fixture.file("occupied", text: "new occupant")
    let restored = await service.undo(recordID: id)
    #expect(restored.result.disposition != .succeeded)
    #expect(try Data(contentsOf: original) == Data("new occupant".utf8))
    #expect(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("occupied").path))
    #expect(try OperationJournal(context.journal).inspectRecord(id)?.state == "needsReview")
}

@Test func ownedTrashCancellationDrainsCurrentItemAndKeepsRemainingRecorded() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let first = try fixture.file("first")
    let second = try fixture.legacyTrashFolder("second")
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    var hooks = RecoveryHooks()
    hooks.afterOwnedTrashUnlink = { count in
        if count == 1 {
            entered.signal()
            guard release.wait(timeout: .now() + 10) == .success else { throw FileOperationFailure.unavailable }
        }
    }
    let service = context.service(hooks)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [first, second]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let plan = try await service.prepareOwnedTrashDeletion(recordID: id)
    let task = Task { await service.permanentlyDeleteOwnedTrash(plan) }
    #expect(await waitForRecoveryGate(entered))
    task.cancel(); release.signal()
    let result = await task.value
    #expect(result.result.cancellationRequested)
    #expect(result.result.items.map(\.status) == [.succeeded, .notStarted])
    let record: JournalRecord
    do {
        let journal = try OperationJournal(context.journal)
        let inspected = try journal.inspectRecord(id)
        record = try #require(inspected)
    }
    #expect(record.version == 8 && record.state == "trashDeleteReview")
    #expect(record.ownedTrash?.confirmedCount == 1 && record.ownedTrash?.retainedCount == 1)
    #expect(!FileManager.default.fileExists(atPath: context.destination.appendingPathComponent("first").path))
    #expect(try Data(contentsOf: context.destination.appendingPathComponent("second/member.txt")) == Data("original".utf8))
    let cold = try await context.coldService().inspectOwnedTrash()
    #expect(cold.groups.first?.reviewRequired == true)
}

@Test func ownedTrashStagedChildReplacementIsPreservedForReview() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let folder = fixture.source.appendingPathComponent("replace-child", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    _ = try fixture.file("one", in: folder)
    _ = try fixture.file("two", in: folder)
    let destination = context.destination
    var hooks = RecoveryHooks()
    hooks.afterOwnedTrashUnlink = { count in
        guard count == 1 else { return }
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        guard let stageName = names.first(where: { $0.hasPrefix(".traverse-owned-trash-delete-") }) else {
            throw FileOperationFailure.recoveryUncertain
        }
        let foreign = destination.appendingPathComponent(stageName)
            .appendingPathComponent("payload/one")
        try FileManager.default.removeItem(at: foreign)
        try Data("foreign generated child".utf8).write(to: foreign, options: .withoutOverwriting)
    }
    let service = context.service(hooks)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [folder]))
    let id = try #require(moved.recordID)
    let plan = try await service.prepareOwnedTrashDeletion(recordID: id)
    let result = await service.permanentlyDeleteOwnedTrash(plan)
    #expect(result.result.disposition != .succeeded)
    let record: JournalRecord
    do {
        let journal = try OperationJournal(context.journal)
        let inspected = try journal.inspectRecord(id)
        record = try #require(inspected)
    }
    let stage = try #require(record.steps.first?.ownedTrashStageURL)
    let foreign = stage.appendingPathComponent("one")
    #expect(try Data(contentsOf: foreign) == Data("foreign generated child".utf8))
    #expect(record.steps.first?.ownedTrashDeletion == .uncertain)
}

#if DEBUG
// This exercises the Debug-only synthetic metadata hook. Production Trash and
// Undo coverage below still compile and run in the optimized configuration.
@Test func ordinaryTrashCannotInheritRetainedTextDirectoryModeFromDebugHook() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("saved-version", isDirectory: true)
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("generated.txt", in: source)
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    var hooks = RecoveryHooks()
    hooks.nativeTrashQualificationMode = .retainedTextDirectoryRootNativeMetadata
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0083;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
        osAccess: Data(repeating: 0x5A, count: 72))
    final class Findings: @unchecked Sendable {
        let lock = NSLock(); var values: [NativeTrashFamilyFinding] = []
        func append(_ finding: NativeTrashFamilyFinding) { lock.withLock { values.append(finding) } }
        var snapshot: [NativeTrashFamilyFinding] { lock.withLock { values } }
    }
    let findings = Findings()
    FileOperationDiagnostics.install { event in
        if event.checkpoint == .nativeTrashFingerprint, let value = event.nativeTrashFinding {
            findings.append(value)
        }
    }
    defer { FileOperationDiagnostics.install(nil) }
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy)
    let result = await service.perform(.trash(sources: [source]), progress: { _ in })
    #expect(findings.snapshot.contains(.complete(nativeChanged: [.quarantine], osAccessAttributeChanged: true)))
    #expect(result.result.disposition == .failed)
    #expect(result.result.items.first?.status == .failed(.recoveryUncertain))
    let id = try #require(result.recordID)
    #expect(try OperationJournal(fixture.journal).inspectRecord(id)?.state == "needsReview")
    #expect(!FileManager.default.fileExists(atPath: source.path))
    #expect(FileManager.default.fileExists(atPath: target.path))
}

@Test func additiveRootDirectoryCandidateRecordsWitnessAndColdUndo() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = fixture.source.appendingPathComponent("Additive.txt", isDirectory: true)
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
    let second = fixture.source.appendingPathComponent("Other", isDirectory: true)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
    _ = try fixture.file("OtherChild.txt", in: second, text: "other generated body")
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("One.txt", in: source, text: "generated body")
    try FileManager.default.createDirectory(at: source.appendingPathComponent("Empty", isDirectory: true),
                                            withIntermediateDirectories: false)
    let mark = Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: mark, osAccess: Data(repeating: 0x5A, count: 72))
    let restoredMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0086;67000002;TraverseGenerated;00000000-0000-0000-0000-000000000002".utf8),
        osAccess: Data(repeating: 0xA5, count: 72))
    let destination = fixture.destination
    let legacy = LocalFileOperations(trash: { supplied in
        let returned = destination.appendingPathComponent(supplied.lastPathComponent,
            isDirectory: supplied.hasDirectoryPath)
        try FileManager.default.moveItem(at: supplied, to: returned)
        return returned
    })
    let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks, legacy: legacy,
                                            protecting: [context.state],
                                            nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let result = await service.perform(.trash(sources: [source, second]))
    #expect(result.result.disposition == .succeeded)
    let id = try #require(result.recordID)
    let record = try #require(try OperationJournal(context.journal).inspectRecord(id))
    #expect(record.steps.count == 2)
    let step = try #require(record.steps.first { $0.source == source })
    let after = try #require(step.after)
    let proof = try #require(step.nativeTrashRootAddition)
    #expect(record.version == 9 && record.state == "committed")
    #expect(proof.beforeRootQuarantine == nil && proof.afterRootQuarantine.length > 0)
    #expect(proof.validatesAdditiveRoot(before: step.before, after: after))
    var missingWitness = record
    missingWitness.steps[0].nativeTrashRootAddition = nil
    do { try OperationJournal.validate(missingWitness); Issue.record("v9 must require the forward witness") }
    catch { }
    #expect(try await service.inspectOwnedTrash().groups.first?.canRestoreWholeGroup == true)
    var inverseHooks = hooks
    inverseHooks.nativeTrashInverseRestoredSyntheticRootMetadata = restoredMetadata
    let cold = RecoverableFileOperations(journalDirectory: context.journal, hooks: inverseHooks,
                                         protecting: [context.state],
                                         nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    let undone = try #require(try OperationJournal(context.journal).inspectRecord(id))
    #expect(undone.state == "undone" && undone.steps.allSatisfy(\.undone))
    let restoredStep = try #require(undone.steps.first { $0.source == source })
    let actualRestored = try verifiedTree(source, cancellation: OperationCancellation(),
        nativeTrashSyntheticRootMetadata: restoredMetadata)
    #expect(restoredStep.after == actualRestored)
    #expect(restoredStep.after != proof.after)
    #expect(restoredStep.after?.identity.sameObject(as: after.identity) == true)
    let coldView = try await cold.recoveryRecords()
    #expect(coldView.records.first { $0.id == id }?.canUndo == false)
    #expect(FileManager.default.fileExists(atPath: source.appendingPathComponent("One.txt").path))
    #expect(try Data(contentsOf: source.appendingPathComponent("One.txt")) == Data("generated body".utf8))
    #expect(try Data(contentsOf: second.appendingPathComponent("OtherChild.txt")) == Data("other generated body".utf8))
    #expect(!FileManager.default.fileExists(atPath: target.path))
}

@Test func additiveRootDirectoryInversePreservesOriginalSlotCollision() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = fixture.source.appendingPathComponent("Collision", isDirectory: true)
    let target = fixture.destination.appendingPathComponent("Collision", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("Child.txt", in: source, text: "owned generated body")
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
        osAccess: Data(repeating: 0x5A, count: 72))
    hooks.nativeTrashInverseRestoredSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0086;67000002;TraverseGenerated;00000000-0000-0000-0000-000000000002".utf8))
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks,
        legacy: legacy, protecting: [context.state], nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [source]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    let sentinel = try fixture.file("Sentinel.txt", in: source, text: "collision stays")
    let cold = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks,
        protecting: [context.state], nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect((await cold.undo(recordID: id)).result.disposition != .succeeded)
    #expect(try Data(contentsOf: sentinel) == Data("collision stays".utf8))
    #expect(try Data(contentsOf: target.appendingPathComponent("Child.txt")) == Data("owned generated body".utf8))
    #expect(try OperationJournal(context.journal).inspectRecord(id)?.state == "needsReview")
}

@Test func additiveRootDirectoryInverseJournalFailureAfterRenameRequiresReview() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = fixture.source.appendingPathComponent("JournalFault", isDirectory: true)
    let target = fixture.destination.appendingPathComponent("JournalFault", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("Child.txt", in: source, text: "retained generated body")
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
        osAccess: Data(repeating: 0x5A, count: 72))
    hooks.nativeTrashInverseRestoredSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0086;67000002;TraverseGenerated;00000000-0000-0000-0000-000000000002".utf8),
        osAccess: Data(repeating: 0xA5, count: 72))
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks,
        legacy: legacy, protecting: [context.state], nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [source]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let fault = GeneratedPostRenameSaveFault()
    var inverseHooks = hooks
    inverseHooks.afterRename = { fault.didRename() }
    inverseHooks.journalHooks.beforeSaveCommit = { try fault.beforeSaveCommit() }
    let cold = RecoverableFileOperations(journalDirectory: context.journal, hooks: inverseHooks,
        protecting: [context.state], nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    let undone = await cold.undo(recordID: id)
    #expect(undone.result.disposition != .succeeded)
    #expect(undone.result.items.contains { $0.role == .job && $0.status != .succeeded })
    #expect(undone.result.items.contains { $0.role == .transfer && $0.destination == source
        && $0.status == .failed(.recoveryUncertain) })
    #expect(!undone.result.items.contains { $0.destination == source && $0.status == .notStarted })
    #expect(try Data(contentsOf: source.appendingPathComponent("Child.txt")) == Data("retained generated body".utf8))
    #expect(!FileManager.default.fileExists(atPath: target.path))
    let durable = try #require(try OperationJournal(context.journal).inspectRecord(id))
    #expect(durable.state == "needsReview")
    #expect((await RecoverableFileOperations(journalDirectory: context.journal,
        protecting: [context.state]).undo(recordID: id)).result.disposition != .succeeded)
}

@Test func additiveRootDirectoryCandidateDeletePreservesWitnessAcrossColdBarrier() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = fixture.source.appendingPathComponent("DeleteCandidate", isDirectory: true)
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("One.txt", in: source)
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
        osAccess: Data(repeating: 0x5A, count: 72))
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks, legacy: legacy,
                                            protecting: [context.state],
                                            nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .succeeded)
    let id = try #require(result.recordID)
    let cold = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks,
                                         protecting: [context.state])
    let plan = try await cold.prepareOwnedTrashDeletion(recordID: id)
    #expect((await cold.permanentlyDeleteOwnedTrash(plan)).result.disposition == .succeeded)
    let deletion = try #require(try OperationJournal(context.journal).inspectRecord(id))
    #expect(deletion.version == 10 && deletion.state == "trashDeleted")
    #expect(deletion.steps.first?.nativeTrashRootAddition != nil)
    var missing = deletion
    missing.steps[0].nativeTrashRootAddition = nil
    do { try OperationJournal.validate(missing); Issue.record("v10 must require the original forward witness") }
    catch { }
    var missingOrigin = deletion
    missingOrigin.ownedTrash?.sourceVersion = nil
    do { try OperationJournal.validate(missingOrigin); Issue.record("v10 must retain its v9 origin fence") }
    catch { }
    let reopened = RecoverableFileOperations(journalDirectory: context.journal, protecting: [context.state])
    let group = try #require(try await reopened.inspectOwnedTrash().groups.first { $0.id == id })
    #expect(group.confirmedDeletionCount == 1 && group.reviewRequired == false)
    #expect((await reopened.undo(recordID: id)).result.disposition != .succeeded)
}

@Test func additiveRootDirectoryDeleteSavesProvenRootStageImageBeforeUnlink() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = fixture.source.appendingPathComponent("StageRewrite", isDirectory: true)
    let target = fixture.destination.appendingPathComponent("StageRewrite", isDirectory: true)
    let second = fixture.source.appendingPathComponent("SecondStage", isDirectory: true)
    let secondTarget = fixture.destination.appendingPathComponent("SecondStage", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
    _ = try fixture.file("Child.txt", in: source, text: "generated payload")
    _ = try fixture.file("OtherChild.txt", in: second, text: "second generated payload")
    let mark = Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: mark, osAccess: Data(repeating: 0x5A, count: 72))
    let destination = fixture.destination
    let legacy = LocalFileOperations(trash: { supplied in
        let returned = destination.appendingPathComponent(supplied.lastPathComponent, isDirectory: true)
        try FileManager.default.moveItem(at: supplied, to: returned)
        return returned
    })
    let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks,
        legacy: legacy, protecting: [context.state], nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [source, second]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    var deleteHooks = hooks
    deleteHooks.nativeTrashDeleteStagedSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0086;67000002;TraverseGenerated;00000000-0000-0000-0000-000000000002".utf8),
        osAccess: Data(repeating: 0xA5, count: 72))
    let cold = RecoverableFileOperations(journalDirectory: context.journal, hooks: deleteHooks,
        protecting: [context.state])
    let plan = try await cold.prepareOwnedTrashDeletion(recordID: id)
    #expect((await cold.permanentlyDeleteOwnedTrash(plan)).result.disposition == .succeeded)
    let deletion = try #require(try OperationJournal(context.journal).inspectRecord(id))
    #expect(deletion.steps.count == 2)
    #expect(deletion.version == 10 && deletion.state == "trashDeleted")
    for step in deletion.steps {
        let proof = try #require(step.nativeTrashRootAddition)
        #expect(step.ownedTrashDeletion == .deleteConfirmed)
        #expect(step.after != proof.after && step.after?.identity.sameObject(as: proof.after.identity) == true)
        #expect(proof.validatesAdditiveRoot(before: step.before, after: proof.after))
    }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(!FileManager.default.fileExists(atPath: secondTarget.path))
    let reopened = RecoverableFileOperations(journalDirectory: context.journal, protecting: [context.state])
    let group = try #require(try await reopened.inspectOwnedTrash().groups.first { $0.id == id })
    #expect(group.confirmedDeletionCount == 2 && !group.reviewRequired)
}

@Test func additiveRootDirectoryDeleteRefusesOtherFamilyOrChangedDescendantBeforeUnlink() async throws {
    for changedDescendant in [false, true] {
        let fixture = try RecoveryFixture(); defer { fixture.remove() }
        let context = try GeneratedOwnedTrashContext(fixture)
        let source = fixture.source.appendingPathComponent("RefusedStage", isDirectory: true)
        let target = fixture.destination.appendingPathComponent("RefusedStage", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        _ = try fixture.file("Child.txt", in: source, text: "original generated payload")
        let mark = Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
        let access = Data(repeating: 0x5A, count: 72)
        var hooks = RecoveryHooks()
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            quarantine: mark, osAccess: access)
        let legacy = LocalFileOperations(trash: { supplied in
            try FileManager.default.moveItem(at: supplied, to: target)
            return target
        })
        let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks,
            legacy: legacy, protecting: [context.state], nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
        #expect(await service.upgradeLocalTextHistory().status == .succeeded)
        let moved = await service.perform(.trash(sources: [source]))
        #expect(moved.result.disposition == .succeeded)
        let id = try #require(moved.recordID)
        var deleteHooks = hooks
        if changedDescendant {
            deleteHooks.nativeTrashDeleteAfterStageRename = { stage in
                try Data("changed generated payload".utf8).write(
                    to: stage.appendingPathComponent("Child.txt"))
            }
        } else {
            deleteHooks.nativeTrashDeleteStagedSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
                quarantine: mark, osAccess: access, other: Data("other family".utf8))
        }
        let cold = RecoverableFileOperations(journalDirectory: context.journal, hooks: deleteHooks,
            protecting: [context.state])
        let plan = try await cold.prepareOwnedTrashDeletion(recordID: id)
        #expect((await cold.permanentlyDeleteOwnedTrash(plan)).result.disposition != .succeeded)
        let review = try #require(try OperationJournal(context.journal).inspectRecord(id))
        #expect(review.version == 10 && review.state == "trashDeleteReview")
        #expect(review.steps.first?.ownedTrashDeletion == .uncertain)
        let stage = try #require(review.steps.first?.ownedTrashStageURL)
        let body = try Data(contentsOf: stage.appendingPathComponent("Child.txt"))
        #expect(body == Data((changedDescendant ? "changed generated payload" : "original generated payload").utf8))
        #expect(!FileManager.default.fileExists(atPath: target.path))
    }
}

@Test func additiveRootDirectoryDeleteJournalFailureRetainsPrivatePayload() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = fixture.source.appendingPathComponent("StageJournalFault", isDirectory: true)
    let target = fixture.destination.appendingPathComponent("StageJournalFault", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("Child.txt", in: source, text: "retained generated payload")
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
        osAccess: Data(repeating: 0x5A, count: 72))
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks,
        legacy: legacy, protecting: [context.state], nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [source]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let fault = GeneratedPostRenameSaveFault()
    var deleteHooks = hooks
    deleteHooks.nativeTrashDeleteStagedSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0086;67000002;TraverseGenerated;00000000-0000-0000-0000-000000000002".utf8),
        osAccess: Data(repeating: 0xA5, count: 72))
    deleteHooks.nativeTrashDeleteAfterStageRename = { _ in fault.didRename() }
    deleteHooks.journalHooks.beforeSaveCommit = { try fault.beforeSaveCommit() }
    let cold = RecoverableFileOperations(journalDirectory: context.journal, hooks: deleteHooks,
        protecting: [context.state])
    let plan = try await cold.prepareOwnedTrashDeletion(recordID: id)
    #expect((await cold.permanentlyDeleteOwnedTrash(plan)).result.disposition != .succeeded)
    let review = try #require(try OperationJournal(context.journal).inspectRecord(id))
    #expect(review.version == 10 && review.state == "trashDeleteReview")
    #expect(review.steps.first?.ownedTrashDeletion == .uncertain)
    let stage = try #require(review.steps.first?.ownedTrashStageURL)
    #expect(try Data(contentsOf: stage.appendingPathComponent("Child.txt"))
        == Data("retained generated payload".utf8))
    #expect(!FileManager.default.fileExists(atPath: target.path))
    let reopened = RecoverableFileOperations(journalDirectory: context.journal, protecting: [context.state])
    #expect((await reopened.undo(recordID: id)).result.disposition != .succeeded)
}

@Test func ownedTrashStageFamilyProofAllowsOSAccessOnlyAndRefusesRemovedMark() throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("StageFamily", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("Child.txt", in: source, text: "generated stable body")
    let mark = Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    let beforeSynthetic = try NativeTrashSyntheticRootMetadata(
        quarantine: mark, osAccess: Data(repeating: 0x5A, count: 72))
    let afterSynthetic = try NativeTrashSyntheticRootMetadata(
        quarantine: mark, osAccess: Data(repeating: 0xA5, count: 72))
    let removedMark = try NativeTrashSyntheticRootMetadata(osAccess: Data(repeating: 0xA5, count: 72))
    let beforeFamilies = NativeTrashFamilyCollector()
    let before = try verifiedTree(source, cancellation: OperationCancellation(),
        nativeTrashFamilyCollector: beforeFamilies, nativeTrashSyntheticRootMetadata: beforeSynthetic)
    let afterFamilies = NativeTrashFamilyCollector()
    let after = try verifiedTree(source, cancellation: OperationCancellation(),
        nativeTrashFamilyCollector: afterFamilies, nativeTrashSyntheticRootMetadata: afterSynthetic)
    let prior = try #require(beforeFamilies.snapshot())
    let later = try #require(afterFamilies.snapshot())
    #expect(prior.permitsOwnedTrashStagingRootSecurityRewrite(comparedWith: later,
        before: before, staged: after))
    let removedFamilies = NativeTrashFamilyCollector()
    let removed = try verifiedTree(source, cancellation: OperationCancellation(),
        nativeTrashFamilyCollector: removedFamilies, nativeTrashSyntheticRootMetadata: removedMark)
    let withoutMark = try #require(removedFamilies.snapshot())
    #expect(!prior.permitsOwnedTrashStagingRootSecurityRewrite(
        comparedWith: withoutMark, before: before, staged: removed))
}

@Test func additiveRootDirectoryCandidateRefusesChangedChildAndCountsJobSeparately() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let first = fixture.source.appendingPathComponent("First.txt", isDirectory: true)
    let second = fixture.source.appendingPathComponent("Second", isDirectory: true)
    try FileManager.default.createDirectory(at: first, withIntermediateDirectories: false)
    try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
    _ = try fixture.file("One.txt", in: first)
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
        osAccess: Data(repeating: 0x5A, count: 72))
    let destination = fixture.destination
    let legacy = LocalFileOperations(trash: { supplied in
        let returned = destination.appendingPathComponent(supplied.lastPathComponent, isDirectory: true)
        try FileManager.default.moveItem(at: supplied, to: returned)
        try Data("changed generated body".utf8).write(to: returned.appendingPathComponent("One.txt"))
        return returned
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy,
                                            nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    let result = await service.perform(.trash(sources: [first, second]))
    #expect(result.result.disposition == .failed)
    #expect(result.result.items.first?.status == .failed(.recoveryUncertain))
    #expect(result.result.items.filter { $0.role == .transfer }.count == 2)
    #expect(result.result.items.filter { $0.role == .job }.count == 1)
    #expect(result.result.items.last?.status == .notStarted)
    #expect(FileManager.default.fileExists(atPath: second.path))
    let id = try #require(result.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(record.version == 9 && record.state == "needsReview")
    #expect(record.steps.isEmpty && record.trashIntents.count == 1)
}

@Test func additiveRootProofRejectsPreexistingOrRemovedRootMarkWithoutXattrWrites() throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("Marked", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    let old = try NativeTrashSyntheticRootMetadata(quarantine: Data("0086;old".utf8))
    let rewritten = try NativeTrashSyntheticRootMetadata(quarantine: Data("0082;new".utf8),
                                                         osAccess: Data(repeating: 0x5A, count: 72))
    let removed = try NativeTrashSyntheticRootMetadata(osAccess: Data(repeating: 0x5A, count: 72))
    let priorCollector = NativeTrashFamilyCollector()
    let before = try verifiedTree(source, cancellation: OperationCancellation(),
                                  nativeTrashFamilyCollector: priorCollector,
                                  nativeTrashSyntheticRootMetadata: old)
    let prior = try #require(priorCollector.snapshot())
    let changedCollector = NativeTrashFamilyCollector()
    let after = try verifiedTree(source, cancellation: OperationCancellation(),
                                 nativeTrashFamilyCollector: changedCollector,
                                 nativeTrashSyntheticRootMetadata: rewritten)
    let changed = try #require(changedCollector.snapshot())
    let rewrite = try #require(prior.rootMetadataProof(comparedWith: changed, before: before, returned: after))
    #expect(!rewrite.validatesAdditiveRoot(before: before, after: after))
    let removedCollector = NativeTrashFamilyCollector()
    let without = try verifiedTree(source, cancellation: OperationCancellation(),
                                   nativeTrashFamilyCollector: removedCollector,
                                   nativeTrashSyntheticRootMetadata: removed)
    let later = try #require(removedCollector.snapshot())
    #expect(prior.rootMetadataProof(comparedWith: later, before: before, returned: without) == nil)

    let emptyCollector = NativeTrashFamilyCollector()
    let emptyBefore = try verifiedTree(source, cancellation: OperationCancellation(),
                                       nativeTrashFamilyCollector: emptyCollector)
    let empty = try #require(emptyCollector.snapshot())
    let valid = try #require(empty.rootMetadataProof(comparedWith: changed,
        before: emptyBefore, returned: after))
    #expect(valid.validatesAdditiveRoot(before: emptyBefore, after: after))
    for field in ["afterDescendantQuarantine", "afterDescendantOSAccess", "afterDescendantIdentity"] {
        var encoded = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(valid)) as? [String: Any])
        encoded[field] = Data(repeating: 0xFF, count: 32).base64EncodedString()
        let forged = try JSONDecoder().decode(NativeTrashRootMetadataProofV4.self,
            from: JSONSerialization.data(withJSONObject: encoded))
        #expect(!forged.validatesAdditiveRoot(before: emptyBefore, after: after))
    }
}

@Test func additiveRootDirectoryCandidateRefusesReplacementAndExtraRootFamily() async throws {
    for changedIdentity in [true, false] {
        let fixture = try RecoveryFixture(); defer { fixture.remove() }
        let source = fixture.source.appendingPathComponent(changedIdentity ? "Replacement" : "ExtraFamily",
                                                           isDirectory: true)
        let target = fixture.destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        _ = try fixture.file("One.txt", in: source, text: "same generated body")
        var hooks = RecoveryHooks()
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
            osAccess: Data(repeating: 0x5A, count: 72),
            other: changedIdentity ? nil : Data("generated extra family".utf8))
        let legacy = LocalFileOperations(trash: { supplied in
            try FileManager.default.moveItem(at: supplied, to: target)
            if changedIdentity {
                let child = target.appendingPathComponent("One.txt")
                let body = try Data(contentsOf: child)
                try FileManager.default.removeItem(at: child)
                try body.write(to: child, options: .withoutOverwriting)
            }
            return target
        })
        let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy,
                                                nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
        let result = await service.perform(.trash(sources: [source]))
        #expect(result.result.disposition == .failed)
        #expect(result.result.items.first?.status == .failed(.recoveryUncertain))
        let id = try #require(result.recordID)
        let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
        #expect(record.state == "needsReview" && record.steps.isEmpty)
        #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("One.txt").path))
    }
}

@Test func additiveRootDirectoryCandidateRechecksBeforeCallAndAfterSync() async throws {
    final class Count: @unchecked Sendable {
        let lock = NSLock(); var calls = 0
        func call() { lock.withLock { calls += 1 } }
        var callCount: Int { lock.withLock { calls } }
    }
    for postSync in [false, true] {
        let fixture = try RecoveryFixture(); defer { fixture.remove() }
        let source = fixture.source.appendingPathComponent("Changing", isDirectory: true)
        let target = fixture.destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let child = try fixture.file("One.txt", in: source)
        let count = Count()
        var hooks = RecoveryHooks()
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
            osAccess: Data(repeating: 0x5A, count: 72))
        if postSync {
            hooks.beforeSync = { _ in
                try Data("changed after first verification".utf8).write(to: target.appendingPathComponent("One.txt"))
            }
        } else {
            hooks.nativeTrashBeforeSourceRecheck = {
                try Data("changed before native call".utf8).write(to: child)
            }
        }
        let legacy = LocalFileOperations(trash: { supplied in
            count.call()
            try FileManager.default.moveItem(at: supplied, to: target)
            return target
        })
        let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy,
                                                nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
        let result = await service.perform(.trash(sources: [source]))
        #expect(result.result.disposition != .succeeded)
        #expect(count.callCount == (postSync ? 1 : 0))
        let id = try #require(result.recordID)
        let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
        #expect(record.state == "needsReview" && record.steps.isEmpty)
        #expect(FileManager.default.fileExists(atPath: postSync ? target.path : source.path))
    }
}

@Test func additiveRootDirectoryColdUndoAndDeleteRequireExactRecordedAfterImage() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = fixture.source.appendingPathComponent("ChangedAfter", isDirectory: true)
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("One.txt", in: source)
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
        osAccess: Data(repeating: 0x5A, count: 72))
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks, legacy: legacy,
                                            protecting: [context.state],
                                            nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let result = await service.perform(.trash(sources: [source]))
    let id = try #require(result.recordID)
    #expect(result.result.disposition == .succeeded)
    let cold = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks,
                                         protecting: [context.state])
    let plan = try await cold.prepareOwnedTrashDeletion(recordID: id)
    try Data("changed after commit".utf8).write(to: target.appendingPathComponent("One.txt"))
    #expect((await cold.permanentlyDeleteOwnedTrash(plan)).result.disposition != .succeeded)
    #expect(try OperationJournal(context.journal).inspectRecord(id)?.version == 9)
    #expect((await cold.undo(recordID: id)).result.disposition != .succeeded)
    #expect(FileManager.default.fileExists(atPath: target.path))
    #expect(!FileManager.default.fileExists(atPath: source.path))
}

@Test func additiveRootDirectoryPrecallRejectsReplacedChildBeforeNativeMove() async throws {
    final class Calls: @unchecked Sendable {
        let lock = NSLock(); var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("SameBytes", isDirectory: true)
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    let child = try fixture.file("One.txt", in: source, text: "same generated bytes")
    let calls = Calls()
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
        osAccess: Data(repeating: 0x5A, count: 72))
    hooks.nativeTrashBeforeSourceRecheck = {
        let bytes = try Data(contentsOf: child)
        try FileManager.default.removeItem(at: child)
        try bytes.write(to: child, options: .withoutOverwriting)
    }
    let legacy = LocalFileOperations(trash: { supplied in
        calls.increment()
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy,
                                            nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition != .succeeded && calls.value == 0)
    #expect(FileManager.default.fileExists(atPath: child.path))
    let id = try #require(result.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(record.state == "needsReview" && record.steps.isEmpty)
}

@Test func ordinaryTrashDefaultsStayV3AndKeepTheExistingCatalog() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = try fixture.file("ordinary")
    let service = context.service()
    let publicDefault = RecoverableFileOperations(journalDirectory: context.journal,
                                                  protecting: [context.state])
    #expect(publicDefault.nativeTrashDirectoryAdmission == .strict)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let catalogBefore = try OperationJournal(context.journal).inspectionReadiness
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .succeeded)
    let id = try #require(result.recordID)
    #expect(try OperationJournal(context.journal).inspectRecord(id)?.version == 3)
    let catalogAfter = try OperationJournal(context.journal).inspectionReadiness
    #expect(catalogBefore == catalogAfter)
}

@Test func additiveRootDirectoryQACompositionIsExplicitAndDefaultsStayStrict() throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let ordinary = RecoverableFileOperations(journalDirectory: fixture.journal)
    let qa = RecoverableFileOperations(qualifyingAdditiveRootDirectoryTrashAt: fixture.journal)
    #expect(ordinary.nativeTrashDirectoryAdmission == .strict)
    #expect(qa.nativeTrashDirectoryAdmission == .additiveRootOnlyCandidate)
    #expect(qa.authoredZIPMetadataPolicy == .exactSource)
    #expect(qa.downloadAdoptionPolicy == .held)
    #if !MAC_EXPLORER_DISTRIBUTION
    let preview = RecoverableFileOperations(localPreviewAdditiveRootDirectoryTrashAt: fixture.journal)
    #expect(preview.nativeTrashDirectoryAdmission == .additiveRootOnlyCandidate)
    #expect(preview.authoredZIPMetadataPolicy == .exactSource)
    #expect(preview.downloadAdoptionPolicy == .held)
    let authoredPreview = RecoverableFileOperations(localPreviewAdditiveRootDirectoryTrashAt: fixture.journal,
        authoredZIPMetadataPolicy: .nativeCreate)
    #expect(authoredPreview.authoredZIPMetadataPolicy == .nativeCreate)
    #expect(authoredPreview.nativeTrashDirectoryAdmission == .additiveRootOnlyCandidate)
    #expect(authoredPreview.downloadAdoptionPolicy == .held)
    #endif
}

@Test func additiveRootCandidateFileOnlyJobKeepsV9AndColdDeleteUsesV10() async throws {
    // The Preview SPI uses native Trash. Inject the fixture's simulated Trash
    // through the existing internal seam so every mutation stays in this root.
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = try fixture.file("Only.txt", text: "generated file-only Trash")
    let destination = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: destination)
        return destination
    })
    let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: RecoveryHooks(), legacy: legacy,
                                            protecting: [context.state],
                                            nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let moved = await service.perform(.trash(sources: [source]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let forward = try #require(try OperationJournal(context.journal).inspectRecord(id))
    #expect(forward.version == 9 && forward.steps.count == 1)
    #expect(forward.steps[0].nativeTrashRootAddition == nil)
    let cold = context.coldService()
    let page = try await cold.inspectOwnedTrash()
    let group = try #require(page.groups.first { $0.id == id })
    #expect(group.canRestoreWholeGroup && group.canDeleteWholeGroup)
    let plan = try await cold.prepareOwnedTrashDeletion(recordID: id)
    #expect((await cold.permanentlyDeleteOwnedTrash(plan)).result.disposition == .succeeded)
    let deletion = try #require(try OperationJournal(context.journal).inspectRecord(id))
    #expect(deletion.version == 10 && deletion.ownedTrash?.sourceVersion == 9)
    #expect(!FileManager.default.fileExists(atPath: destination.path))
}

@Test func additiveRootDirectoryColdUndoAndDeleteRefuseChangedOrMissingMark() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let context = try GeneratedOwnedTrashContext(fixture)
    let source = fixture.source.appendingPathComponent("ColdMark", isDirectory: true)
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("One.txt", in: source)
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
        osAccess: Data(repeating: 0x5A, count: 72))
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: context.journal, hooks: hooks, legacy: legacy,
                                            protecting: [context.state],
                                            nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    #expect(await service.upgradeLocalTextHistory().status == .succeeded)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .succeeded)
    let id = try #require(result.recordID)
    var changedHooks = RecoveryHooks()
    changedHooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: Data("0082;67000002;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
        osAccess: Data(repeating: 0x5A, count: 72))
    let changed = RecoverableFileOperations(journalDirectory: context.journal, hooks: changedHooks,
                                            protecting: [context.state])
    let plan = try await changed.prepareOwnedTrashDeletion(recordID: id)
    #expect((await changed.permanentlyDeleteOwnedTrash(plan)).result.disposition != .succeeded)
    #expect(try OperationJournal(context.journal).inspectRecord(id)?.version == 9)
    let missing = RecoverableFileOperations(journalDirectory: context.journal,
                                            protecting: [context.state])
    #expect((await missing.undo(recordID: id)).result.disposition != .succeeded)
    #expect(FileManager.default.fileExists(atPath: target.path))
    #expect(!FileManager.default.fileExists(atPath: source.path))
}
#endif

@Test func recoverableCopyAndUndoRetainsCopiedObject() async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let source = try fixture.file("one")
    let service = fixture.service(prefersPrivateTransferStorage: true)
    let copied = await service.perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    #expect(copied.result.items.map(\.status) == [.succeeded])
    let id = try #require(copied.recordID)
    let inspection = try await fixture.service().recoveryRecords()
    #expect(inspection.refusedEntries.isEmpty)
    #expect(inspection.records.first?.canUndo == true)
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path) == ["one"])
    let custody = PrivateTransferStorage.url(for: fixture.journal)
    let area = try #require(inspection.records.first?.locations.first(where: {
        $0.deletingLastPathComponent() == custody && recoveryAreaID(for: $0.lastPathComponent) != nil
    }))
    let privatePayload = area.appendingPathComponent("payload")
    let reopened = fixture.service(prefersPrivateTransferStorage: true)
    #expect(await reopened.perform(.createFolder(parent: area, name: "unrelated")).result.disposition == .failed)
    let reversed = await reopened.undo(recordID: id)
    #expect(reversed.result.disposition == .succeeded)
    #expect(FileManager().fileExists(atPath: source.path))
    #expect(!FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("one").path))
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    #expect(try String(contentsOf: privatePayload, encoding: .utf8) == "original")
    #expect(try await service.recoveryRecords().records.first?.state == "undone")
}

private enum MoveRetirementFault: String, Sendable {
    case none, changedPublishedFile, replacedOriginal
}

@Test(arguments: [MoveRetirementFault.none, .changedPublishedFile, .replacedOriginal])
private func regularMoveChecksPublishedFileAndOriginalBeforeRetirement(fault: MoveRetirementFault) async throws {
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    let source = try fixture.file("original")
    let staged = try fixture.file("payload")
    let publishedURL = fixture.destination.appendingPathComponent("published")
    let journalURL = fixture.journal
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { from, _ in
        if from == source, fault == .changedPublishedFile {
            // A same-inode security/metadata change after the retention intent.
            let value = Data("changed destination".utf8)
            guard value.withUnsafeBytes({ setxattr(publishedURL.path, "com.macexplorer.generated-test",
                $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }) == 0 else { throw posixFailure() }
        }
    }
    let engine = fixture.service(hooks)
    let result = try await engine.worker(preventingMaterialization: true) { cancellation in
        let local = OrdinaryCloudAccess(chosenCloudRoots: [])
        let sourceParent = try DirectoryAnchor(source.deletingLastPathComponent(), resolve: false)
        let publishedParent = try DirectoryAnchor(publishedURL.deletingLastPathComponent(), resolve: false)
        try #require(sourceParent.device == publishedParent.device)
        let original = try ContinuationGuard.observe(source, cancellation: cancellation, budget: .init(), cloudAccess: local)
        let journal = try OperationJournal(journalURL, cancellation: cancellation)
        let record = try journal.beginEdit(operation: "Move")
        try journal.save(record)
        // Real local publication and retention renames exercise the same guard.
        // This fixture does not enter cross-volume planning or change a device ID.
        let segment = cancellation.segment()
        try engine.renameStep(staged, publishedURL, record: record, journal: journal, cancellation: segment,
            ordinaryCloudAccess: local)
        let publication = try #require(record.steps.last?.after)
        let area = try engine.recoveryArea(in: sourceParent, record: record, journal: journal, ordinaryCloudAccess: local)
        let retained = area.url.appendingPathComponent("source")
        let displaced = sourceParent.url.appendingPathComponent("held-original")
        var submitted = false
        func retire() throws {
            try engine.renameStep(source, retained, expectedTree: original.tree, expectedGuard: original,
                expectedSourceParent: sourceParent.identity, expectedDestinationParent: area.identity,
                record: record, journal: journal, cancellation: segment,
                // In the replacement control, isolate the explicit pinned/name
                // check from the ordinary cloud policy's independent name check.
                ordinaryCloudAccess: fault == .replacedOriginal ? nil : local,
                validatePublishedMove: {
                    try engine.requirePublishedRegularMoveFile(publication, at: publishedURL, in: publishedParent,
                        cancellation: segment, cloudAccess: local)
                    if fault == .replacedOriginal {
                        try FileManager().moveItem(at: source, to: displaced)
                        try Data("original".utf8).write(to: source, options: .withoutOverwriting)
                    }
                }, observeRenameSubmission: { submitted = $0 })
        }
        if fault == .none {
            try retire()
            #expect(submitted)
            record.setState("committed")
            try journal.save(record)
            #expect(!FileManager().fileExists(atPath: source.path))
            #expect(original.tree.matches(try verifiedTree(retained, cancellation: segment)))
        } else {
            let failure: FileOperationFailure = fault == .changedPublishedFile ? .recoveryUncertain : .sourceChanged
            #expect(throws: failure) { try retire() }
            #expect(!submitted)
            #expect(!FileManager().fileExists(atPath: retained.path))
            let stillHeld = fault == .replacedOriginal ? displaced : source
            #expect(original.tree.matches(try verifiedTree(stillHeld, cancellation: segment)))
            #expect(try Data(contentsOf: source) == Data("original".utf8))
        }
        return record.id
    }
    // Reopen the closed store and verify the exact acknowledged step frontier.
    let cold = try #require(try OperationJournal(journalURL).inspectRecord(result))
    #expect(cold.state == (fault == .none ? "committed" : "needsReview"))
    try #require(cold.steps.count == 2)
    #expect(cold.steps[0].after != nil)
    #expect((cold.steps[1].after != nil) == (fault == .none))
}

@Test func privateCopyStorageStatusRefusesOrdinaryFolderWithoutPreparingHistory() async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let directory = try DirectoryAnchor(fixture.destination, resolve: false)
    guard let volume = try PersistentVolumeBinding.qualified(in: directory) else { return }
    let engine = fixture.service(prefersPrivateTransferStorage: true)
    let file = try fixture.file("Existing.txt", in: fixture.destination)

    await #expect(throws: FileOperationFailure.copyStorageUnavailable) {
        try await engine.privateCopyStorageStatus(on: fixture.destination, volumeID: volume.uuidValue, excluding: [])
    }

    let state = try #require(fixture.privateState)
    #expect(try FileManager().contentsOfDirectory(atPath: state.path).isEmpty)
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path) == [file.lastPathComponent])
    #expect(try String(contentsOf: file, encoding: .utf8) == "original")
}

@Test func privateTransferStorageRefusalPreservesForeignSiblingAndUsesDestination() async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let foreign = PrivateTransferStorage.url(for: fixture.journal)
    let foreignBytes = Data("another app’s data".utf8)
    try foreignBytes.write(to: foreign, options: .withoutOverwriting)
    let source = try fixture.file("one")
    let service = fixture.service(prefersPrivateTransferStorage: true)
    let result = await service.perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    #expect(result.result.disposition == .succeeded)
    #expect(try Data(contentsOf: foreign) == foreignBytes)
    let id = try #require(result.recordID)
    let inspection = try await fixture.service().recoveryRecords()
    #expect(inspection.records.first?.locations.contains {
        $0.deletingLastPathComponent().path == fixture.destination.path && recoveryAreaID(for: $0.lastPathComponent) != nil
    } == true)
    #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
}

@Test func privateTransferStorageRejectsAReplacementBetweenBatchItems() async throws {
    let fixture = try RecoveryFixture(withPrivateState: true)
    defer { fixture.remove() }
    let first = try fixture.file("one")
    let second = try fixture.file("two")
    let published = fixture.destination.appendingPathComponent("one")
    let withheld = fixture.destination.appendingPathComponent("two")
    let root = PrivateTransferStorage.url(for: fixture.journal)
    let originalRoot = try #require(fixture.privateState).appendingPathComponent("held-root", isDirectory: true)
    let marker = ".traverse-operation-payloads-owner"
    var hooks = RecoveryHooks()
    hooks.journalHooks.afterSaveCommit = {
        let files = FileManager()
        guard files.fileExists(atPath: published.path), !files.fileExists(atPath: originalRoot.path) else { return }
        try files.moveItem(at: root, to: originalRoot)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try files.copyItem(at: originalRoot.appendingPathComponent(marker), to: root.appendingPathComponent(marker))
    }
    let result = await fixture.service(hooks, prefersPrivateTransferStorage: true)
        .perform(.copy(sources: [first, second], destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    #expect(result.transferIsSettled && result.result.items.map(\.status) == [.succeeded, .failed(.copyStorageUnavailable)])
    #expect(result.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
    let records = try await fixture.service().recoveryRecords().records
    let record = try #require(records.first { $0.id == id })
    #expect(record.canUndo && !record.canRecover && record.transferRefusedBeforePublication)
    #expect(try Data(contentsOf: published) == Data(contentsOf: first))
    #expect(try Data(contentsOf: second) == Data("original".utf8))
    #expect(try FileManager().contentsOfDirectory(atPath: root.path) == [marker])
    #expect(!FileManager().fileExists(atPath: withheld.path))

    let rejected = originalRoot.deletingLastPathComponent().appendingPathComponent("rejected-root", isDirectory: true)
    try FileManager().moveItem(at: root, to: rejected)
    try FileManager().moveItem(at: originalRoot, to: root)
    #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: published.path))
    #expect(try FileManager().contentsOfDirectory(atPath: rejected.path) == [marker])
}

@Test func interruptedPrivateRootReservationDoesNotBlockASeparateCopy() async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let state = try #require(fixture.privateState)
    let custody = PrivateTransferStorage.url(for: fixture.journal)
    let interruptedReservation: URL
    do {
        let journal = try OperationJournal(fixture.journal)
        let destination = try DirectoryAnchor(fixture.destination)
        let prepared = PrivateTransferStorage.prepare(for: destination, journal: journal,
            cloud: .init(chosenCloudRoots: []), afterReserve: { throw FileOperationFailure.outOfSpace })
        #expect(prepared == nil && !FileManager.default.fileExists(atPath: custody.path))
        let entries = try FileManager.default.contentsOfDirectory(at: state, includingPropertiesForKeys: nil)
        interruptedReservation = try #require(entries.first { $0.lastPathComponent.hasPrefix(".traverse-private-root-") })
    }
    let source = try fixture.file("one")
    let result = await fixture.service(prefersPrivateTransferStorage: true)
        .perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    #expect(result.result.disposition == .succeeded)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path) == ["one"])
    #expect(FileManager.default.fileExists(atPath: custody.path))
    #expect(try FileManager.default.contentsOfDirectory(atPath: interruptedReservation.path).isEmpty)
}

@Test func trashPagesCountOnlyTrashGroupsAcrossUnrelatedJobs() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let trash = fixture.destination
    let legacy = LocalFileOperations(trash: { source in
        let returned = trash.appendingPathComponent(source.lastPathComponent)
        try FileManager().moveItem(at: source, to: returned)
        return returned
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(),
                                            legacy: legacy, nativeTrashPolicy: .regularFilesOnly)
    let first = try fixture.file("one")
    let second = try fixture.file("two")
    let older = await service.perform(.trash(sources: [first]))
    #expect(older.result.disposition == .succeeded)
    for index in 1...9 {
        #expect(await service.perform(.createFolder(parent: fixture.source, name: "Folder \(index)")).result.disposition == .succeeded)
    }
    let newer = await service.perform(.trash(sources: [second]))
    #expect(newer.result.disposition == .succeeded)
    #expect(await service.perform(.createFolder(parent: fixture.source, name: "Most Recent")).result.disposition == .succeeded)
    let page = try await service.inspectOwnedTrash(limit: 1)
    #expect(page.groups.map(\.id) == [try #require(newer.recordID)])
    let cursor = try #require(page.nextCursor)
    let earlier = try await service.inspectOwnedTrash(after: cursor, limit: 1)
    #expect(earlier.groups.map(\.id) == [try #require(older.recordID)])
    #expect(earlier.nextCursor == nil)
    #expect(try await service.inspectExistingHistory(limit: 1).records.first?.operation != "Move to Trash")
}

@Test func recoverableMoveAndRenameUndo() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let service = fixture.service()
    let moved = await service.perform(.move(sources: [source], destinationDirectory: fixture.destination))
    #expect(moved.result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: source.path))
    let undone = await service.undo(recordID: try #require(moved.recordID))
    #expect(undone.result.disposition == .succeeded)
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    let renamed = await service.perform(.rename(source: source, name: "renamed"))
    #expect(renamed.result.disposition == .succeeded)
    #expect(await service.undo(recordID: try #require(renamed.recordID)).result.disposition == .succeeded)
}

@Test func recoverableCreateUndoRefusesAddedChildren() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let service = fixture.service()
    let created = await service.perform(.createFolder(parent: fixture.destination, name: "new"))
    #expect(created.result.disposition == .succeeded)
    _ = try fixture.file("child", in: fixture.destination.appendingPathComponent("new"))
    let undone = await service.undo(recordID: try #require(created.recordID))
    #expect(undone.result.disposition == .failed)
    #expect(FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("new/child").path))
}

@Test func newFolderUsesPrivateStorageAndUndoAfterReopening() async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let service = fixture.service(prefersPrivateTransferStorage: true)
    let created = await service.perform(.createFolder(parent: fixture.destination, name: "New Folder"))
    #expect(created.result.disposition == .succeeded)
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path) == ["New Folder"])
    let id = try #require(created.recordID)
    let reopened = fixture.service()
    #expect(await reopened.undo(recordID: id).result.disposition == .succeeded)
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
}

@Test(arguments: [false, true])
func explicitReplaceRestoresDisplacedOriginalOnUndo(privateStorage: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: privateStorage); defer { fixture.remove() }
    let source = try fixture.file("one", text: "incoming")
    let target = try fixture.file("one", in: fixture.destination, text: "displaced")
    let service = fixture.service(prefersPrivateTransferStorage: privateStorage)
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: false)
    let conflict = try #require(plan.conflicts.first)
    let result = await service.perform(plan, resolutions: [conflict.id: .replace])
    #expect(result.result.disposition == .succeeded)
    #expect(try String(contentsOf: target, encoding: .utf8) == "incoming")
    if privateStorage { #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path) == ["one"]) }
    #expect(await fixture.service().undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
    #expect(try String(contentsOf: target, encoding: .utf8) == "displaced")
}

@Test func replaceConsentRejectsChangedDestination() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let target = try fixture.file("one", in: fixture.destination)
    let service = fixture.service()
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: false)
    try Data("changed".utf8).write(to: target)
    let result = await service.perform(plan, resolutions: [try #require(plan.conflicts.first).id: .replace])
    #expect(result.result.disposition == .failed)
    #expect(result.result.items.first?.status == .failed(.destinationChanged))
    #expect(result.transferIsSettled && result.recordID == nil)
    #expect(try await fixture.service().inspectExistingHistory().records.isEmpty)
    #expect(try String(contentsOf: target, encoding: .utf8) == "changed")
}

@Test(arguments: [false, true])
func ordinaryColdUndoRefusesAChosenCloudRootBeforeChangingTheRecord(_ move: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true)
    defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("Original Folder", isDirectory: true)
    try FileManager().createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("member.txt", in: source, text: "ordinary transfer")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
    let worker = fixture.service(prefersPrivateTransferStorage: true)
    let plan = try await worker.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: move)
    let performed = await worker.perform(plan)
    #expect(performed.result.disposition == .succeeded)
    let id = try #require(performed.recordID)
    let saved = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    let changed = OSAllocatedUnfairLock(initialState: 0)
    let cold = fixture.service(.init(afterRename: { changed.withLock { $0 += 1 } }))
    for root in move ? [fixture.source, fixture.destination] : [fixture.destination] {
        let blocked = await cold.undo(recordID: id, chosenCloudRoots: [root])
        #expect(blocked.result.items.first?.status == .failed(.cloudOperationUnsupported))
        #expect(blocked.transferIsSettled && blocked.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
        #expect(changed.withLock { $0 } == 0)
        let retained = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
        #expect(retained.state == "committed" && retained.revision == saved.revision)
        #expect(try String(contentsOf: target.appendingPathComponent("member.txt"), encoding: .utf8) == "ordinary transfer")
    }
    let undone = await cold.undo(recordID: id)
    #expect(undone.result.disposition == .succeeded)
    #expect(changed.withLock { $0 } == 1)
    #expect(!FileManager().fileExists(atPath: target.path))
    #expect(try String(contentsOf: source.appendingPathComponent("member.txt"), encoding: .utf8) == "ordinary transfer")
}

@Test func interruptedOrdinaryMoveRecoveryLeavesAChosenCloudDestinationUntouched() async throws {
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    let source = try fixture.file("one", text: "interrupted move")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let worker = fixture.service(.init(beforeSync: { path in
        if path.path == target.path { throw FileOperationFailure.ioFailure }
    }))
    let plan = try await worker.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: true)
    let interrupted = await worker.perform(plan)
    let id = try #require(interrupted.recordID)
    let saved = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(saved.state == "needsReview" && saved.steps.count == 1 && saved.steps.first?.after == nil)
    let cold = fixture.service()
    let blocked = await cold.recover(recordID: id, chosenCloudRoots: [fixture.destination])
    #expect(blocked.result.items.first?.status == .failed(.cloudOperationUnsupported))
    #expect(blocked.transferIsSettled && blocked.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
    let unchanged = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(unchanged.revision == saved.revision && unchanged.state == saved.state && unchanged.steps.first?.after == nil)
    #expect(try String(contentsOf: target, encoding: .utf8) == "interrupted move")
    #expect(!FileManager().fileExists(atPath: source.path))
    let restored = await cold.recover(recordID: id)
    #expect(restored.result.disposition == .succeeded)
    #expect(try String(contentsOf: source, encoding: .utf8) == "interrupted move")
    #expect(!FileManager().fileExists(atPath: target.path))
}

@Test func ordinaryColdUndoRefusesAReplacementBeforeSubmittingTheInverseRename() async throws {
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    let source = try fixture.file("CloudStorage", text: "exact bytes")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let worker = fixture.service()
    let plan = try await worker.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: true)
    let performed = await worker.perform(plan)
    #expect(performed.result.disposition == .succeeded)
    let id = try #require(performed.recordID)
    let original = try verifiedTree(target, cancellation: .init())
    let held = fixture.destination.appendingPathComponent("Held Original")
    let renames = OSAllocatedUnfairLock(initialState: 0)
    let cold = fixture.service(.init(beforeExclusiveRename: { from, to in
        guard from.path == target.path, to.path == source.path else { throw FileOperationFailure.invalidRequest }
        try FileManager().moveItem(at: target, to: held)
        try Data("exact bytes".utf8).write(to: target, options: .withoutOverwriting)
    }, afterRename: { renames.withLock { $0 += 1 } }))
    let refused = await cold.undo(recordID: id)
    #expect(refused.result.items.first?.status == .failed(.sourceChanged) && !refused.transferIsSettled)
    #expect(renames.withLock { $0 } == 0 && !FileManager().fileExists(atPath: source.path))
    #expect(try original.matches(verifiedTree(held, cancellation: .init())))
    #expect(try String(contentsOf: target, encoding: .utf8) == "exact bytes")
    #expect(try OperationJournal(fixture.journal).inspectRecord(id)?.state == "needsReview")
}

@Test(arguments: [false, true])
func independentLargeMoveJoinsSourceReadersBeforePublication(_ stop: Bool) async throws {
    guard ProcessInfo.processInfo.activeProcessorCount >= 4 else { return }
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    guard try PersistentVolumeBinding.qualified(in: DirectoryAnchor(fixture.destination, resolve: false)) != nil else { return }
    let bytes = Data(repeating: 0x69, count: 8 << 20)
    let changed = Data(repeating: 0x7a, count: bytes.count)
    let sources = try (0..<4).map { index in
        let file = fixture.source.appendingPathComponent("large-move-\(index)")
        try bytes.write(to: file, options: .withoutOverwriting)
        return file
    }
    let occupied = sources[3]
    let originalIdentities = try sources.map { try observeObject($0).snapshot }
    let lanes = OSAllocatedUnfairLock(initialState: Set<Int>())
    let changes = OSAllocatedUnfairLock(initialState: false)
    let renames = OSAllocatedUnfairLock(initialState: 0)
    var hooks = RecoveryHooks(afterRename: { renames.withLock { $0 += 1 } })
    hooks.beforeMoveSourceVerificationLane = { lane, cancellation in
        _ = lanes.withLock { $0.insert(lane) }
        guard lane == 1 else { return }
        if stop { cancellation.cancel() }
        else {
            changes.withLock { value in
                do { try changed.write(to: occupied); value = true }
                catch { value = false }
            }
        }
    }
    let service = fixture.service(hooks)
    let plan = try await service.prepareTransfer(sources: sources, destinationDirectory: fixture.destination, move: true)
    let result = await service.perform(plan)
    #expect(lanes.withLock { $0 } == [0, 1])
    #expect(renames.withLock { $0 } == (stop ? 0 : 3))
    #expect(result.transferIsSettled)
    let targets = sources.map { fixture.destination.appendingPathComponent($0.lastPathComponent) }
    if stop {
        #expect(result.result.cancellationRequested && result.recordID == nil)
        #expect(try await service.inspectExistingHistory().records.isEmpty)
        #expect(targets.allSatisfy { !FileManager().fileExists(atPath: $0.path) })
    } else {
        #expect(changes.withLock { $0 })
        #expect(result.result.items.filter { $0.role == .transfer && $0.status == .succeeded }.count == 3)
        #expect(result.result.items.first(where: { $0.source == occupied })?.status == .failed(.sourceChanged))
        #expect(!FileManager().fileExists(atPath: targets[3].path))
        for index in 0..<3 {
            #expect(try Data(contentsOf: targets[index]) == bytes)
            #expect(try observeObject(targets[index]).snapshot.sameObject(as: originalIdentities[index]))
        }
        let id = try #require(result.recordID)
        #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
    }
    for source in sources { #expect(try Data(contentsOf: source) == (!stop && source == occupied ? changed : bytes)) }
}

@Test(arguments: [false, true])
func independentMoveUndoDrainsItsReadersBeforeAnyInverseIntent(_ stop: Bool) async throws {
    guard ProcessInfo.processInfo.activeProcessorCount >= 4 else { return }
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    let parent = try DirectoryAnchor(fixture.destination, resolve: false)
    guard try PersistentVolumeBinding.qualified(in: parent) != nil else { return }
    let bytes = Data(repeating: 0x74, count: 8 << 20)
    let sources = try (0..<4).map { index in
        let file = fixture.source.appendingPathComponent("item-\(index)")
        try bytes.write(to: file, options: .withoutOverwriting)
        return file
    }
    let worker = fixture.service()
    let plan = try await worker.prepareTransfer(sources: sources, destinationDirectory: fixture.destination, move: true)
    let moved = await worker.perform(plan)
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let before = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    let targets = sources.map { fixture.destination.appendingPathComponent($0.lastPathComponent) }
    let altered = targets[2]
    if !stop {
        let date = try #require(try altered.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        try Data(repeating: 0x66, count: bytes.count).write(to: altered)
        try FileManager().setAttributes([.modificationDate: date], ofItemAtPath: altered.path)
    }
    let lanes = OSAllocatedUnfairLock(initialState: Set<Int>())
    let renames = OSAllocatedUnfairLock(initialState: 0)
    var hooks = RecoveryHooks(afterRename: { renames.withLock { $0 += 1 } })
    hooks.beforeMoveUndoVerificationLane = { lane, cancellation in
        _ = lanes.withLock { $0.insert(lane) }
        if stop && lane == 1 { cancellation.cancel() }
    }
    let refused = await fixture.service(hooks).undo(recordID: id)
    #expect(refused.result.items.first?.status == (stop ? .cancelled : .failed(.sourceChanged)))
    #expect(refused.transferIsSettled == stop)
    #expect(lanes.withLock { $0 } == [0, 1] && renames.withLock { $0 } == 0)
    #expect(sources.allSatisfy { !FileManager().fileExists(atPath: $0.path) })
    for target in targets where stop || target != altered { #expect(try Data(contentsOf: target) == bytes) }
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(record.steps.allSatisfy { !$0.undone })
    #expect(stop ? record.state == "committed" && record.revision == before.revision : record.state == "needsReview")
}

@Test(arguments: [FileOperationFailure.sourceChanged, .destinationChanged, .cloudOperationUnsupported])
func reviewedTransferRefusalLeavesTheQueueSafeToContinue(refusal: FileOperationFailure) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let source = try fixture.file("One.txt")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let service = fixture.service(prefersPrivateTransferStorage: true)
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: false)
    var cloudRoots: [URL] = []
    switch refusal {
    case .sourceChanged:
        try FileManager().moveItem(at: source, to: fixture.source.appendingPathComponent("Old One.txt"))
        _ = try fixture.file(source.lastPathComponent)
    case .destinationChanged:
        try FileManager().moveItem(at: fixture.destination, to: fixture.root.appendingPathComponent("Old Destination"))
        try FileManager().createDirectory(at: fixture.destination, withIntermediateDirectories: false)
    case .cloudOperationUnsupported:
        cloudRoots = [fixture.destination]
    default: Issue.record("Unexpected refusal fixture")
    }
    let result = await service.perform(plan, chosenCloudRoots: cloudRoots)
    #expect(result.result.items.first?.status == .failed(refusal))
    #expect(result.transferIsSettled && result.recordID == nil)
    #expect(try await fixture.service().inspectExistingHistory().records.isEmpty)
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    #expect(!FileManager().fileExists(atPath: target.path))
    let independent = try fixture.file("Independent.txt")
    let independentPlan = try await service.prepareTransfer(sources: [independent], destinationDirectory: fixture.destination, move: false)
    let later = await service.perform(independentPlan)
    #expect(later.result.disposition == .succeeded && later.transferIsSettled)
}

@Test func transferCatalogSaveFailureDoesNotMasqueradeAsAnInputRefusal() async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let source = try fixture.file("One.txt")
    var hooks = RecoveryHooks()
    hooks.journalHooks.beforeSaveCommit = { throw FileOperationFailure.sourceChanged }
    let service = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: false)
    let result = await service.perform(plan)
    #expect(result.result.items.first?.status == .failed(.sourceChanged))
    #expect(!result.transferIsSettled && result.recordID == nil)
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    #expect(try await fixture.service().inspectExistingHistory().records.isEmpty)
}

@Test(arguments: [false, true])
func preparedTransferRefusedAtWorkerEntryNeedsNoRecovery(move: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let source = try fixture.file("One.txt")
    let refuseActivity = OSAllocatedUnfairLock(initialState: false)
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, activity: {
        guard !refuseActivity.withLock({ $0 }) else { throw FileOperationFailure.unavailable }
        return true
    })
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: move)
    refuseActivity.withLock { $0 = true }
    let result = await service.perform(plan)
    #expect(result.result.items.map(\.status) == [.failed(.unavailable), .notStarted])
    #expect(result.transferIsSettled && result.recordID == nil && result.continuation == nil)
    #expect(result.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    refuseActivity.withLock { $0 = false }
    #expect(try await service.inspectExistingHistory().records.isEmpty)
}

@Test func undoRejectsEditedCopiedBytesAndPreservesBoth() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let service = fixture.service()
    let copied = await service.perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    #expect(copied.result.disposition == .succeeded)
    let target = fixture.destination.appendingPathComponent("one")
    try Data("modified".utf8).write(to: target)
    #expect(await service.undo(recordID: try #require(copied.recordID)).result.disposition == .failed)
    #expect(try String(contentsOf: target, encoding: .utf8) == "modified")
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
}

@Test func mergePreservesSiblingsAndRequiresNestedConflictChoices() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let folder = fixture.source.appendingPathComponent("folder")
    let target = fixture.destination.appendingPathComponent("folder")
    for url in [folder, target] { try FileManager().createDirectory(at: url, withIntermediateDirectories: false) }
    _ = try fixture.file("new", in: folder)
    _ = try fixture.file("same", in: folder, text: "incoming")
    _ = try fixture.file("same", in: target, text: "old")
    let untouched = try fixture.file("untouched", in: target)
    let service = fixture.service()
    let plan = try await service.prepareTransfer(sources: [folder], destinationDirectory: fixture.destination, move: false)
    #expect(plan.conflicts.count == 2)
    let root = try #require(plan.conflicts.first(where: { $0.canMerge }))
    let leaf = try #require(plan.conflicts.first(where: { !$0.canMerge }))
    #expect(await service.perform(plan, resolutions: [root.id: .merge]).result.disposition == .failed)
    let result = await service.perform(plan, resolutions: [root.id: .merge, leaf.id: .skip])
    #expect(result.result.disposition == .succeeded)
    #expect(try String(contentsOf: untouched, encoding: .utf8) == "original")
    #expect(try String(contentsOf: target.appendingPathComponent("same"), encoding: .utf8) == "old")
    #expect(await service.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: target.appendingPathComponent("new").path))
    #expect(FileManager().fileExists(atPath: untouched.path))
}

@Test func packageConflictsAreOpaqueAndCannotMerge() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("Thing.app")
    let target = fixture.destination.appendingPathComponent("Thing.app")
    for url in [source, target] { try FileManager().createDirectory(at: url, withIntermediateDirectories: false) }
    let plan = try await fixture.service().prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: false)
    #expect(plan.conflicts.count == 1)
    #expect(plan.conflicts.first?.canMerge == false)
}

@Test func journalRejectsForeignSymlinkAndFIFOWithoutBlocking() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let service = fixture.service()
    _ = try await service.recoveryRecords()
    let foreign = fixture.journal.appendingPathComponent("foreign")
    try FileManager().createSymbolicLink(at: foreign, withDestinationURL: fixture.source)
    let fifo = fixture.journal.appendingPathComponent("fifo")
    #expect(mkfifo(fifo.path, 0o600) == 0)
    let inspected = try await service.recoveryRecords()
    #expect(Set(inspected.refusedEntries.map(\.lastPathComponent)) == ["foreign", "fifo"])
}

@Test func corruptLatestJournalDoesNotFallBackToCommittedRevision() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let service = fixture.service()
    let owner: UUID
    do { owner = try OperationJournal(fixture.journal).owner }
    let id = UUID()
    var record = JournalRecord(version: 1, owner: owner, id: id, operation: "Copy")
    record.state = "committed"
    let anchor = try DirectoryAnchor(fixture.journal, resolve: false)
    try OperationJournal.writeExclusive(try JSONEncoder().encode(record), name: "\(id.uuidString)-000000.json", anchor: anchor)
    let latest = fixture.journal.appendingPathComponent("\(id.uuidString)-000001.json")
    try OperationJournal.writeExclusive(Data("broken".utf8), name: latest.lastPathComponent, anchor: anchor)
    let records = try await service.recoveryRecords()
    #expect(records.records.isEmpty)
    #expect(records.refusedEntries == [latest])
    #expect(await service.undo(recordID: id).result.disposition == .failed)
}

@Test func explicitRecoveryReconcilesUncommittedRenameAndRollsBack() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let target = fixture.destination.appendingPathComponent("one")
    var journal: OperationJournal? = try OperationJournal(fixture.journal)
    let from = try DirectoryAnchor(fixture.source)
    let to = try DirectoryAnchor(fixture.destination)
    let fingerprint = try verifiedTree(source, cancellation: OperationCancellation())
    var record = JournalRecord(version: 1, owner: journal!.owner, id: UUID(), operation: "Move")
    record.steps = [JournalStep(source: source, destination: target, sourceParent: from.identity, destinationParent: to.identity, before: fingerprint)]
    record.state = "mutating"; record.locations = [source, target]
    try journal!.saveSnapshot(&record)
    journal = nil
    try exclusiveRename(from: from.fd, name: "one", to: to.fd, name: "one")
    let service = fixture.service()
    #expect(try await service.recoveryRecords().records.first?.canRecover == true)
    #expect(await service.recover(recordID: record.id).result.disposition == .succeeded)
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    #expect(!FileManager().fileExists(atPath: target.path))
}

@Test func recoveryRefusesAmbiguousOccupants() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let target = fixture.destination.appendingPathComponent("one")
    var journal: OperationJournal? = try OperationJournal(fixture.journal)
    let from = try DirectoryAnchor(fixture.source)
    let to = try DirectoryAnchor(fixture.destination)
    let fingerprint = try verifiedTree(source, cancellation: OperationCancellation())
    var record = JournalRecord(version: 1, owner: journal!.owner, id: UUID(), operation: "Move")
    record.steps = [JournalStep(source: source, destination: target, sourceParent: from.identity, destinationParent: to.identity, before: fingerprint)]
    record.state = "mutating"; record.locations = [source, target]
    try journal!.saveSnapshot(&record)
    journal = nil
    _ = try fixture.file("one", in: fixture.destination, text: "unrelated")
    #expect(await fixture.service().recover(recordID: record.id).result.disposition == .failed)
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    #expect(try String(contentsOf: target, encoding: .utf8) == "unrelated")
}

@Test func successfulFixtureTrashUndoRestoresExactItem() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let trash = fixture.root.appendingPathComponent("fixture-trash")
    try FileManager().createDirectory(at: trash, withIntermediateDirectories: false)
    let legacy = LocalFileOperations(trash: { source in
        let target = trash.appendingPathComponent(source.lastPathComponent)
        try FileManager().moveItem(at: source, to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: source.path))
    #expect(await service.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["MAC_EXPLORER_RECOVERY_CRASH_PHASE"] != nil,
               "Explicit subprocess crash qualification worker only."))
func recoveryCrashQualificationWorker() async throws {
    let environment = ProcessInfo.processInfo.environment
    let phase = try #require(environment["MAC_EXPLORER_RECOVERY_CRASH_PHASE"])
    let path = try #require(environment["MAC_EXPLORER_RECOVERY_CRASH_ROOT"])
    let root = URL(fileURLWithPath: path, isDirectory: true)
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let base = repository.appendingPathComponent(".build/test-fixtures")
    guard root.deletingLastPathComponent().path == base.path,
          root.lastPathComponent.hasPrefix("recovery-crash-"),
          UUID(uuidString: String(root.lastPathComponent.dropFirst("recovery-crash-".count))) != nil,
          base.resolvingSymlinksInPath().path == base.path else { throw FileOperationFailure.invalidRequest }
    let marker = root.appendingPathComponent(".mac-explorer-owned-recovery-crash-fixture")
    let markerData = Data("MacExplorer owned recovery crash fixture v1\n\(root.lastPathComponent)\n".utf8)
    let source = root.appendingPathComponent("source")
    let destination = root.appendingPathComponent("destination")
    let item = source.appendingPathComponent("owned.txt")
    let target = destination.appendingPathComponent("owned.txt")
    if phase == "intent" || phase == "renamed" {
        try FileManager().createDirectory(at: base, withIntermediateDirectories: true)
        guard mkdir(root.path, 0o700) == 0 else { throw FileOperationFailure.conflict }
        try markerData.write(to: marker, options: .withoutOverwriting)
        for url in [source, destination] { try FileManager().createDirectory(at: url, withIntermediateDirectories: false) }
        try Data("generated crash fixture".utf8).write(to: item, options: .withoutOverwriting)
    } else {
        _ = try DirectoryAnchor(root, resolve: false)
        var attributes = stat()
        guard lstat(marker.path, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG,
              attributes.st_nlink == 1, attributes.st_uid == geteuid(), try Data(contentsOf: marker) == markerData else {
            throw FileOperationFailure.invalidRequest
        }
    }
    var hooks = RecoveryHooks()
    if phase == "intent" {
        hooks.afterIntent = {
            let summary: [String: String] = ["phase": phase, "pid": String(getpid()), "terminationCode": "86"]
            try! JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
                .write(to: root.appendingPathComponent("termination-summary.json"), options: .withoutOverwriting)
            _exit(86)
        }
    }
    if phase == "renamed" {
        hooks.afterRename = {
            let summary: [String: String] = ["phase": phase, "pid": String(getpid()), "terminationCode": "86"]
            try! JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
                .write(to: root.appendingPathComponent("termination-summary.json"), options: .withoutOverwriting)
            _exit(86)
        }
    }
    let service = RecoverableFileOperations(journalDirectory: root.appendingPathComponent("journal"), hooks: hooks)
    if phase == "intent" || phase == "renamed" {
        _ = await service.perform(.move(sources: [item], destinationDirectory: destination))
        Issue.record("Crash worker unexpectedly returned before its requested termination boundary.")
    } else {
        let inspection = try await service.recoveryRecords()
        #expect(inspection.refusedEntries.isEmpty)
        let record = try #require(inspection.records.first)
        #expect(record.canRecover)
        if phase == "recover" {
            let outcome = await service.recover(recordID: record.id)
            #expect(outcome.result.disposition == .succeeded)
            #expect(try String(contentsOf: item, encoding: .utf8) == "generated crash fixture")
            #expect(!FileManager().fileExists(atPath: target.path))
        } else { #expect(phase == "inspect") }
        let summary: [String: String] = ["phase": phase, "pid": String(getpid()), "recordID": record.id.uuidString,
                                       "sourcePresent": String(FileManager().fileExists(atPath: item.path)),
                                       "destinationPresent": String(FileManager().fileExists(atPath: target.path))]
        try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys]).write(to: root.appendingPathComponent("\(phase)-summary.json"), options: .withoutOverwriting)
    }
}

@Test(arguments: [false, true])
func recoverableRenameRacePreservesSubstitutedOccupantAndReportsActualOriginal(afterAdmission: Bool) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let held = fixture.source.appendingPathComponent("held-original")
    let replaceSource: @Sendable () -> Void = {
        try! FileManager().moveItem(at: source, to: held)
        try! Data("substituted".utf8).write(to: source, options: .withoutOverwriting)
    }
    var hooks = RecoveryHooks()
    if afterAdmission { hooks.beforeRename = replaceSource }
    else { hooks.beforeExclusiveRename = { _, _ in replaceSource() } }
    let service = fixture.service(hooks)
    let result = await service.perform(.move(sources: [source], destinationDirectory: fixture.destination))
    #expect(result.result.items.map(\.status) == [.failed(afterAdmission ? .recoveryUncertain : .sourceChanged)])
    #expect(try String(contentsOf: held, encoding: .utf8) == "original")
    let destination = fixture.destination.appendingPathComponent("one")
    if afterAdmission {
        #expect(try String(contentsOf: destination, encoding: .utf8) == "substituted")
        #expect(!FileManager().fileExists(atPath: source.path))
    } else {
        #expect(try String(contentsOf: source, encoding: .utf8) == "substituted")
        #expect(!FileManager().fileExists(atPath: destination.path))
    }
    let record = try #require(try await fixture.service().recoveryRecords().records.first)
    #expect(record.state == "needsReview")
    #expect(record.locations.contains(held))
    #expect(await fixture.service().recover(recordID: record.id).result.disposition == .failed)
}

@Test func undoRenameReadbackPreservesUnexpectedOccupantAndTracksOriginal() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let forward = await fixture.service().perform(.move(sources: [source], destinationDirectory: fixture.destination))
    #expect(forward.result.disposition == .succeeded)
    let target = fixture.destination.appendingPathComponent("one")
    let held = fixture.destination.appendingPathComponent("held-original")
    let undo = fixture.service(RecoveryHooks(afterRename: {
        try! FileManager().moveItem(at: source, to: held)
        try! Data("substituted".utf8).write(to: source, options: .withoutOverwriting)
    }))
    let id = try #require(forward.recordID)
    let result = await undo.undo(recordID: id)
    #expect(result.result.items.contains { $0.status == .failed(.recoveryUncertain) })
    #expect(!result.transferIsSettled && !FileManager().fileExists(atPath: target.path))
    #expect(try String(contentsOf: source, encoding: .utf8) == "substituted")
    #expect(try String(contentsOf: held, encoding: .utf8) == "original")
    let record = try #require(try await fixture.service().recoveryRecords().records.first { $0.id == id })
    #expect(record.state == "needsReview" && record.locations.contains(held))
}

@Test(arguments: [false, true], [false, true])
func stoppedTransferUndoRetainsRetryOnlyBeforeTheFirstRename(move: Bool, partial: Bool) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let sources = try ["One.txt", "Two.txt"].map { try fixture.file($0) }
    let transfer: FileOperationRequest = move
        ? .move(sources: sources, destinationDirectory: fixture.destination)
        : .copy(sources: sources, destinationDirectory: fixture.destination)
    let forward = await fixture.service().perform(transfer)
    #expect(forward.result.disposition == .succeeded)
    let id = try #require(forward.recordID)
    let outputs = forward.result.items.compactMap(\.destination)
    try #require(outputs.count == 2)
    let target = outputs[partial ? 0 : 1]
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let service = fixture.service(RecoveryHooks(beforeExclusiveRename: { source, _ in
        guard source == target else { return }
        entered.signal()
        _ = release.wait(timeout: .now() + 10)
    }))
    let work = Task { await service.undo(recordID: id) }
    let reached = await waitForRecoveryGate(entered)
    work.cancel()
    release.signal()
    try #require(reached)
    let stopped = await work.value
    #expect(stopped.result.cancellationRequested)
    #expect(stopped.result.items.contains(where: { $0.status == .cancelled }))
    #expect(stopped.transferIsSettled == !partial)
    for (index, output) in outputs.enumerated() {
        let original = try #require(forward.result.items[index].source)
        let undone = partial && index == 1
        if !move || undone {
            #expect(try String(contentsOf: original, encoding: .utf8) == "original")
        } else {
            #expect(!FileManager.default.fileExists(atPath: original.path))
        }
        if !undone {
            #expect(try String(contentsOf: output, encoding: .utf8) == "original")
        } else {
            #expect(!FileManager.default.fileExists(atPath: output.path))
        }
    }
    #expect(FileManager.default.fileExists(atPath: outputs[0].path))
    #expect(FileManager.default.fileExists(atPath: outputs[1].path) == !partial)
    let cold = fixture.service()
    let history = try await cold.inspectExistingHistory()
    let record = try #require(history.records.first { $0.id == id })
    #expect(record.canUndo == !partial && history.unfinishedCount == (partial ? 1 : 0))
    if !partial {
        #expect(stopped.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(outputs.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(try sources.allSatisfy { try String(contentsOf: $0, encoding: .utf8) == "original" })
    }
}

@Test(arguments: [false, true])
func stoppedOrdinaryUndoBeforeTheWorkerKeepsHistoryUnchanged(move: Bool) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let files = try ["One.txt", "Two.txt"].map { try fixture.file($0) }
    let request: FileOperationRequest = move ? .move(sources: files, destinationDirectory: fixture.destination)
        : .copy(sources: files, destinationDirectory: fixture.destination)
    let engine = fixture.service()
    let copied = await engine.perform(request)
    try #require(copied.result.disposition == .succeeded)
    let id = try #require(copied.recordID)
    let original = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    let stopped = await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return await engine.undo(recordID: id)
    }.value
    #expect(stopped.result.disposition == .cancelled && stopped.result.cancellationRequested)
    #expect(stopped.recordID == nil && stopped.transferIsSettled)
    #expect(stopped.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
    let after = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(after.state == "committed" && after.revision == original.revision)
    for file in files {
        #expect(FileManager.default.fileExists(atPath: file.path) == !move)
        let output = fixture.destination.appendingPathComponent(file.lastPathComponent)
        #expect(try Data(contentsOf: output) == Data("original".utf8))
    }
    let reopened = fixture.service()
    let history = try await reopened.inspectExistingHistory()
    #expect(history.unfinishedCount == 0 && history.records.first { $0.id == id }?.canUndo == true)
    #expect(await reopened.undo(recordID: id).result.disposition == .succeeded)
    for file in files { #expect(try Data(contentsOf: file) == Data("original".utf8)) }
}

@Test func conflictReplacementBetweenConsentAndCommitPreservesForeignDestination() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let target = try fixture.file("one", in: fixture.destination, text: "old")
    let held = fixture.destination.appendingPathComponent("held-old")
    let service = fixture.service(RecoveryHooks(beforeCommit: {
        try! FileManager().moveItem(at: target, to: held)
        try! Data("foreign".utf8).write(to: target, options: .withoutOverwriting)
    }))
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: false)
    let result = await service.perform(plan, resolutions: [try #require(plan.conflicts.first).id: .replace])
    #expect(result.result.items.map(\.status) == [.failed(.destinationChanged)])
    #expect(try String(contentsOf: target, encoding: .utf8) == "foreign")
    #expect(try String(contentsOf: held, encoding: .utf8) == "old")
    let history = try await fixture.service().recoveryRecords()
    #expect(history.unfinishedCount == 0)
    #expect(history.records.first?.transferRefusedBeforePublication == true)
}

@Test(arguments: [false, true])
func lateCopyCollisionPreservesOccupantAndContinuesIndependentItems(atExclusiveCall: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let first = try fixture.file("A.txt"), second = try fixture.file("B.txt", text: "copy me")
    let occupied = fixture.destination.appendingPathComponent("A.txt")
    let copied = fixture.destination.appendingPathComponent("B.txt")
    let service = fixture.service(RecoveryHooks(beforeExclusiveRename: { _, target in
        if atExclusiveCall && target == occupied { try Data("foreign".utf8).write(to: occupied, options: .withoutOverwriting) }
    }, beforeCommit: {
        if !atExclusiveCall { try? Data("foreign".utf8).write(to: occupied, options: .withoutOverwriting) }
    }), prefersPrivateTransferStorage: true)
    let plan = try await service.prepareTransfer(sources: [first, second], destinationDirectory: fixture.destination, move: false)
    let result = await service.perform(plan)
    #expect(result.result.disposition == .partial)
    #expect(result.transferIsSettled)
    #expect(result.result.items.map(\.status) == [.failed(.conflict), .succeeded])
    #expect(result.result.items.first?.recoveryURLs.isEmpty == true)
    #expect(try String(contentsOf: occupied, encoding: .utf8) == "foreign")
    #expect(try String(contentsOf: copied, encoding: .utf8) == "copy me")

    let reopened = fixture.service()
    let history = try await reopened.recoveryRecords()
    #expect(history.unfinishedCount == 0)
    #expect(history.records.first?.transferRefusedBeforePublication == true)
    #expect(history.records.first?.canUndo == true)
    let undone = await reopened.undo(recordID: try #require(result.recordID))
    #expect(undone.result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: copied.path))
    #expect(try String(contentsOf: occupied, encoding: .utf8) == "foreign")
}

enum IndependentTransferRefusal: CaseIterable, Sendable { case replacedSource, occupiedTarget, bothMissing, afterAdmission }

@Test(arguments: IndependentTransferRefusal.allCases, [false, true])
func independentFilesContinueAfterARefusedInput(_ refusal: IndependentTransferRefusal, move: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let first = try fixture.file("First.txt", text: "first contents")
    let second = try fixture.file("Second.txt", text: "second contents")
    let held = fixture.source.appendingPathComponent("Original.txt")
    let firstTarget = fixture.destination.appendingPathComponent(first.lastPathComponent)
    let secondTarget = fixture.destination.appendingPathComponent(second.lastPathComponent)
    let replaceSource: @Sendable () throws -> Void = {
        try FileManager.default.moveItem(at: first, to: held)
        try Data("replacement".utf8).write(to: first, options: .withoutOverwriting)
    }
    var hooks = RecoveryHooks()
    if refusal == .afterAdmission { hooks.afterAdmission = { try! replaceSource() } }
    let forward = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let plan = try await forward.prepareTransfer(sources: [first, second], destinationDirectory: fixture.destination, move: move)
    switch refusal {
    case .replacedSource: try replaceSource()
    case .occupiedTarget: try Data("occupant".utf8).write(to: secondTarget, options: .withoutOverwriting)
    case .bothMissing:
        try FileManager.default.removeItem(at: first)
        try FileManager.default.removeItem(at: second)
    case .afterAdmission: break
    }

    let result = await forward.perform(plan)
    #expect(result.transferIsSettled && result.continuation == nil)
    #expect(result.result.items.compactMap(\.source) == [first, second])
    #expect(result.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
    let cold = fixture.service()
    let history = try await cold.inspectExistingHistory()
    #expect(history.unfinishedCount == 0)
    if refusal == .bothMissing {
        #expect(result.result.items.map(\.status) == [.failed(.sourceChanged), .failed(.sourceChanged)])
        #expect(result.recordID == nil)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
        return
    }

    let record = try #require(history.records.first)
    #expect(record.id == result.recordID && record.canUndo && record.transferRefusedBeforePublication)
    if refusal == .occupiedTarget {
        #expect(result.result.items.map(\.status) == [.succeeded, .failed(.conflict)])
        #expect(try String(contentsOf: firstTarget, encoding: .utf8) == "first contents")
        #expect(FileManager.default.fileExists(atPath: first.path) == !move)
        #expect(await cold.undo(recordID: record.id).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: firstTarget.path))
        #expect(try String(contentsOf: first, encoding: .utf8) == "first contents")
        #expect(try String(contentsOf: secondTarget, encoding: .utf8) == "occupant")
    } else {
        #expect(result.result.items.map(\.status) == [.failed(.sourceChanged), .succeeded])
        #expect(!FileManager.default.fileExists(atPath: firstTarget.path))
        #expect(try String(contentsOf: secondTarget, encoding: .utf8) == "second contents")
        #expect(FileManager.default.fileExists(atPath: second.path) == !move)
        #expect(await cold.undo(recordID: record.id).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: secondTarget.path))
        #expect(try String(contentsOf: first, encoding: .utf8) == "replacement")
        #expect(try String(contentsOf: held, encoding: .utf8) == "first contents")
    }
    #expect(try String(contentsOf: second, encoding: .utf8) == "second contents")
}

@Test(arguments: [false, true], [false, true])
func independentTransferSourceChangeSettlesOnlyBeforePublication(afterPublication: Bool, move: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let first = try fixture.file("A.txt"), second = try fixture.file("B.txt", text: "independent")
    let held = first.deletingLastPathComponent().appendingPathComponent("Held.txt")
    let firstTarget = fixture.destination.appendingPathComponent(first.lastPathComponent)
    let secondTarget = fixture.destination.appendingPathComponent(second.lastPathComponent)
    var hooks = RecoveryHooks()
    hooks.beforeCommit = {
        guard !afterPublication, !FileManager().fileExists(atPath: held.path) else { return }
        try! FileManager().moveItem(at: first, to: held)
        try! Data("replacement".utf8).write(to: first, options: .withoutOverwriting)
    }
    hooks.beforeSync = { location in
        if afterPublication && location == firstTarget { throw FileOperationFailure.sourceChanged }
    }
    let forward = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let plan = try await forward.prepareTransfer(sources: [first, second], destinationDirectory: fixture.destination, move: move)
    let outcome = await forward.perform(plan)
    #expect(outcome.transferIsSettled == !afterPublication)
    #expect(outcome.result.items.map(\.status) == [.failed(.sourceChanged), afterPublication ? .notStarted : .succeeded])

    let cold = fixture.service()
    let history = try await cold.inspectExistingHistory()
    let id = try #require(outcome.recordID)
    let record = try #require(history.records.first { $0.id == id })
    #expect(history.unfinishedCount == (afterPublication ? 1 : 0))
    #expect(record.transferRefusedBeforePublication == !afterPublication)
    if afterPublication {
        #expect(try String(contentsOf: firstTarget, encoding: .utf8) == "original")
        #expect(FileManager.default.fileExists(atPath: first.path) == !move)
        #expect(try String(contentsOf: second, encoding: .utf8) == "independent")
        #expect(!FileManager().fileExists(atPath: secondTarget.path))
    } else {
        #expect(outcome.result.items[0].recoveryURLs.isEmpty)
        #expect(!FileManager().fileExists(atPath: firstTarget.path))
        #expect(try String(contentsOf: first, encoding: .utf8) == "replacement")
        #expect(try String(contentsOf: held, encoding: .utf8) == "original")
        #expect(try String(contentsOf: secondTarget, encoding: .utf8) == "independent")
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: secondTarget.path))
        #expect(try String(contentsOf: first, encoding: .utf8) == "replacement")
        #expect(try String(contentsOf: second, encoding: .utf8) == "independent")
    }
}

@Test(arguments: [false, true])
func exclusiveCopyRefusalSettlesOnlyWhenPublicationNeverHappened(afterPublication: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let source = try fixture.file("One.txt")
    let target = fixture.destination.appendingPathComponent("One.txt")
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, destination in
        if !afterPublication { try Data("new occupant".utf8).write(to: destination, options: .withoutOverwriting) }
    }
    hooks.beforeSync = { location in
        if afterPublication && location == target { throw FileOperationFailure.conflict }
    }
    let service = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: false)
    let outcome = await service.perform(plan)
    #expect(outcome.result.items.map(\.status) == [.failed(.conflict)])
    #expect(outcome.transferIsSettled == !afterPublication)
    #expect(try String(contentsOf: target, encoding: .utf8) == (afterPublication ? "original" : "new occupant"))
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    let cold = fixture.service()
    let recordID = try #require(outcome.recordID)
    let history = try await cold.inspectExistingHistory()
    let record = try #require(history.records.first(where: { $0.id == recordID }))
    #expect(history.unfinishedCount == (afterPublication ? 1 : 0))
    #expect(record.transferRefusedBeforePublication == !afterPublication)
    #expect(!record.canUndo)
    if !afterPublication {
        let undo = await cold.undo(recordID: recordID)
        #expect(undo.result.items.map(\.status) == [.failed(.invalidRequest)])
        #expect(try String(contentsOf: target, encoding: .utf8) == "new occupant")
        #expect(try await cold.retentionRecord(recordID: recordID).canCleanup)
    }
}

@Test(arguments: [false, true])
func exclusiveConflictSettlesAdjacentStagingAndSameVolumeMove(move: Bool) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let first = try fixture.file("First.txt"), second = try fixture.file("Second.txt", text: "independent")
    let occupied = fixture.destination.appendingPathComponent(first.lastPathComponent)
    let target = fixture.destination.appendingPathComponent(second.lastPathComponent)
    let forward = fixture.service(RecoveryHooks(beforeExclusiveRename: { _, destination in
        if destination == occupied { try Data("new occupant".utf8).write(to: occupied, options: .withoutOverwriting) }
    }))
    let plan = try await forward.prepareTransfer(sources: [first, second], destinationDirectory: fixture.destination, move: move)
    let outcome = await forward.perform(plan)
    #expect(outcome.transferIsSettled)
    #expect(outcome.result.items.map(\.status) == [.failed(.conflict), .succeeded])
    #expect(try String(contentsOf: first, encoding: .utf8) == "original")
    #expect(try String(contentsOf: occupied, encoding: .utf8) == "new occupant")
    #expect(try String(contentsOf: target, encoding: .utf8) == "independent")
    #expect(FileManager.default.fileExists(atPath: second.path) == !move)

    let cold = fixture.service()
    let id = try #require(outcome.recordID)
    let history = try await cold.inspectExistingHistory()
    #expect(history.unfinishedCount == 0)
    #expect(history.records.first?.transferRefusedBeforePublication == true)
    #expect(history.records.first?.canUndo == true)
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    #expect(try String(contentsOf: second, encoding: .utf8) == "independent")
    #expect(try String(contentsOf: occupied, encoding: .utf8) == "new occupant")
    #expect(!FileManager.default.fileExists(atPath: target.path))
}

enum NewFolderConflictBoundary: CaseIterable, Sendable { case beforePublication, exclusiveCall, changedStage, afterPublication }

@Test(arguments: NewFolderConflictBoundary.allCases)
func privateEmptyFolderSettlesOnlyAnUnchangedRefusal(_ boundary: NewFolderConflictBoundary) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let target = fixture.destination.appendingPathComponent("New Folder", isDirectory: false)
    let occupant = Data("independent destination".utf8)
    var hooks = RecoveryHooks()
    switch boundary {
    case .beforePublication:
        hooks.afterIntent = { try! occupant.write(to: target, options: .withoutOverwriting) }
    case .exclusiveCall:
        hooks.beforeRename = { try! occupant.write(to: target, options: .withoutOverwriting) }
    case .changedStage:
        hooks.beforeExclusiveRename = { source, destination in
            guard destination.path == target.path else { return }
            try Data("preserved staged item".utf8).write(to: source.appendingPathComponent("Another Item"), options: .withoutOverwriting)
            try occupant.write(to: target, options: .withoutOverwriting)
        }
    case .afterPublication:
        hooks.beforeSync = { location in
            if location.path == target.path { throw FileOperationFailure.conflict }
        }
    }
    let result = await fixture.service(hooks, prefersPrivateTransferStorage: true)
        .perform(.createFolder(parent: fixture.destination, name: target.lastPathComponent))
    let id = try #require(result.recordID)
    let cold = fixture.service()
    let history = try await cold.inspectExistingHistory()
    let record = try #require(history.records.first(where: { $0.id == id }))
    let settled = boundary == .beforePublication || boundary == .exclusiveCall
    #expect(record.creationRefusedBeforePublication == settled && !record.canUndo)
    #expect(history.unfinishedCount == (settled ? 0 : 1))
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path) == [target.lastPathComponent])
    if boundary == .afterPublication {
        #expect(result.result.items.first?.status == .failed(.recoveryUncertain))
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    } else {
        #expect(try Data(contentsOf: target) == occupant)
    }
    if boundary == .changedStage {
        let payload = try #require(record.locations.first(where: { $0.lastPathComponent == "payload" }))
        #expect(try String(contentsOf: payload.appendingPathComponent("Another Item"), encoding: .utf8) == "preserved staged item")
    }
    if settled {
        #expect(result.result.items.first?.status == .failed(.conflict) && result.result.items.first?.recoveryURLs == [])
        #expect(try await cold.retentionRecord(recordID: id).canCleanup)
    }
}

@Test(arguments: [false, true])
func privateEmptyFolderStopSettlesOnlyTheVerifiedStage(changedStage: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let target = fixture.destination.appendingPathComponent("New Folder")
    let bytes = Data("preserved staged item".utf8)
    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    var hooks = RecoveryHooks()
    if changedStage {
        hooks.beforeExclusiveRename = { source, destination in
            guard destination.path == target.path else { return }
            try bytes.write(to: source.appendingPathComponent("Another Item"), options: .withoutOverwriting)
            throw CancellationError()
        }
    } else {
        hooks.afterIntent = {
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }
    }
    let forward = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let task = Task { await forward.perform(.createFolder(parent: fixture.destination, name: target.lastPathComponent)) }
    if !changedStage {
        let reached = await waitForRecoveryGate(entered)
        task.cancel()
        release.signal()
        try #require(reached)
    }
    let result = await task.value
    let id = try #require(result.recordID)
    let cold = fixture.service()
    let history = try await cold.inspectExistingHistory()
    let record = try #require(history.records.first(where: { $0.id == id }))
    #expect(record.creationStoppedBeforePublication == !changedStage)
    #expect(!record.creationRefusedBeforePublication && !record.canUndo)
    #expect(history.unfinishedCount == (changedStage ? 1 : 0))
    #expect(result.result.items.first?.status == .cancelled)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    if changedStage {
        let payload = try #require(record.locations.first(where: { $0.lastPathComponent == "payload" }))
        #expect(try Data(contentsOf: payload.appendingPathComponent("Another Item")) == bytes)
    } else {
        #expect(result.result.cancellationRequested && result.result.items.first?.recoveryURLs == [])
        #expect(try await cold.retentionRecord(recordID: id).canCleanup)
        let undo = await cold.undo(recordID: id)
        #expect(undo.result.items.map(\.status) == [.failed(.invalidRequest)])
    }
}

@Test(arguments: [false, true])
func interruptedCopyChecksRecordedLocationsWithoutChangingItsJournal(published: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let source = try fixture.file("Source.txt")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, destination in
        if !published && destination == target {
            try Data("unrelated".utf8).write(to: target, options: .withoutOverwriting)
            throw FileOperationFailure.ioFailure
        }
    }
    hooks.beforeSync = { location in
        if published && location == target { throw FileOperationFailure.ioFailure }
    }
    let forward = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let result = await forward.perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let cold = fixture.service()
    let before = try await cold.inspectExistingHistory()
    let request = try #require(before.records.first(where: { $0.id == id })?.locationCheck)
    let report = try await cold.checkRecoveryLocations(request)
    #expect(report.from.isRecoveryStorage && !report.to.isRecoveryStorage)
    #expect(report.from.status == (published ? .vacant : .recordedItem))
    #expect(report.to.status == (published ? .recordedItem : .differentItem))
    #expect(report.to.url == target)
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    #expect(try String(contentsOf: target, encoding: .utf8) == (published ? "original" : "unrelated"))

    if published {
        try Data("edited in place".utf8).write(to: target)
        #expect(try await cold.checkRecoveryLocations(request).to.status == .recordedItemWithChangedMetadata)
    }
    let previous = fixture.root.appendingPathComponent("Old destination", isDirectory: true)
    try FileManager.default.moveItem(at: fixture.destination, to: previous)
    try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: false)
    #expect(try await cold.checkRecoveryLocations(request).to.status == .unavailable)
    let after = try await cold.inspectExistingHistory()
    #expect(after.unfinishedCount == before.unfinishedCount)
    #expect(after.records.first(where: { $0.id == id })?.locationCheck == request)
    let stale = OperationRecoveryLocationRequest(recordID: id, owner: request.owner, revision: request.revision + 1)
    await #expect(throws: FileOperationFailure.sourceChanged) { try await cold.checkRecoveryLocations(stale) }
}

private enum PublishedFileCopyReviewCase: CaseIterable, Sendable {
    case exact, changedOutput, twoFiles, stillStaged, adjacent
}

@Test(arguments: PublishedFileCopyReviewCase.allCases)
private func verifiesOnlyASingleRecordedPrivateFileCopy(_ mode: PublishedFileCopyReviewCase) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let source = try fixture.file("First.txt")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let sources = mode == .twoFiles ? [source, try fixture.file("Second.txt")] : [source]
    let hooks = RecoveryHooks(beforeSync: { location in
        if mode != .stillStaged && location == target { throw FileOperationFailure.ioFailure }
    }, beforeExclusiveRename: { _, destination in
        if mode == .stillStaged && destination == target { throw FileOperationFailure.ioFailure }
    })
    let forward = fixture.service(hooks, prefersPrivateTransferStorage: mode != .adjacent)
    let outcome = await forward.perform(.copy(sources: sources, destinationDirectory: fixture.destination))
    try #require(outcome.result.disposition == .failed)
    let id = try #require(outcome.recordID)
    let cold = fixture.service()
    let history = try await cold.inspectExistingHistory()
    let request = try #require(history.records.first(where: { $0.id == id })?.locationCheck)
    let report = try await cold.checkRecoveryLocations(request)
    switch mode {
    case .exact, .changedOutput:
        #expect(report.verification == .publishedOutput && report.to.url == target)
    case .twoFiles, .stillStaged, .adjacent:
        #expect(report.verification == nil)
        let refusal: FileOperationFailure = mode == .stillStaged ? .unsupported : .sourceChanged
        await #expect(throws: refusal) {
            try await cold.verifyPublishedRecoveryOutput(request, excluding: [])
        }
    }
    if mode == .stillStaged {
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await cold.finishStagedRecoveryOutput(request, excluding: [])
        }
        #expect(report.from.status == .recordedItem && report.to.status == .vacant)
    }
    if mode == .changedOutput {
        try Data("changed!".utf8).write(to: target)
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await cold.verifyPublishedRecoveryOutput(request, excluding: [])
        }
        #expect(try String(contentsOf: target, encoding: .utf8) == "changed!")
    }
    guard mode == .exact else {
        #expect(try await cold.inspectExistingHistory().unfinishedCount == history.unfinishedCount)
        #expect(try String(contentsOf: source, encoding: .utf8) == "original")
        return
    }
    try Data("later source edit".utf8).write(to: source)
    try await cold.verifyPublishedRecoveryOutput(request, excluding: [])
    #expect(try await cold.inspectExistingHistory().unfinishedCount == 0)
    #expect(try String(contentsOf: target, encoding: .utf8) == "original")
    let undone = await fixture.service().undo(recordID: id)
    #expect(undone.result.disposition == .succeeded && !FileManager.default.fileExists(atPath: target.path))
    #expect(try String(contentsOf: source, encoding: .utf8) == "later source edit")
}

private enum PublishedFolderReviewCase: CaseIterable, Sendable {
    case exact, newChild, replacement, occupiedStage, chosenSyncFolder, adjacentStage
}

@Test(arguments: PublishedFolderReviewCase.allCases)
private func verifiesOnlyAnUnchangedPrivatelyStagedEmptyFolder(_ scenario: PublishedFolderReviewCase) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let target = fixture.destination.appendingPathComponent("Published Folder", isDirectory: true)
    let hooks = RecoveryHooks(beforeSync: { url in
        if url.path == target.path { throw FileOperationFailure.ioFailure }
    })
    let forward = fixture.service(hooks, prefersPrivateTransferStorage: scenario != .adjacentStage)
    let result = await forward.perform(.createFolder(parent: fixture.destination, name: target.lastPathComponent))
    let id = try #require(result.recordID)
    #expect(result.result.disposition == .failed)
    let cold = fixture.service()
    let history = try await cold.inspectExistingHistory()
    let record = try #require(history.records.first(where: { $0.id == id }))
    let request = try #require(record.locationCheck)
    let locations = try await cold.checkRecoveryLocations(request)
    #expect(locations.from.status == .vacant && locations.to.status == .recordedItem)
    #expect(locations.canVerifyPublishedOutput == (scenario != .adjacentStage))

    let child = target.appendingPathComponent("Later Item.txt")
    let stageOccupant = locations.from.url.appendingPathComponent("Other Item.txt")
    switch scenario {
    case .newChild:
        try Data("keep this".utf8).write(to: child, options: .withoutOverwriting)
    case .replacement:
        try FileManager().moveItem(at: target, to: fixture.root.appendingPathComponent("Earlier Folder"))
        try FileManager().createDirectory(at: target, withIntermediateDirectories: false)
    case .occupiedStage:
        try FileManager().createDirectory(at: locations.from.url, withIntermediateDirectories: false)
        try Data("unrelated stage occupant".utf8).write(to: stageOccupant, options: .withoutOverwriting)
    default: break
    }
    if scenario != .exact {
        let excluded = scenario == .chosenSyncFolder ? [fixture.destination] : []
        await #expect(throws: FileOperationFailure.self) {
            try await cold.verifyPublishedRecoveryOutput(request, excluding: excluded)
        }
        #expect(try await cold.inspectExistingHistory().unfinishedCount == 1)
        #expect(FileManager().fileExists(atPath: target.path))
        if scenario == .newChild { #expect(try String(contentsOf: child, encoding: .utf8) == "keep this") }
        if scenario == .occupiedStage {
            #expect(try String(contentsOf: stageOccupant, encoding: .utf8) == "unrelated stage occupant")
        }
        return
    }

    try await cold.verifyPublishedRecoveryOutput(request, excluding: [])
    #expect(try await cold.inspectExistingHistory().unfinishedCount == 0)
    #expect(try await cold.inspectExistingHistory().records.first(where: { $0.id == id })?.canUndo == true)
    #expect(try FileManager().contentsOfDirectory(atPath: target.path).isEmpty)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await cold.verifyPublishedRecoveryOutput(request, excluding: [])
    }
    #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: target.path))
}

@Test(arguments: [false, true])
func verifiesPrivatelyStagedSaveAsAgainstTheRecordedBytes(changed: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let target = fixture.destination.appendingPathComponent("Draft.txt")
    let forward = fixture.service(RecoveryHooks(beforeSync: { url in
        if url.path == target.path { throw FileOperationFailure.ioFailure }
    }), prefersPrivateTransferStorage: true)
    #expect(await forward.upgradeLocalTextHistory().status == .succeeded)
    let body = try TextDocumentValue.original(Data("draft\n".utf8))
    let plan = try await forward.prepareLocalTextSaveAs(contents: body, generation: UUID(),
        destinationDirectory: fixture.destination, name: target.lastPathComponent)
    guard case .uncertain(let publication) = await forward.performLocalTextSaveAs(plan) else {
        Issue.record("The injected Save As interruption did not leave an output to review.")
        return
    }
    let id = try #require(publication.recordID)
    let cold = fixture.service()
    let pending = try await cold.inspectExistingHistory()
    let request = try #require(pending.records.first(where: { $0.id == id })?.locationCheck)
    if changed {
        var before = stat()
        try #require(lstat(target.path, &before) == 0)
        let newBody = Data("later\n".utf8)
        try newBody.write(to: target)
        var times = [before.st_atimespec, before.st_mtimespec]
        try #require(utimensat(AT_FDCWD, target.path, &times, 0) == 0)
        #expect(try await cold.checkRecoveryLocations(request).canVerifyPublishedOutput)
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await cold.verifyPublishedRecoveryOutput(request, excluding: [])
        }
        #expect(try Data(contentsOf: target) == newBody)
        #expect(try await cold.inspectExistingHistory().unfinishedCount == 1)
    } else {
        #expect(try await cold.checkRecoveryLocations(request).canVerifyPublishedOutput)
        try await cold.verifyPublishedRecoveryOutput(request, excluding: [])
        #expect(try Data(contentsOf: target) == body.encoded)
        #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: target.path))
    }
}

private enum FinishStagedFolderCase: CaseIterable, Sendable {
    case saved, occupied, changedStage, replacedParent, stopped, submittedUncertain
}

@Test(arguments: FinishStagedFolderCase.allCases)
private func finishesAnInterruptedPrivatelyStagedFolderOnce(_ scenario: FinishStagedFolderCase) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let target = fixture.destination.appendingPathComponent("Staged Folder", isDirectory: true)
    let forward = fixture.service(RecoveryHooks(beforeExclusiveRename: { _, _ in throw FileOperationFailure.ioFailure }),
        prefersPrivateTransferStorage: true)
    let initial = await forward.perform(.createFolder(parent: fixture.destination, name: target.lastPathComponent))
    let id = try #require(initial.recordID)
    let cold = fixture.service()
    let pending = try await cold.inspectExistingHistory()
    let request = try #require(pending.records.first(where: { $0.id == id })?.locationCheck)
    let report = try await cold.checkRecoveryLocations(request)
    #expect(report.verification == .finishSaving && report.from.status == .recordedItem && report.to.status == .vacant)
    let stage = report.from.url, parent = fixture.destination
    let heldParent = fixture.root.appendingPathComponent("Recorded Destination", isDirectory: true)
    let occupant = Data("unrelated item".utf8)
    var hooks = RecoveryHooks()
    switch scenario {
    case .saved: break
    case .occupied:
        hooks.beforeExclusiveRename = { _, _ in
            try occupant.write(to: URL(fileURLWithPath: target.path), options: .withoutOverwriting)
        }
    case .changedStage:
        hooks.beforeExclusiveRename = { input, _ in
            try occupant.write(to: input.appendingPathComponent("Other Item.txt"), options: .withoutOverwriting)
        }
    case .replacedParent:
        hooks.beforeExclusiveRename = { _, _ in
            try FileManager().moveItem(at: parent, to: heldParent)
            try FileManager().createDirectory(at: parent, withIntermediateDirectories: false)
        }
    case .stopped:
        hooks.beforeExclusiveRename = { _, _ in throw CancellationError() }
    case .submittedUncertain:
        hooks.beforeSync = { _ in throw FileOperationFailure.ioFailure }
    }
    let resumed = fixture.service(hooks)
    switch scenario {
    case .saved:
        try await resumed.finishStagedRecoveryOutput(request, excluding: [])
    case .submittedUncertain:
        await #expect(throws: FileOperationFailure.recoveryUncertain) {
            try await resumed.finishStagedRecoveryOutput(request, excluding: [])
        }
        #expect(try await cold.checkRecoveryLocations(request).verification == .publishedOutput)
        try await cold.verifyPublishedRecoveryOutput(request, excluding: [])
    case .stopped:
        await #expect(throws: CancellationError.self) { try await resumed.finishStagedRecoveryOutput(request, excluding: []) }
    case .occupied:
        await #expect(throws: FileOperationFailure.conflict) { try await resumed.finishStagedRecoveryOutput(request, excluding: []) }
    case .changedStage, .replacedParent:
        await #expect(throws: FileOperationFailure.self) { try await resumed.finishStagedRecoveryOutput(request, excluding: []) }
    }
    if scenario == .saved || scenario == .submittedUncertain {
        #expect(!FileManager().fileExists(atPath: stage.path))
        #expect(try FileManager().contentsOfDirectory(atPath: target.path).isEmpty)
        #expect(try await cold.inspectExistingHistory().records.first(where: { $0.id == id })?.canUndo == true)
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await resumed.finishStagedRecoveryOutput(request, excluding: [])
        }
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: target.path))
    } else {
        #expect(try await cold.inspectExistingHistory().unfinishedCount == 1)
        #expect(FileManager().fileExists(atPath: stage.path))
        if scenario == .occupied {
            #expect(try Data(contentsOf: URL(fileURLWithPath: target.path)) == occupant)
            #expect(try await cold.checkRecoveryLocations(request).verification == nil)
        } else {
            #expect(!FileManager().fileExists(atPath: target.path))
        }
        if scenario == .changedStage { #expect(try Data(contentsOf: stage.appendingPathComponent("Other Item.txt")) == occupant) }
        if scenario == .replacedParent { #expect(try FileManager().contentsOfDirectory(atPath: heldParent.path).isEmpty) }
    }
}

@Test(arguments: [false, true])
func earlySaveAsStopSettlesOnlyTheExactEmptyPrivateStage(_ wroteUnexpectedData: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let added = Data("Unexplained stage change".utf8)
    var hooks = RecoveryHooks()
    hooks.archiveProduction.stage = { stage, url in
        guard stage == .payloadCreated else { return }
        if wroteUnexpectedData {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.write(contentsOf: added)
            try file.synchronize()
        }
        throw CancellationError()
    }
    let forward = fixture.service(hooks, prefersPrivateTransferStorage: true)
    #expect(await forward.upgradeLocalTextHistory().status == .succeeded)
    let draft = try TextDocumentValue.original(Data("Draft unaffected by early Stop.\n".utf8))
    let plan = try await forward.prepareLocalTextSaveAs(contents: draft, generation: UUID(),
        destinationDirectory: fixture.destination, name: "Draft.txt")
    guard case .refused(let outcome) = await forward.performLocalTextSaveAs(plan) else {
        Issue.record("Stopping before publication did not retain the draft.")
        return
    }
    let id = try #require(outcome.recordID)
    let cold = fixture.service()
    let history = try await cold.inspectExistingHistory()
    let record = try #require(history.records.first(where: { $0.id == id }))
    #expect(history.unfinishedCount == (wroteUnexpectedData ? 1 : 0))
    #expect(record.creationStoppedBeforePublication == !wroteUnexpectedData && !record.canUndo && !record.canRecover)
    #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
    let area = try #require(record.locations.first(where: { $0.lastPathComponent.hasPrefix(".mac-explorer-recovery-") }))
    #expect(try Data(contentsOf: area.appendingPathComponent("payload")) == (wroteUnexpectedData ? added : Data()))
    let retained = try await cold.retentionRecord(recordID: id)
    #expect(retained.canCleanup == !wroteUnexpectedData)
}

@Test func finishesAnInterruptedSaveAsFromItsExactPrivateStage() async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let forward = fixture.service(RecoveryHooks(beforeExclusiveRename: { _, _ in throw FileOperationFailure.ioFailure }),
        prefersPrivateTransferStorage: true)
    #expect(await forward.upgradeLocalTextHistory().status == .succeeded)
    let body = try TextDocumentValue.original(Data("Preserved generated draft\n".utf8))
    let plan = try await forward.prepareLocalTextSaveAs(contents: body, generation: UUID(),
        destinationDirectory: fixture.destination, name: "Draft.txt")
    guard case .refused(let publication) = await forward.performLocalTextSaveAs(plan) else {
        Issue.record("The injected interruption did not preserve a reviewable private stage.")
        return
    }
    let id = try #require(publication.recordID)
    let cold = fixture.service()
    let pending = try await cold.inspectExistingHistory()
    let request = try #require(pending.records.first(where: { $0.id == id })?.locationCheck)
    #expect(try await cold.checkRecoveryLocations(request).verification == .finishSaving)
    try await cold.finishStagedRecoveryOutput(request, excluding: [])
    #expect(try Data(contentsOf: plan.destination) == body.encoded)
    #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: plan.destination.path))
}

private enum DiskImageReviewCase: CaseIterable, Sendable { case stage, published, mutatedStage }

@Test(arguments: DiskImageReviewCase.allCases)
private func resolvesAnInterruptedPrivateDiskImageWithoutFormattingAgain(_ mode: DiskImageReviewCase) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let target = fixture.destination.appendingPathComponent("Generated.img")
    var hooks = RecoveryHooks()
    if mode == .published {
        hooks.beforeSync = { location in
            if location == target { throw FileOperationFailure.ioFailure }
        }
    } else { hooks.beforeExclusiveRename = { _, _ in throw FileOperationFailure.ioFailure } }
    let forward = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let size = try #require(BlankDiskImageOptions.Size(rawValue: 64))
    let plan = try await forward.prepareBlankDiskImage(.init(layout: .guid, size: size), named: target.lastPathComponent,
        in: target.deletingLastPathComponent(), observing: forward.observeSelection([target.deletingLastPathComponent()]),
        chosenCloudRoots: [])
    let interrupted = await forward.performReceivedFile(plan)
    let id = try #require(interrupted.recordID)
    #expect(interrupted.result.disposition != .succeeded)
    let cold = fixture.service()
    let pending = try await cold.inspectExistingHistory()
    let request = try #require(pending.records.first(where: { $0.id == id })?.locationCheck)
    let report = try await cold.checkRecoveryLocations(request)
    #expect(report.from.isRecoveryStorage)
    #expect(report.verification == (mode == .published ? .publishedOutput : .finishSaving))
    if mode == .mutatedStage {
        let changed = fixture.service(.init(beforeExclusiveRename: { staged, _ in
            let file = try FileHandle(forUpdating: staged)
            defer { try? file.close() }
            try file.write(contentsOf: Data([0x7f]))
        }))
        await #expect(throws: FileOperationFailure.self) {
            try await changed.finishStagedRecoveryOutput(request, excluding: [])
        }
        #expect(!FileManager().fileExists(atPath: target.path))
        #expect(try await cold.inspectExistingHistory().unfinishedCount == 1)
        let file = try FileHandle(forReadingFrom: report.from.url)
        defer { try? file.close() }
        #expect(try file.read(upToCount: 1) == Data([0x7f]))
        return
    }
    if mode == .published { try await cold.verifyPublishedRecoveryOutput(request, excluding: []) }
    else { try await cold.finishStagedRecoveryOutput(request, excluding: []) }
    let file = try FileHandle(forReadingFrom: target)
    try file.seek(toOffset: 512)
    #expect(try file.read(upToCount: 8) == Data("EFI PART".utf8))
    #expect(try file.seekToEnd() == 64 << 20)
    try file.close()
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: target.path))
}

@Test func combinedCutAndDestinationObservationsRejectEitherReplacement() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let service = fixture.service()
    let cut = try await service.observeSelection([source])
    let target = try await service.observeDirectory(fixture.destination)
    let held = fixture.root.appendingPathComponent("held-destination")
    try FileManager().moveItem(at: fixture.destination, to: held)
    try FileManager().createDirectory(at: fixture.destination, withIntermediateDirectories: false)
    let result = await service.perform(.moveObserved(selection: cut, destinationDirectory: fixture.destination), observing: target)
    #expect(result.result.items.map(\.status) == [.failed(.destinationChanged), .notStarted])
    #expect(FileManager().fileExists(atPath: source.path))
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
}

@Test(arguments: [false, true])
func plannedDestinationCannotBeReboundAfterOpening(move: Bool) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let selected = try await fixture.service().observeDirectory(fixture.destination)
    let held = fixture.root.appendingPathComponent("held-destination")
    let service = fixture.service(RecoveryHooks(afterTransferDestinationObservation: {
        try! FileManager().moveItem(at: fixture.destination, to: held)
        try! FileManager().createDirectory(at: fixture.destination, withIntermediateDirectories: false)
    }))
    let request: FileOperationRequest = move ? .move(sources: [source], destinationDirectory: fixture.destination)
        : .copy(sources: [source], destinationDirectory: fixture.destination)
    let result = await service.perform(request, observing: selected)
    #expect(result.result.items.map(\.status) == [.failed(.destinationChanged), .notStarted])
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    #expect(try FileManager().contentsOfDirectory(atPath: held.path).isEmpty)
}

@Test(arguments: [false, true], [false, true])
func singleRegularSourceRefusalBeforeFirstTransferIntentIsSettled(move: Bool, afterIntent: Bool) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("selected")
    let replacement = try fixture.file("replacement")
    let held = fixture.source.appendingPathComponent("held original")
    let destination = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let originalTree = try verifiedTree(source, cancellation: .init())
    let replacementTree = try verifiedTree(replacement, cancellation: .init())
    try #require(!replacementTree.identity.sameObject(as: originalTree.identity))
    let replaceSelection: @Sendable () -> Void = {
        do {
            try FileManager().moveItem(at: source, to: held)
            try FileManager().moveItem(at: replacement, to: source)
        } catch { Issue.record("Generated source substitution failed") }
    }

    var hooks = RecoveryHooks()
    if afterIntent { hooks.afterIntent = replaceSelection }
    else { hooks.afterAdmission = replaceSelection }
    let service = fixture.service(hooks)
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: move)
    let result = await service.perform(plan)
    let id = try #require(result.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    let history = try await fixture.service().inspectExistingHistory()
    let row = try #require(history.records.first { $0.id == id })

    #expect(result.result.items.map(\.status) == [.failed(.sourceChanged)])
    #expect(result.continuation == nil && !FileManager().fileExists(atPath: destination.path))
    #expect(originalTree.matches(try verifiedTree(held, cancellation: .init())))
    #expect(replacementTree.matches(try verifiedTree(source, cancellation: .init())))
    if afterIntent {
        #expect(!result.transferIsSettled && record.state == "needsReview")
        #expect(record.steps.count == 1 && record.steps.first?.after == nil)
        #expect(history.unfinishedCount == 1 && row.requiresReviewAttention)
    } else {
        #expect(result.transferIsSettled && result.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
        #expect(record.state == "committed" && record.failureStage == JournalRecord.transferRefusedStage)
        #expect(record.steps.isEmpty && record.areas.isEmpty && record.locations.isEmpty && record.trashIntents.isEmpty)
        #expect(history.unfinishedCount == 0 && row.transferRefusedBeforePublication)
        #expect(!row.canUndo && !row.canRecover && !row.requiresReviewAttention)
    }
}

private enum PrivateDirectoryCopyPublicationFault: CaseIterable, Sendable {
    case none, editedNestedFile, replacedPublishedName
}

@Test(arguments: PrivateDirectoryCopyPublicationFault.allCases)
private func privateDirectoryCopyChecksTheSyncedPublishedTree(_ fault: PrivateDirectoryCopyPublicationFault) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true)
    defer { fixture.remove() }
    let destinationParent = try DirectoryAnchor(fixture.destination, resolve: false)
    guard try PersistentVolumeBinding.qualified(in: destinationParent) != nil else { return }

    let source = fixture.source.appendingPathComponent("Tree", isDirectory: true)
    let branch = source.appendingPathComponent("branch", isDirectory: true)
    try FileManager().createDirectory(at: branch, withIntermediateDirectories: true)
    let member = try fixture.file("member.txt", in: branch)
    _ = try fixture.file("neighbor.txt", in: branch, text: "neighbor")
    let target = fixture.destination.appendingPathComponent("Tree", isDirectory: true)
    let heldTarget = fixture.root.appendingPathComponent("held-copy", isDirectory: true)
    let before = try verifiedTree(source, cancellation: .init())
    let changed = Data("replaced".utf8)

    var hooks = RecoveryHooks()
    if fault != .none {
        hooks.beforeSync = { location in
            guard location.path == target.path else { return }
            switch fault {
            case .none: return
            case .editedNestedFile:
                try rewriteCopyFixtureMember(target.appendingPathComponent("branch/member.txt"), as: changed)
            case .replacedPublishedName:
                let manager = FileManager()
                try manager.moveItem(at: target, to: heldTarget)
                try manager.copyItem(at: heldTarget, to: target)
            }
        }
    }

    let engine = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let selected = try await engine.observeSelection([source], preventingMaterialization: true)
    let receiver = try await engine.observeDirectory(fixture.destination)
    let plan = try await engine.prepareTransfer(sources: [source], destinationDirectory: fixture.destination,
        move: false, observing: selected.combining(receiver))
    let result = await engine.perform(plan)
    let id = try #require(result.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    try #require(record.version == 3 && record.areas.count == 1 && record.steps.count == 1)
    let area = try #require(record.areas.first)
    let step = try #require(record.steps.first)
    let seal = try #require(area.stagingProof)
    #expect(area.url.deletingLastPathComponent().path == PrivateTransferStorage.url(for: fixture.journal).path)
    #expect(seal.version == 2 && seal.nodeCount == 4 && seal.stepCount == 0)
    #expect(before.matches(try verifiedTree(source, cancellation: .init())))
    #expect(try String(contentsOf: member, encoding: .utf8) == "original")
    let cold = fixture.service(prefersPrivateTransferStorage: true)
    let history = try await cold.inspectExistingHistory()
    let row = try #require(history.records.first { $0.id == id })

    switch fault {
    case .none:
        #expect(result.result.items.map(\.status) == [.succeeded] && result.transferIsSettled)
        #expect(record.state == "committed" && row.canUndo && history.unfinishedCount == 0)
        let published = try #require(step.after)
        #expect(published.matches(try verifiedTree(target, cancellation: .init())))
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager().fileExists(atPath: target.path))
        #expect(published.matches(try verifiedTree(area.url.appendingPathComponent("payload"), cancellation: .init())))
        #expect(before.matches(try verifiedTree(source, cancellation: .init())))
    case .editedNestedFile, .replacedPublishedName:
        #expect(result.result.items.map(\.status) == [.failed(.recoveryUncertain)] && !result.transferIsSettled)
        #expect(result.continuation == nil && record.state == "needsReview" && step.after == nil)
        #expect(history.unfinishedCount == 1 && row.requiresReviewAttention && !row.canUndo)
        #expect(try String(contentsOf: target.appendingPathComponent("branch/neighbor.txt"), encoding: .utf8) == "neighbor")
        if fault == .editedNestedFile {
            #expect(try Data(contentsOf: target.appendingPathComponent("branch/member.txt")) == changed)
            #expect(seal.payload.identity.sameObject(as: try observeObject(target, resolve: false).snapshot))
        } else {
            #expect(try String(contentsOf: target.appendingPathComponent("branch/member.txt"), encoding: .utf8) == "original")
            #expect(!seal.payload.identity.sameObject(as: try observeObject(target, resolve: false).snapshot))
            #expect(seal.payload.identity.sameObject(as: try observeObject(heldTarget, resolve: false).snapshot))
            #expect(try String(contentsOf: heldTarget.appendingPathComponent("branch/member.txt"), encoding: .utf8) == "original")
            #expect(record.locations.contains { $0.path == heldTarget.path })
        }
    }
}

private func rewriteCopyFixtureMember(_ url: URL, as bytes: Data) throws {
    let descriptor = open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw posixFailure() }
    defer { close(descriptor) }
    var facts = stat()
    guard fstat(descriptor, &facts) == 0 else { throw posixFailure() }
    let original = EntrySnapshot(facts)
    let times = [facts.st_atimespec, facts.st_mtimespec]
    guard Int64(bytes.count) == original.size,
          bytes.withUnsafeBytes({ pwrite(descriptor, $0.baseAddress, $0.count, 0) }) == bytes.count,
          times.withUnsafeBufferPointer({ futimens(descriptor, $0.baseAddress) }) == 0,
          fsync(descriptor) == 0 else { throw FileOperationFailure.ioFailure }
    let edited = try EntrySnapshot(fd: descriptor)
    guard edited.sameObject(as: original), edited.size == original.size,
          edited.modifiedSeconds == original.modifiedSeconds, edited.modifiedNanos == original.modifiedNanos else {
        throw FileOperationFailure.sourceChanged
    }
}

@Test(arguments: [false, true], [false, true])
private func sealedPrivateDirectoryCopyRefusesNestedEditAcrossIntent(_ afterIntent: Bool, largeMember: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true)
    defer { fixture.remove() }
    let parent = try DirectoryAnchor(fixture.destination, resolve: false)
    guard try PersistentVolumeBinding.qualified(in: parent) != nil else { return }
    let source = fixture.source.appendingPathComponent("Tree", isDirectory: true)
    let branch = source.appendingPathComponent("branch", isDirectory: true)
    try FileManager.default.createDirectory(at: branch, withIntermediateDirectories: true)
    let member = try fixture.file("member.txt", in: branch)
    let original = largeMember ? Data(repeating: 0x31, count: 8 << 20) : Data("original".utf8)
    if largeMember {
        try original.write(to: member)
        try #require(chmod(member.path, 0o600) == 0)
    }
    let target = fixture.destination.appendingPathComponent("Tree", isDirectory: true)
    let storage = PrivateTransferStorage.url(for: fixture.journal)
    let stageMember: @Sendable () throws -> URL = {
        let areas = try FileManager.default.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".mac-explorer-recovery-") }
        try #require(areas.count == 1)
        return try #require(areas.first).appendingPathComponent("payload/branch/member.txt")
    }
    let changed = largeMember ? Data(repeating: 0x32, count: original.count) : Data("replaced".utf8)
    let edit: @Sendable () throws -> Void = { try rewriteCopyFixtureMember(stageMember(), as: changed) }
    let clones = OSAllocatedUnfairLock(initialState: 0)
    var hooks = RecoveryHooks(beforeRename: { Issue.record("Submitted a changed private directory Copy") })
    hooks.didClonePrivateDirectoryFile = { clones.withLock { $0 += 1 } }
    if afterIntent {
        hooks.afterIntent = {
            do { try edit() }
            catch { Issue.record("The generated after-intent edit could not run") }
        }
    } else {
        hooks.afterStagingProof = edit
    }
    let engine = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let outcome = await engine.perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    #expect(outcome.result.items.map(\.status) == [.failed(.sourceChanged)] && !outcome.transferIsSettled)
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(clones.withLock { $0 } == (largeMember ? 1 : 0))
    #expect(try Data(contentsOf: member) == original)
    #expect(try Data(contentsOf: stageMember()) == changed)
    let id = try #require(outcome.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(record.state == "needsReview")
    #expect(record.areas.first?.stagingProof?.version == 2)
    #expect(record.steps.count == (afterIntent ? 1 : 0) && record.steps.allSatisfy { $0.after == nil })
}

@Test(arguments: [false, true])
private func privateDirectorySourceComparisonStillRejectsChangedOriginals(_ copyingAlreadyFinished: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true)
    defer { fixture.remove() }
    let parent = try DirectoryAnchor(fixture.destination, resolve: false)
    guard try PersistentVolumeBinding.qualified(in: parent) != nil else { return }
    let source = fixture.source.appendingPathComponent("Tree", isDirectory: true)
    let branch = source.appendingPathComponent("branch", isDirectory: true)
    try FileManager.default.createDirectory(at: branch, withIntermediateDirectories: true)
    let original = Data(repeating: 0x31, count: 8 << 20)
    let changed = Data(repeating: 0x32, count: original.count)
    let member = branch.appendingPathComponent("member.txt")
    try original.write(to: member, options: .withoutOverwriting)
    try #require(chmod(member.path, 0o600) == 0)

    let edits = OSAllocatedUnfairLock(initialState: 0)
    let edit: @Sendable (URL) throws -> Void = { payload in
        try #require(payload.lastPathComponent == "payload")
        try rewriteCopyFixtureMember(member, as: changed)
        edits.withLock { $0 += 1 }
    }
    var hooks = RecoveryHooks(beforeRename: { Issue.record("A changed source reached private folder publication") })
    if copyingAlreadyFinished { hooks.beforeSync = edit }
    else { hooks.beforeTransferStaging = edit }
    let engine = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let outcome = await engine.perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    let id = try #require(outcome.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(edits.withLock { $0 } == 1)
    #expect(outcome.result.items.map(\.status) == [.failed(.sourceChanged)] && record.steps.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent(source.lastPathComponent).path))
    #expect(try Data(contentsOf: member) == changed)
    let area = try #require(record.areas.first)
    if copyingAlreadyFinished {
        #expect(area.stagingProof?.version == 2)
        #expect(try Data(contentsOf: area.url.appendingPathComponent("payload/branch/member.txt")) == original)
    } else {
        #expect(area.stagingProof == nil)
        #expect(!FileManager.default.fileExists(atPath: area.url.appendingPathComponent("payload/branch/member.txt").path))
    }
}

@Test(arguments: [false, true])
private func privateDirectoryCopyBatchChecksEverySyncedPublication(_ editSecond: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true)
    defer { fixture.remove() }
    let parent = try DirectoryAnchor(fixture.destination, resolve: false)
    guard try PersistentVolumeBinding.qualified(in: parent) != nil else { return }

    let names = ["First", "Second", "Remaining"]
    let sources = try names.map { name in
        let directory = fixture.source.appendingPathComponent(name, isDirectory: true)
        let branch = directory.appendingPathComponent("branch", isDirectory: true)
        try FileManager().createDirectory(at: branch, withIntermediateDirectories: true)
        _ = try fixture.file("member.txt", in: branch)
        return directory
    }
    let targets = names.map { fixture.destination.appendingPathComponent($0, isDirectory: true) }
    let originals = try sources.map { try verifiedTree($0, cancellation: .init()) }
    let secondTarget = targets[1]
    let secondMember = secondTarget.appendingPathComponent("branch/member.txt")
    let changed = Data("replaced".utf8)
    var hooks = RecoveryHooks()
    if editSecond {
        hooks.beforeSync = { location in
            if location.path == secondTarget.path { try rewriteCopyFixtureMember(secondMember, as: changed) }
        }
    }

    let engine = fixture.service(hooks, prefersPrivateTransferStorage: true)
    let result = await engine.perform(.copy(sources: sources, destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    let attempted = editSecond ? 2 : 3
    try #require(record.version == 3 && record.areas.count == attempted && record.steps.count == attempted)
    let seals = try record.areas.map { try #require($0.stagingProof) }
    let custody = PrivateTransferStorage.url(for: fixture.journal).path
    #expect(record.areas.allSatisfy { $0.url.deletingLastPathComponent().path == custody })
    #expect(seals.map(\.stepCount) == Array(0..<attempted))
    #expect(seals.allSatisfy { $0.version == 2 && $0.nodeCount == 3 })
    #expect(record.steps.map { $0.destination.path } == targets.prefix(attempted).map(\.path))
    #expect(record.steps.map { $0.source.path } == record.areas.map { $0.url.appendingPathComponent("payload").path })
    let cold = fixture.service(prefersPrivateTransferStorage: true)
    let history = try await cold.inspectExistingHistory()
    let row = try #require(history.records.first { $0.id == id })

    if editSecond {
        #expect(result.result.items.map(\.status) == [.succeeded, .failed(.recoveryUncertain), .notStarted])
        #expect(!result.transferIsSettled && result.continuation == nil)
        #expect(record.state == "needsReview" && history.unfinishedCount == 1 && row.requiresReviewAttention && !row.canUndo)
        let confirmed = try #require(record.steps[0].after)
        #expect(confirmed.matches(try verifiedTree(targets[0], cancellation: .init())))
        #expect(record.steps[1].after == nil && !record.steps[1].undone)
        #expect(seals[1].payload.identity.sameObject(as: try observeObject(secondTarget, resolve: false).snapshot))
        #expect(try Data(contentsOf: secondMember) == changed)
        #expect(!FileManager().fileExists(atPath: targets[2].path))
    } else {
        #expect(result.result.items.map(\.status) == [.succeeded, .succeeded, .succeeded] && result.transferIsSettled)
        #expect(record.state == "committed" && history.unfinishedCount == 0 && row.canUndo)
        let published = try record.steps.map { try #require($0.after) }
        for index in targets.indices {
            #expect(published[index].matches(try verifiedTree(targets[index], cancellation: .init())))
        }
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        for index in targets.indices {
            #expect(!FileManager().fileExists(atPath: targets[index].path))
            #expect(published[index].matches(try verifiedTree(record.areas[index].url.appendingPathComponent("payload"), cancellation: .init())))
        }
    }
    for index in sources.indices {
        #expect(originals[index].matches(try verifiedTree(sources[index], cancellation: .init())))
    }
}

private enum DirectoryMoveGuardFault: String, Sendable {
    case none, beforeIntent, afterIntent, beforeSync
}

@Test(arguments: [DirectoryMoveGuardFault.none, .beforeIntent, .afterIntent, .beforeSync])
private func sameAPFSDirectoryMoveChecksDescendantsAtTheRetainedBoundaries(fault: DirectoryMoveGuardFault) async throws {
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("Tree", isDirectory: true)
    let branch = source.appendingPathComponent("branch", isDirectory: true)
    try FileManager().createDirectory(at: branch, withIntermediateDirectories: true)
    let file = try fixture.file("member", in: branch, text: "original")
    let companion = try fixture.file("retained", in: branch, text: "neighbor")
    let target = fixture.destination.appendingPathComponent("Tree", isDirectory: true)
    let targetFile = target.appendingPathComponent("branch/member")
    let targetParent = try DirectoryAnchor(fixture.destination, resolve: false)
    guard try PersistentVolumeBinding.qualified(in: targetParent) != nil else { return }
    let before = try ContinuationGuard.observe(source, cancellation: .init(), budget: .init())
    let changeBytes: @Sendable (URL) throws -> Void = { url in
        let fd = open(url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        var facts = stat()
        guard fstat(fd, &facts) == 0 else { throw posixFailure() }
        let original = EntrySnapshot(facts)
        let times = [facts.st_atimespec, facts.st_mtimespec]
        let changed = Data("replaced".utf8)
        guard off_t(changed.count) == original.size,
              changed.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) == changed.count,
              times.withUnsafeBufferPointer({ futimens(fd, $0.baseAddress) }) == 0,
              fsync(fd) == 0 else { throw FileOperationFailure.ioFailure }
        let current = try EntrySnapshot(fd: fd)
        guard current.sameObject(as: original), current.size == original.size,
              current.modifiedSeconds == original.modifiedSeconds && current.modifiedNanos == original.modifiedNanos else {
            throw FileOperationFailure.sourceChanged
        }
    }
    var hooks = RecoveryHooks()
    switch fault {
    case .none: break
    case .beforeIntent:
        hooks.afterAdmission = { do { try changeBytes(file) } catch { Issue.record("Generated pre-intent edit failed") } }
    case .afterIntent:
        hooks.afterIntent = { do { try changeBytes(file) } catch { Issue.record("Generated post-intent edit failed") } }
    case .beforeSync:
        hooks.beforeSync = { location in if location.path == target.path { try changeBytes(targetFile) } }
    }
    let service = fixture.service(hooks)
    let moved = await service.perform(.move(sources: [source], destinationDirectory: fixture.destination))
    let recordID = try #require(moved.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(recordID))
    #expect(record.areas.isEmpty)
    let existsAtSource = FileManager().fileExists(atPath: source.path)
    let existsAtTarget = FileManager().fileExists(atPath: target.path)
    if fault == .none {
        try #require(moved.result.items.map(\.status) == [.succeeded] && record.state == "committed")
        try #require(record.steps.count == 1 && !existsAtSource && existsAtTarget)
        let published = try ContinuationGuard.observe(target, cancellation: .init(), budget: .init())
        #expect(before.matchesRelocated(published) && record.steps.first?.after?.matches(published.tree) == true)
        #expect(await fixture.service().undo(recordID: record.id).result.disposition == .succeeded)
        #expect(before.matchesRelocated(try ContinuationGuard.observe(source, cancellation: .init(), budget: .init())))
        #expect(try String(contentsOf: companion, encoding: .utf8) == "neighbor")
        return
    }
    if fault == .beforeIntent {
        #expect(moved.transferIsSettled && moved.continuation == nil)
        #expect(moved.result.items.map(\.status) == [.failed(.sourceChanged)])
        #expect(moved.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
        #expect(record.state == "committed" && record.failureStage == JournalRecord.transferRefusedStage)
        #expect(record.steps.isEmpty && record.areas.isEmpty && record.locations.isEmpty && record.trashIntents.isEmpty)
        #expect(existsAtSource && !existsAtTarget)
        #expect(try String(contentsOf: file, encoding: .utf8) == "replaced")
        let history = try await fixture.service().inspectExistingHistory()
        let entry = try #require(history.records.first { $0.id == recordID })
        #expect(history.unfinishedCount == 0 && entry.transferRefusedBeforePublication)
        #expect(!entry.canUndo && !entry.canRecover && !entry.requiresReviewAttention)
        return
    }
    #expect(!moved.transferIsSettled && record.state == "needsReview")
    #expect(record.steps.count == 1 && record.steps.allSatisfy { $0.after == nil })
    if fault == .beforeSync {
        #expect(moved.result.items.map(\.status) == [.failed(.recoveryUncertain)])
        #expect(!existsAtSource && existsAtTarget)
        #expect(try EntrySnapshot(parent: targetParent.fd, name: target.lastPathComponent).sameObject(as: before.tree.identity))
        #expect(try String(contentsOf: targetFile, encoding: .utf8) == "replaced")
    } else {
        #expect(moved.result.items.map(\.status) == [.failed(.sourceChanged)])
        #expect(existsAtSource && !existsAtTarget)
        #expect(try String(contentsOf: file, encoding: .utf8) == "replaced")
    }
}

@Test func sameVolumeMoveRefusesDetachedDestinationAtPublication() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let held = fixture.root.appendingPathComponent("held-destination")
    let service = fixture.service(RecoveryHooks(beforeExclusiveRename: { _, _ in
        try! FileManager().moveItem(at: fixture.destination, to: held)
        try! FileManager().createDirectory(at: fixture.destination, withIntermediateDirectories: false)
    }))
    let result = await service.perform(.move(sources: [source], destinationDirectory: fixture.destination))
    #expect(result.result.items.map(\.status) == [.failed(.destinationChanged)])
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    #expect(try FileManager().contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    #expect(try FileManager().contentsOfDirectory(atPath: held.path).isEmpty)
}

@Test(arguments: [false, true])
func vacantRegularMoveRefusesAnEditedSourceAcrossIntent(_ afterIntent: Bool) async throws {
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    let source = try fixture.file("input", text: "original")
    let destination = fixture.destination.appendingPathComponent("input")
    let parent = try DirectoryAnchor(fixture.destination, resolve: false)
    guard try PersistentVolumeBinding.qualified(in: parent) != nil else { return }
    let before = try verifiedTree(source, cancellation: .init())
    let edit: @Sendable () -> Void = {
        let fd = open(source.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { Issue.record("Could not open the generated Move input"); return }
        defer { close(fd) }
        var facts = stat(), byte: UInt8 = 0x78
        guard fstat(fd, &facts) == 0 else { Issue.record("Could not inspect the generated Move input"); return }
        var times = [facts.st_atimespec, facts.st_mtimespec]
        guard pwrite(fd, &byte, 1, 0) == 1, futimens(fd, &times) == 0 else {
            Issue.record("Could not change the generated Move input")
            return
        }
    }
    var hooks = RecoveryHooks(beforeRename: { Issue.record("Submitted a rename for a changed Move input") })
    if afterIntent { hooks.afterIntent = edit }
    else { hooks.afterAdmission = edit }
    let result = await fixture.service(hooks).perform(.move(sources: [source], destinationDirectory: fixture.destination))
    #expect(result.result.items.map(\.status) == [.failed(.sourceChanged)])
    #expect(try Data(contentsOf: source) == Data("xriginal".utf8))
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    let id = try #require(result.recordID)
    let inspected = try OperationJournal(fixture.journal).inspectRecord(id)
    let record = try #require(inspected)
    if afterIntent {
        #expect(!result.transferIsSettled && record.state == "needsReview")
        #expect(record.steps.count == 1 && record.steps.first?.before == before && record.steps.first?.after == nil)
    } else {
        #expect(result.transferIsSettled && record.steps.isEmpty)
    }
}

private enum SiblingFolderChange: CaseIterable, Sendable {
    case beforeExecution, betweenMoves, afterIntent
}

@Test(arguments: SiblingFolderChange.allCases, [false, true])
private func siblingMoveContinuesOnlyAfterAnUntouchedSourceRefusal(_ change: SiblingFolderChange, mixed: Bool) async throws {
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    let names = ["Alpha", "Beta", "Gamma"]
    let sources = try names.map { name in
        if mixed && name == "Beta" { return try fixture.file(name, text: name) }
        let folder = fixture.source.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        _ = try fixture.file("member.txt", in: folder, text: name)
        return folder
    }
    let original = try sources.map { try verifiedTree($0, cancellation: .init()) }
    let late = mixed ? sources[1] : sources[1].appendingPathComponent("new member.txt")
    let edit: @Sendable () -> Void = {
        do { try Data("Preserve this edit".utf8).write(to: late, options: mixed ? [] : .withoutOverwriting) }
        catch { Issue.record("Could not change the generated source at the test boundary") }
    }
    let renames = OSAllocatedUnfairLock(initialState: 0)
    let intents = OSAllocatedUnfairLock(initialState: 0)
    let mover = fixture.service(.init(afterIntent: {
        let count = intents.withLock { $0 += 1; return $0 }
        if change == .afterIntent && count == 2 { edit() }
    }, afterRename: {
        let count = renames.withLock { $0 += 1; return $0 }
        if change == .betweenMoves && count == 1 { edit() }
    }))
    let plan = try await mover.prepareTransfer(sources: sources, destinationDirectory: fixture.destination, move: true)
    if change == .beforeExecution { edit() }
    let result = await mover.perform(plan)
    let continueSafely = change != .afterIntent
    let expected: [FileOperationStatus] = [.succeeded, .failed(.sourceChanged), continueSafely ? .succeeded : .notStarted]
    for (source, status) in zip(sources, expected) {
        #expect(result.result.items.filter { $0.source?.path == source.path }.map(\.status) == [status])
    }
    #expect(result.transferIsSettled == continueSafely)
    #expect(renames.withLock { $0 } == (continueSafely ? 2 : 1))
    #expect(try Data(contentsOf: late) == Data("Preserve this edit".utf8))
    #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("Beta").path))
    let id = try #require(result.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    if continueSafely {
        #expect(record.state == "committed" && record.steps.count == 2 && record.steps.allSatisfy { $0.after != nil })
        #expect(result.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
        let history = try await fixture.service().inspectExistingHistory()
        #expect(history.unfinishedCount == 0)
        #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
        for index in [0, 2] {
            #expect(try original[index].matches(verifiedTree(sources[index], cancellation: .init())))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
        #expect(try Data(contentsOf: late) == Data("Preserve this edit".utf8))
    } else {
        #expect(record.state == "needsReview" && record.steps.count == 2 && record.steps.last?.after == nil)
        #expect(try original[2].matches(verifiedTree(sources[2], cancellation: .init())))
    }
}

private enum SyncedTransferDestinationFault: CaseIterable, Sendable {
    case none, replacedName, editedAndRestoredTime
}

@Test(arguments: [false, true], SyncedTransferDestinationFault.allCases)
private func vacantRegularTransferAcknowledgesOnlyItsSyncedDestination(_ move: Bool, _ fault: SyncedTransferDestinationFault) async throws {
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    let first = try fixture.file("first", text: "first")
    let second = try fixture.file("second", text: "second")
    let target = fixture.destination.appendingPathComponent("first")
    let nextTarget = fixture.destination.appendingPathComponent("second")
    let parked = fixture.root.appendingPathComponent("relocated-original")
    let owner = try DirectoryAnchor(fixture.source, resolve: false)
    let receiver = try DirectoryAnchor(fixture.destination, resolve: false)
    let firstIdentity = try EntrySnapshot(parent: owner.fd, name: "first")
    let secondIdentity = try EntrySnapshot(parent: owner.fd, name: "second")
    try #require(owner.device == receiver.device)

    let hooks = RecoveryHooks(beforeSync: { url in
        guard url == target else { return }
        switch fault {
        case .none: break
        case .replacedName:
            try FileManager.default.moveItem(at: target, to: parked)
            try Data("unrelated occupant".utf8).write(to: target, options: .withoutOverwriting)
        case .editedAndRestoredTime:
            let fd = open(target.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw posixFailure() }
            defer { close(fd) }
            var facts = stat(), replacement: UInt8 = 0x78
            guard fstat(fd, &facts) == 0 else { throw posixFailure() }
            var times = [facts.st_atimespec, facts.st_mtimespec]
            guard pwrite(fd, &replacement, 1, 0) == 1, futimens(fd, &times) == 0, fsync(fd) == 0 else { throw posixFailure() }
            let changed = try EntrySnapshot(fd: fd)
            let previous = EntrySnapshot(facts)
            try #require(changed.sameObject(as: previous) && changed.size == previous.size
                && changed.modifiedSeconds == previous.modifiedSeconds && changed.modifiedNanos == previous.modifiedNanos)
        }
    })
    let service = fixture.service(hooks)
    let plan = try await service.prepareTransfer(sources: [first, second], destinationDirectory: fixture.destination, move: move)
    let result = await service.perform(plan)
    let id = try #require(result.recordID)
    let inspected = try OperationJournal(fixture.journal).inspectRecord(id)
    let record = try #require(inspected)
    let firstPublished = try #require(record.steps.first?.before.identity)
    #expect(firstPublished.sameObject(as: firstIdentity) == move)
    let cold = fixture.service()
    if fault == .none {
        #expect(result.result.disposition == .succeeded && result.transferIsSettled)
        #expect(record.state == "committed" && record.steps.count == 2 && record.steps.allSatisfy { $0.after != nil })
        #expect(try EntrySnapshot(parent: receiver.fd, name: "first").sameObject(as: firstPublished))
        #expect(try EntrySnapshot(parent: receiver.fd, name: "second").sameObject(as: secondIdentity) == move)
        #expect(try Data(contentsOf: target) == Data("first".utf8) && Data(contentsOf: nextTarget) == Data("second".utf8))
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(try EntrySnapshot(parent: owner.fd, name: "first").sameObject(as: firstIdentity))
        #expect(try EntrySnapshot(parent: owner.fd, name: "second").sameObject(as: secondIdentity))
        #expect(try Data(contentsOf: first) == Data("first".utf8) && Data(contentsOf: second) == Data("second".utf8))
        let remaining = try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path)
        let retained = move ? [] : record.areas.map { $0.url.lastPathComponent }
        #expect(Set(remaining) == Set(retained))
    } else {
        #expect(!result.transferIsSettled)
        #expect(result.result.items.map(\.status) == [.failed(.recoveryUncertain), .notStarted])
        #expect(record.state == "needsReview" && record.steps.count == 1 && record.steps.first?.after == nil)
        #expect(record.locations.contains(target))
        if move { #expect(!FileManager.default.fileExists(atPath: first.path)) }
        else {
            #expect(try EntrySnapshot(parent: owner.fd, name: "first") == firstIdentity)
            #expect(try Data(contentsOf: first) == Data("first".utf8))
        }
        #expect(!FileManager.default.fileExists(atPath: nextTarget.path))
        #expect(try EntrySnapshot(parent: owner.fd, name: "second") == secondIdentity)
        #expect(try Data(contentsOf: second) == Data("second".utf8))
        if fault == .replacedName {
            let parkedParent = try DirectoryAnchor(fixture.root, resolve: false)
            #expect(try EntrySnapshot(parent: parkedParent.fd, name: parked.lastPathComponent).sameObject(as: firstPublished))
            #expect(record.locations.contains(parked))
            #expect(try Data(contentsOf: parked) == Data("first".utf8))
            #expect(try Data(contentsOf: target) == Data("unrelated occupant".utf8))
        } else {
            #expect(try EntrySnapshot(parent: receiver.fd, name: "first").sameObject(as: firstPublished))
            #expect(try Data(contentsOf: target) == Data("xirst".utf8))
        }
    }
}

@Test(arguments: ["completed", "occupied next slot", "missing next source", "next intent rolled back", "lost next intent acknowledgement"])
func independentSameVolumeMoveOnlyRunsAfterThePreviousOutcomeIsDurable(boundary: String) async throws {
    let fixture = try RecoveryFixture()
    defer { fixture.remove() }
    let inputs = try ["first", "second", "third"].map { try fixture.file($0, text: $0) }
    let firstTarget = fixture.destination.appendingPathComponent("first")
    let secondTarget = fixture.destination.appendingPathComponent("second")
    let thirdTarget = fixture.destination.appendingPathComponent("third")
    let secondInput = inputs[1]
    let heldInput = fixture.root.appendingPathComponent("held-second")
    let metrics = JournalMetrics()
    var hooks = RecoveryHooks()
    hooks.journalHooks.metrics = metrics
    hooks.journalHooks.beforeSaveCommit = {
        if boundary == "next intent rolled back", FileManager().fileExists(atPath: firstTarget.path),
           FileManager().fileExists(atPath: secondInput.path) {
            throw FileOperationFailure.ioFailure
        }
    }
    hooks.journalHooks.afterCommitBeforeAcknowledgement = {
        if boundary == "lost next intent acknowledgement", FileManager().fileExists(atPath: firstTarget.path),
           FileManager().fileExists(atPath: secondInput.path) {
            throw FileOperationFailure.ioFailure
        }
    }
    hooks.afterRename = {
        if boundary == "occupied next slot", FileManager().fileExists(atPath: firstTarget.path),
           !FileManager().fileExists(atPath: secondTarget.path) {
            try! Data("unrelated occupant".utf8).write(to: secondTarget, options: .withoutOverwriting)
        }
        if boundary == "missing next source", FileManager().fileExists(atPath: firstTarget.path),
           FileManager().fileExists(atPath: secondInput.path) {
            try! FileManager().moveItem(at: secondInput, to: heldInput)
        }
    }
    let result = await fixture.service(hooks).perform(.move(sources: inputs, destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let saved = try OperationJournal(fixture.journal).inspectRecord(id)
    let record = try #require(saved)
    #expect(try String(contentsOf: firstTarget, encoding: .utf8) == "first")
    if ["next intent rolled back", "lost next intent acknowledgement"].contains(boundary) {
        #expect(!result.transferIsSettled)
        if boundary == "next intent rolled back" {
            #expect(record.steps.count == 1 && record.steps.first?.after == nil)
            #expect(record.steps.first?.destination == firstTarget)
        } else {
            #expect(record.steps.count == 2 && record.steps[0].after != nil && record.steps[1].after == nil)
            #expect(record.steps.last?.destination == secondTarget)
        }
        #expect(!FileManager().fileExists(atPath: secondTarget.path))
        #expect(!FileManager().fileExists(atPath: thirdTarget.path))
        #expect(try String(contentsOf: secondInput, encoding: .utf8) == "second")
    } else {
        #expect(result.transferIsSettled && record.state == "committed")
        #expect(record.steps.allSatisfy { $0.after != nil })
        #expect(try String(contentsOf: thirdTarget, encoding: .utf8) == "third")
        if boundary == "occupied next slot" {
            #expect(record.steps.count == 2)
            #expect(try String(contentsOf: secondInput, encoding: .utf8) == "second")
            #expect(try String(contentsOf: secondTarget, encoding: .utf8) == "unrelated occupant")
        } else if boundary == "missing next source" {
            #expect(record.steps.count == 2)
            #expect(!FileManager().fileExists(atPath: secondInput.path))
            #expect(try String(contentsOf: heldInput, encoding: .utf8) == "second")
        } else {
            #expect(result.result.disposition == .succeeded)
            #expect(record.steps.count == 3 && metrics.snapshot.stages["commit"]?.calls == 6)
        }
        #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
        for source in inputs where source != secondInput || boundary != "missing next source" {
            #expect(try String(contentsOf: source, encoding: .utf8) == source.lastPathComponent)
        }
    }
}

@Test func journalLatestSymlinkAndFIFOAreRefusedWithoutOpeningTargets() async throws {
    for fifo in [false, true] {
        let fixture = try RecoveryFixture(); defer { fixture.remove() }
        let service = fixture.service()
        let owner: UUID
        do { owner = try OperationJournal(fixture.journal).owner }
        let id = UUID()
        let record = JournalRecord(version: 1, owner: owner, id: id, operation: "Copy")
        try OperationJournal.writeExclusive(try JSONEncoder().encode(record), name: "\(id.uuidString)-000000.json",
                                           anchor: DirectoryAnchor(fixture.journal, resolve: false))
        let latest = fixture.journal.appendingPathComponent("\(id.uuidString)-000001.json")
        if fifo { #expect(mkfifo(latest.path, 0o600) == 0) }
        else { try FileManager().createSymbolicLink(at: latest, withDestinationURL: fixture.source) }
        let inspection = try await service.recoveryRecords()
        #expect(inspection.records.isEmpty)
        #expect(inspection.refusedEntries == [latest])
    }
}

@Test func cancellationAfterDurableIntentPreservesSourceAndClosesAProvedNoOp() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let service = fixture.service(RecoveryHooks(afterIntent: { entered.signal(); release.wait() }))
    let task = Task { await service.perform(.move(sources: [source], destinationDirectory: fixture.destination)) }
    #expect(await waitForRecoveryGate(entered))
    task.cancel(); release.signal()
    let result = await task.value
    #expect(result.result.cancellationRequested && result.transferIsSettled)
    #expect(result.result.items.map(\.status) == [.cancelled])
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
    let id = try #require(result.recordID)
    let history = try await fixture.service().inspectExistingHistory()
    let record = try #require(history.records.first(where: { $0.id == id }))
    #expect(history.unfinishedCount == 0 && record.transferStoppedBeforePublication && !record.canUndo && !record.canRecover)
    #expect(result.continuation?.remainingSources == [source])
}

@Test(arguments: [false, true])
func storageFailureInPrivateTransferPreparationRequiresAnEmptyStage(hasUnexpectedEntry: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: true); defer { fixture.remove() }
    let first = try fixture.file("first", text: "original bytes")
    let next = try fixture.file("next", text: "independent bytes")
    let privatePayloads = RecoverableFileOperations.privatePayloadDirectory(forJournal: fixture.journal)
    let hooks = RecoveryHooks(beforeTransferStaging: { payload in
        let area = payload.deletingLastPathComponent()
        guard area.deletingLastPathComponent().path == privatePayloads.path else {
            throw FileOperationFailure.invalidRequest
        }
        if try FileManager.default.contentsOfDirectory(atPath: privatePayloads.path)
            .filter({ $0.hasPrefix(".mac-explorer-recovery-") }).count == 1 {
            if hasUnexpectedEntry { try Data("unknown fixture".utf8).write(to: payload, options: .withoutOverwriting) }
            throw FileOperationFailure.outOfSpace
        }
    })
    let result = await fixture.service(hooks, prefersPrivateTransferStorage: true)
        .perform(.copy(sources: [first, next], destinationDirectory: fixture.destination))
    #expect(result.transferIsSettled == !hasUnexpectedEntry)
    #expect(result.result.items.map(\.status) == [.failed(.outOfSpace), hasUnexpectedEntry ? .notStarted : .succeeded])
    #expect(result.result.items.first?.recoveryURLs.isEmpty == !hasUnexpectedEntry)
    let id = try #require(result.recordID)
    let history = try await fixture.service().inspectExistingHistory()
    let row = try #require(history.records.first { $0.id == id })
    #expect(row.transferRefusedBeforePublication == !hasUnexpectedEntry)
    #expect(history.unfinishedCount == (hasUnexpectedEntry ? 1 : 0))
    #expect(try String(contentsOf: first, encoding: .utf8) == "original bytes")
    #expect(try String(contentsOf: next, encoding: .utf8) == "independent bytes")
    #expect(!FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("first").path))
    let secondOutput = fixture.destination.appendingPathComponent("next")
    if hasUnexpectedEntry {
        #expect(!FileManager.default.fileExists(atPath: secondOutput.path))
        let area = try #require(result.result.items.first?.recoveryURLs.first)
        #expect(try String(contentsOf: area.appendingPathComponent("payload"), encoding: .utf8) == "unknown fixture")
    } else {
        #expect(try String(contentsOf: secondOutput, encoding: .utf8) == "independent bytes")
        #expect(await fixture.service().undo(recordID: id).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: secondOutput.path))
    }
}

@Test func retainedOriginalEditBlocksReplaceUndoBeforeAnyMutation() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one", text: "incoming")
    let destination = try fixture.file("one", in: fixture.destination, text: "old")
    let service = fixture.service()
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: false)
    let replaced = await service.perform(plan, resolutions: [try #require(plan.conflicts.first).id: .replace])
    #expect(replaced.result.disposition == .succeeded)
    let inspection = try await service.recoveryRecords()
    let backup = try #require(inspection.records.first?.locations.first(where: { $0.lastPathComponent == "displaced" }))
    try Data("modified backup".utf8).write(to: backup)
    #expect(await service.undo(recordID: try #require(replaced.recordID)).result.disposition == .failed)
    #expect(try String(contentsOf: destination, encoding: .utf8) == "incoming")
    #expect(try String(contentsOf: backup, encoding: .utf8) == "modified backup")
}

private func waitForRecoveryGate(_ gate: DispatchSemaphore) async -> Bool {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async { continuation.resume(returning: gate.wait(timeout: .now() + 10) == .success) }
    }
}

@Test(arguments: [false, true])
func movedMergedContainersRetireAndUndoRestoresTheirOriginalIdentity(privateStorage: Bool) async throws {
    let fixture = try RecoveryFixture(withPrivateState: privateStorage); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("folder")
    let target = fixture.destination.appendingPathComponent("folder")
    for url in [source, target] { try FileManager().createDirectory(at: url, withIntermediateDirectories: false) }
    _ = try fixture.file("incoming", in: source)
    _ = try fixture.file("untouched", in: target)
    let identity = try DirectoryAnchor(source).identity
    let service = fixture.service(prefersPrivateTransferStorage: privateStorage)
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: true)
    let result = await service.perform(plan, resolutions: [try #require(plan.conflicts.first).id: .merge])
    #expect(result.result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: source.path))
    #expect(FileManager().fileExists(atPath: target.appendingPathComponent("incoming").path))
    if privateStorage { #expect(try FileManager().contentsOfDirectory(atPath: fixture.source.path).isEmpty) }
    #expect(await fixture.service().undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
    #expect(try DirectoryAnchor(source).identity.sameObject(as: identity))
    #expect(FileManager().fileExists(atPath: source.appendingPathComponent("incoming").path))
    #expect(!FileManager().fileExists(atPath: target.appendingPathComponent("incoming").path))
    #expect(FileManager().fileExists(atPath: target.appendingPathComponent("untouched").path))
}

@Test func moveMergeWithSkippedChildRetainsSourceAndReportsPartial() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("folder")
    let target = fixture.destination.appendingPathComponent("folder")
    for url in [source, target] { try FileManager().createDirectory(at: url, withIntermediateDirectories: false) }
    _ = try fixture.file("incoming", in: source)
    _ = try fixture.file("same", in: source)
    _ = try fixture.file("same", in: target, text: "old")
    let service = fixture.service()
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: true)
    let choices = Dictionary(uniqueKeysWithValues: plan.conflicts.map { ($0.id, $0.canMerge ? TransferConflictResolution.merge : .skip) })
    let result = await service.perform(plan, resolutions: choices)
    #expect(result.result.disposition == .partial)
    #expect(FileManager().fileExists(atPath: source.appendingPathComponent("same").path))
    #expect(!FileManager().fileExists(atPath: source.appendingPathComponent("incoming").path))
    #expect(await service.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
    #expect(FileManager().fileExists(atPath: source.appendingPathComponent("incoming").path))
}

@Test func emptyMoveMergeRetiresAndRestoresSourceContainer() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("folder")
    let target = fixture.destination.appendingPathComponent("folder")
    for url in [source, target] { try FileManager().createDirectory(at: url, withIntermediateDirectories: false) }
    let service = fixture.service()
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: true)
    let result = await service.perform(plan, resolutions: [try #require(plan.conflicts.first).id: .merge])
    #expect(result.result.disposition == .succeeded)
    #expect(!FileManager().fileExists(atPath: source.path))
    #expect(await service.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
    #expect(FileManager().fileExists(atPath: source.path))
}

@Test func corruptedStagedBytesNeverPublishEvenWhenLengthMatches() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one", text: "original")
    let service = fixture.service(RecoveryHooks(beforeCommit: {
        let areas = try! FileManager().contentsOfDirectory(at: fixture.destination, includingPropertiesForKeys: nil)
        let area = areas.first { $0.lastPathComponent.hasPrefix(".mac-explorer-recovery-") }!
        try! Data("tampered".utf8).write(to: area.appendingPathComponent("payload"))
    }))
    let result = await service.perform(.copy(sources: [source], destinationDirectory: fixture.destination))
    #expect(!result.transferIsSettled)
    #expect(result.result.disposition == .failed)
    #expect(!FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("one").path))
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
}

@Test func hardLinkTreeTopologyIsNotSilentlyFlattenedByCopy() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let folder = fixture.source.appendingPathComponent("folder")
    try FileManager().createDirectory(at: folder, withIntermediateDirectories: false)
    let file = try fixture.file("one", in: folder)
    try FileManager().linkItem(at: file, to: folder.appendingPathComponent("two"))
    let result = await fixture.service().perform(.copy(sources: [folder], destinationDirectory: fixture.destination))
    #expect(result.result.disposition == .failed)
    #expect(!FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("folder").path))
    #expect(try String(contentsOf: file, encoding: .utf8) == "original")
}

@Test func failedTrashWithKnownDestinationPersistsReviewLocation() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let target = fixture.destination.appendingPathComponent("one")
    let legacy = LocalFileOperations(trash: { url in
        try FileManager().moveItem(at: url, to: target)
        try Data("modified after Trash".utf8).write(to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .failed)
    #expect(result.result.items.first?.status == .failed(.recoveryUncertain))
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal)
    let record = try #require(try await cold.inspectExistingHistory().records.first)
    #expect(record.state == "needsReview")
    #expect(record.locations.contains(target))
    #expect(record.requiresManualTrashReview)
    #expect(!record.canUndo && !record.canRecover)
    #expect(try await cold.retentionRecord(recordID: record.id).canCleanup == false)
    #expect(await cold.recover(recordID: record.id).result.disposition == .failed)
    #expect(try String(contentsOf: target, encoding: .utf8) == "modified after Trash")
    #expect(!FileManager().fileExists(atPath: source.path))
    #expect(try await cold.inspectExistingHistory().records.first?.state == "needsReview")
}

@Test func failedTrashIntentWithIntactOriginalRemainsManualReview() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("one")
    let before = try verifiedTree(source, cancellation: OperationCancellation())
    let legacy = LocalFileOperations(trash: { _ in throw FileOperationFailure.ioFailure })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy)
    _ = await service.perform(.trash(sources: [source]))
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal)
    let record = try #require(try await cold.inspectExistingHistory().records.first)
    #expect(record.state == "needsReview")
    #expect(record.requiresManualTrashReview)
    #expect(!record.canUndo && !record.canRecover)
    #expect(try await cold.retentionRecord(recordID: record.id).canCleanup == false)
    #expect(await cold.undo(recordID: record.id).result.disposition == .failed)
    #expect(await cold.recover(recordID: record.id).result.disposition == .failed)
    #expect(before.matches(try verifiedTree(source, cancellation: OperationCancellation())))
    #expect(try await cold.inspectExistingHistory().records.first?.state == "needsReview")
}

@Test func mergeCopiesRefuseToFlattenHardlinkedSiblings() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("folder")
    let target = fixture.destination.appendingPathComponent("folder")
    for url in [source, target] { try FileManager().createDirectory(at: url, withIntermediateDirectories: false) }
    let file = try fixture.file("one", in: source)
    try FileManager().linkItem(at: file, to: source.appendingPathComponent("two"))
    let service = fixture.service()
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: false)
    let result = await service.perform(plan, resolutions: [try #require(plan.conflicts.first).id: .merge])
    #expect(result.result.disposition == .failed)
    #expect(!FileManager().fileExists(atPath: target.appendingPathComponent("one").path))
    #expect(!FileManager().fileExists(atPath: target.appendingPathComponent("two").path))
}

@Test func unknownSecondTrashOutcomeCannotReportWholeJobRecovered() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let one = try fixture.file("one")
    let two = try fixture.file("two")
    let legacy = LocalFileOperations(trash: { source in
        let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
        try FileManager().moveItem(at: source, to: target)
        if source.lastPathComponent == "two" { throw FileOperationFailure.ioFailure }
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy)
    let result = await service.perform(.trash(sources: [one, two]))
    #expect(result.result.disposition == .partial)
    let record = try #require(try await service.recoveryRecords().records.first)
    #expect(record.state == "needsReview")
    #expect(record.requiresManualTrashReview)
    #expect(!record.canRecover)
    #expect(await service.recover(recordID: record.id).result.disposition == .failed)
    #expect(FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("one").path))
    #expect(FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("two").path))
}

@Test func nativeTrashAccessMetadataTransitionRetainsFullUndoGuard() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("native-access-metadata")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let before = try verifiedTree(source, cancellation: OperationCancellation())
    #expect(before.nativeTrashDigest == before.digest)
    let legacy = LocalFileOperations(trash: { source in
        try FileManager().moveItem(at: source, to: target)
        // Generated bytes on a disposable owned fixture, never a real access token.
        let attribute = Data(repeating: 0, count: 72)
        guard attribute.withUnsafeBytes({ setxattr(target.path, "com.apple.macl", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }) == 0 else {
            throw FileOperationFailure.ioFailure
        }
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy,
                                            nativeTrashPolicy: .regularFilesOnly)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .succeeded)
    let after = try verifiedTree(target, cancellation: OperationCancellation())
    #expect(before.digest != after.digest)
    #expect(before.matchesNativeTrashTransition(after))
    let committed = try #require(try await RecoverableFileOperations(journalDirectory: fixture.journal)
        .inspectExistingHistory().records.first)
    #expect(committed.state == "committed" && committed.canUndo)
    #expect(!committed.nativeTrashMarkChanged)
    #expect(committed.nativeRegularFileTrashContract)
    #expect(!committed.requiresManualTrashReview)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, nativeTrashPolicy: .regularFilesOnly)
    #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
    let restored = try verifiedTree(source, cancellation: OperationCancellation())
    #expect(after.matches(restored))
}

@Test func nativeTrashExistingQuarantineTransitionCommitsAndColdUndo() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("marked.zip")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    try Data(repeating: 0x5A, count: 169).write(to: source, options: .withoutOverwriting)
    let originalMark = Data("0083;67000000;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    let returnedMark = Data("0083;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    let accessMark = Data(repeating: 0x5A, count: 72)
    try setGeneratedTrashAttribute(originalMark, name: CopySecurity.quarantineName, at: source)
    let beforeFamilies = NativeTrashFamilyCollector()
    let before = try verifiedTree(source, cancellation: OperationCancellation(),
                                  nativeTrashFamilyCollector: beforeFamilies)
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager().moveItem(at: supplied, to: target)
        try setGeneratedTrashAttribute(returnedMark, name: CopySecurity.quarantineName, at: target)
        try setGeneratedTrashAttribute(accessMark, name: "com.apple.macl", at: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal,
                                            hooks: RecoveryHooks(), legacy: legacy,
                                            nativeTrashPolicy: .regularFilesOnly)
    let result = await service.perform(.trash(sources: [source]))
    let afterFamilies = NativeTrashFamilyCollector()
    let after = try verifiedTree(target, cancellation: OperationCancellation(),
                                 nativeTrashFamilyCollector: afterFamilies)
    let observedBefore = try #require(beforeFamilies.snapshot())
    let observedAfter = try #require(afterFamilies.snapshot())
    #expect(before.identity.sameObject(as: after.identity))
    #expect(!before.matchesNativeTrashTransition(after))
    #expect(observedBefore.finding(comparedWith: observedAfter, before: before, returned: after)
            == .complete(nativeChanged: [.quarantine], osAccessAttributeChanged: true))
    #expect(result.result.disposition == .succeeded)
    let id = try #require(result.recordID)
    let committed = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(committed.version == 11)
    #expect(committed.steps.first?.nativeTrashMarkChanged == true)
    #expect(committed.state == "committed")
    #expect(committed.steps.count == 1)
    #expect(committed.steps.first?.after == after)
    let summary = try #require(try await service.inspectExistingHistory().records.first)
    #expect(summary.nativeRegularFileTrashContract && summary.nativeTrashMarkChanged)
    let listed = try #require(try await service.inspectOwnedTrash().groups.first { $0.id == id })
    #expect(listed.entries.count == 1 && listed.canRestoreWholeGroup && !listed.canDeleteWholeGroup)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, nativeTrashPolicy: .regularFilesOnly)
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    let restored = try verifiedTree(source, cancellation: OperationCancellation())
    #expect(after.matches(restored))
    #expect(!FileManager().fileExists(atPath: target.path))
    #expect(try await cold.recoveryRecords().records.first?.state == "undone")
}

@Test func nativeDirectoryV12MixedJobKeepsOneRecordAndColdUndo() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let file = try fixture.file("plain.txt", text: "generated mixed file")
    let folder = fixture.source.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let child = try fixture.file("child.txt", in: folder, text: "generated mixed child")
    let beforeFile = try verifiedTree(file, cancellation: OperationCancellation())
    let beforeFolder = try verifiedTree(folder, cancellation: OperationCancellation())
    let destination = fixture.destination
    let legacy = LocalFileOperations(trash: { source in
        let returned = destination.appendingPathComponent(source.lastPathComponent,
            isDirectory: source.hasDirectoryPath)
        try FileManager.default.moveItem(at: source, to: returned)
        return returned
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy,
                                            nativeTrashPolicy: .regularFilesAndDirectories)
    let moved = await service.perform(.trash(sources: [file, folder]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(record.version == 12 && record.steps.count == 2 && record.trashIntents.count == 2)
    #expect(record.steps.first(where: { $0.source == file })?.nativeTrashMarkChanged == false)
    #expect(record.steps.first(where: { $0.source == folder })?.nativeTrashRootAddition == nil)
    #expect(record.steps.first(where: { $0.source == folder })?.nativeTrashDirectoryDescendantIdentity?.count == 32)
    let summary = try #require(try await service.inspectExistingHistory().records.first)
    #expect(summary.nativeDirectoryTrashContract && !summary.nativeRegularFileTrashContract && summary.canUndo)
    let listed = try #require(try await service.inspectOwnedTrash().groups.first { $0.id == id })
    #expect(listed.entries.count == 2 && listed.canRestoreWholeGroup && !listed.canDeleteWholeGroup)
    let narrow = RecoverableFileOperations(journalDirectory: fixture.journal, nativeTrashPolicy: .regularFilesOnly)
    #expect((await narrow.undo(recordID: id)).result.disposition != .succeeded)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal,
                                         nativeTrashPolicy: .regularFilesAndDirectories)
    for cloudRoot in [fixture.source, fixture.destination] {
        let refused = await cold.undo(recordID: id, chosenCloudRoots: [cloudRoot])
        #expect(refused.result.items.first?.status == .failed(.cloudOperationUnsupported))
        #expect(refused.result.items.first?.recoveryURLs.isEmpty == true)
        #expect(try OperationJournal(fixture.journal).inspectRecord(id)?.state == "committed")
    }
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    #expect(beforeFile.matches(try verifiedTree(file, cancellation: OperationCancellation())))
    #expect(beforeFolder.matches(try verifiedTree(folder, cancellation: OperationCancellation())))
    #expect(try Data(contentsOf: child) == Data("generated mixed child".utf8))
    #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("folder").path))
}

@Test func selectedNativeTrashRestoreLeavesIndependentGroupMembersAndRefusesConflict() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let first = try fixture.file("first.txt", in: fixture.source, text: "first")
    let folder = fixture.source.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let child = try fixture.file("child.txt", in: folder, text: "remaining")
    let destination = fixture.destination
    let legacy = LocalFileOperations(trash: { item in
        let returned = destination.appendingPathComponent(item.lastPathComponent, isDirectory: item.hasDirectoryPath)
        try FileManager.default.moveItem(at: item, to: returned)
        return returned
    })
    let engine = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy,
                                           nativeTrashPolicy: .regularFilesAndDirectories)
    let moved = await engine.perform(.trash(sources: [first, folder]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let group = try #require(try await engine.inspectOwnedTrash().groups.first { $0.id == id })
    let firstEntry = try #require(group.entries.first { !$0.isDirectory })
    let folderEntry = try #require(group.entries.first { $0.isDirectory })
    #expect(group.canRestoreSelectedEntry && group.canRestoreWholeGroup)

    let conflict = try await engine.prepareOwnedTrashRestore(recordID: id, entryID: firstEntry.id)
    let occupant = Data("unrelated occupant".utf8)
    try occupant.write(to: first)
    let refused = await engine.restoreOwnedTrashEntry(conflict)
    #expect(refused.result.items.first?.status == .failed(.conflict))
    #expect(refused.result.items.first?.recoveryURLs.isEmpty == true)
    #expect(try Data(contentsOf: first) == occupant)
    #expect(try await engine.inspectOwnedTrash().groups.first?.canRestoreSelectedEntry == true)
    try FileManager.default.removeItem(at: first)

    let stale = try await engine.prepareOwnedTrashRestore(recordID: id, entryID: folderEntry.id)
    let selected = try await engine.prepareOwnedTrashRestore(recordID: id, entryID: firstEntry.id)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, nativeTrashPolicy: .regularFilesAndDirectories)
    #expect(await cold.restoreOwnedTrashEntry(selected).result.items.first?.status == .failed(.invalidRequest))
    #expect(await engine.restoreOwnedTrashEntry(selected).result.disposition == .succeeded)
    #expect(await engine.restoreOwnedTrashEntry(selected).result.items.first?.status == .failed(.invalidRequest))
    #expect(await engine.restoreOwnedTrashEntry(stale).result.items.first?.status == .failed(.sourceChanged))
    #expect(try Data(contentsOf: first) == Data("first".utf8))
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    let remaining = try #require(try await cold.inspectOwnedTrash().groups.first { $0.id == id })
    #expect(remaining.entries.first { $0.id == firstEntry.id }?.state == .restored)
    #expect(remaining.entries.first { $0.id == folderEntry.id }?.state == .retained)
    #expect(remaining.canRestoreWholeGroup && remaining.canRestoreSelectedEntry)
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: child) == Data("remaining".utf8))
    #expect(try await cold.inspectOwnedTrash().groups.isEmpty)
}

@Test(arguments: ["file", "folder", "occupied", "late-occupied", "cold"])
func nativeTrashAlternateNamePreservesOccupantsAndRecordsTheExactRestore(_ scenario: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let folder = scenario == "folder"
    let original: URL
    if folder {
        original = fixture.source.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
        _ = try fixture.file("Child.txt", in: original, text: "checked folder contents")
    } else { original = try fixture.file("Original.txt", text: "recorded original contents") }
    let second = try fixture.file("Another.txt", text: "other retained item")
    let trash = fixture.destination
    let policy: NativeTrashMutationPolicy = folder ? .regularFilesAndDirectories : .regularFilesOnly
    let writer = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(),
        legacy: LocalFileOperations(trash: { item in
            let target = trash.appendingPathComponent(item.lastPathComponent, isDirectory: item.hasDirectoryPath)
            try FileManager.default.moveItem(at: item, to: target)
            return target
        }), nativeTrashPolicy: policy)
    let originalRestore = await writer.perform(.trash(sources: [original, second]))
    try #require(originalRestore.result.disposition == .succeeded)
    let id = try #require(originalRestore.recordID)
    let name = folder ? "Restored Project" : "Restored Original.txt"
    let target = fixture.source.appendingPathComponent(name, isDirectory: folder)
    let occupant = Data("do not replace this unrelated file".utf8)
    try occupant.write(to: URL(fileURLWithPath: original.path, isDirectory: false), options: .withoutOverwriting)
    if scenario == "occupied" { try occupant.write(to: target, options: .withoutOverwriting) }
    var hooks = RecoveryHooks()
    if scenario == "late-occupied" {
        hooks.beforeExclusiveRename = { _, destination in
            guard destination.path == target.path else { throw FileOperationFailure.destinationChanged }
            try occupant.write(to: destination, options: .withoutOverwriting)
        }
    }
    if scenario == "cold" {
        hooks.beforeSync = { _ in throw FileOperationFailure.ioFailure }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, nativeTrashPolicy: policy)
    let group = try #require(try await engine.inspectOwnedTrash().groups.first)
    let entry = try #require(group.entries.first { $0.originalURL.path == original.path })
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await engine.prepareOwnedTrashRestore(recordID: id, entryID: entry.id, alternateName: "../Other.txt")
    }
    await #expect(throws: FileOperationFailure.conflict) {
        try await engine.prepareOwnedTrashRestore(recordID: id, entryID: entry.id, alternateName: "another.txt")
    }
    await #expect(throws: FileOperationFailure.conflict) {
        try await engine.prepareOwnedTrashRestore(recordID: id, entryID: entry.id, alternateName: original.lastPathComponent)
    }
    let plan = try await engine.prepareOwnedTrashRestore(recordID: id, entryID: entry.id, alternateName: name)
    #expect(plan.destinationURL == target)
    let result = await engine.restoreOwnedTrashEntry(plan)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, nativeTrashPolicy: policy)
    if scenario == "occupied" || scenario == "late-occupied" {
        #expect(result.result.items.first?.status == .failed(.conflict)
            && result.result.items.first?.recoveryURLs.isEmpty == true)
        #expect(try Data(contentsOf: target) == occupant)
        #expect(FileManager.default.fileExists(atPath: entry.trashedURL.path))
        let refusal = try #require(try await cold.inspectOwnedTrash().groups.first)
        #expect(refusal.canRestoreSelectedEntry && refusal.entries.first?.restoreDestinationURL == nil)
        return
    }
    if scenario == "cold" {
        #expect(result.result.items.first?.status == .failed(.recoveryUncertain))
        let pending = try #require(try await cold.inspectOwnedTrash().groups.first)
        #expect(pending.canCheckRestoreOutcome
            && pending.entries.first { $0.id == entry.id }?.restoreDestinationURL == target)
        #expect(try await cold.checkOwnedTrashRestore(recordID: id, entryID: entry.id) == .restored)
    } else {
        #expect(result.result.disposition == .succeeded && result.result.items.first?.destination == target)
    }
    let used = try #require(try await cold.inspectOwnedTrash().groups.first)
    #expect(used.entries.first { $0.id == entry.id }?.state == .restored
        && used.entries.first { $0.id == entry.id }?.restoreDestinationURL == target)
    #expect(try Data(contentsOf: URL(fileURLWithPath: original.path, isDirectory: false)) == occupant)
    #expect(try Data(contentsOf: folder ? target.appendingPathComponent("Child.txt") : target)
        == Data((folder ? "checked folder contents" : "recorded original contents").utf8))
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: second) == Data("other retained item".utf8))
}

@Test func opensOnlyTheRecordedOriginalTrashFolderWithoutResolvingTheFile() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let original = try fixture.file("Recorded.txt")
    let trashed = fixture.destination.appendingPathComponent(original.lastPathComponent)
    let legacy = LocalFileOperations(trash: { item in
        try FileManager.default.moveItem(at: item, to: trashed)
        return trashed
    })
    let engine = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(),
        legacy: legacy, nativeTrashPolicy: .regularFilesOnly)
    let moved = await engine.perform(.trash(sources: [original]))
    try #require(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, nativeTrashPolicy: .regularFilesOnly)
    let before = try #require(try await cold.inspectOwnedTrash().groups.first(where: { $0.id == id }))
    let row = try #require(before.entries.first)
    let occupant = try fixture.file("Recorded.txt", text: "new occupant")
    let checked = try await cold.checkedOriginalTrashFolder(recordID: id, entryID: row.id, expecting: row.originalURL, excluding: [])
    #expect(checked.path == fixture.source.path)
    #expect(try Data(contentsOf: occupant) == Data("new occupant".utf8))
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await cold.checkedOriginalTrashFolder(recordID: id, entryID: row.id, expecting: trashed, excluding: [])
    }
    await #expect(throws: FileOperationFailure.cloudOperationUnsupported) {
        try await cold.checkedOriginalTrashFolder(recordID: id, entryID: row.id, expecting: row.originalURL, excluding: [fixture.source])
    }
    let retained = fixture.root.appendingPathComponent("Old Parent", isDirectory: true)
    try FileManager.default.moveItem(at: fixture.source, to: retained)
    try FileManager.default.createDirectory(at: fixture.source, withIntermediateDirectories: false)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await cold.checkedOriginalTrashFolder(recordID: id, entryID: row.id, expecting: row.originalURL, excluding: [])
    }
    let after = try #require(try await cold.inspectOwnedTrash().groups.first(where: { $0.id == id }))
    #expect(after.entries.count == 1 && after.entries.first?.state == .retained && after.canRestoreWholeGroup)
    #expect(try Data(contentsOf: trashed) == Data("original".utf8))
    #expect(try Data(contentsOf: retained.appendingPathComponent("Recorded.txt")) == Data("new occupant".utf8))
    #expect(try await cold.checkedRecordedTrashItem(recordID: id, entryID: row.id, expecting: row.trashedURL, excluding: []) == row.trashedURL)
    await #expect(throws: FileOperationFailure.cloudOperationUnsupported) {
        try await cold.checkedRecordedTrashItem(recordID: id, entryID: row.id, expecting: row.trashedURL, excluding: [fixture.destination])
    }
    let displaced = fixture.destination.appendingPathComponent("Original Trash item")
    try FileManager.default.moveItem(at: trashed, to: displaced)
    try Data("original".utf8).write(to: trashed, options: .withoutOverwriting)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await cold.checkedRecordedTrashItem(recordID: id, entryID: row.id, expecting: row.trashedURL, excluding: [])
    }
    #expect(try Data(contentsOf: displaced) == Data("original".utf8))
    #expect(try await cold.inspectOwnedTrash().groups.first?.entries.first?.state == .retained)
}

@Test func selectedNativeTrashRestoreColdCheckNeverReplaysOrRestoresAnotherEntry() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let first = try fixture.file("first.txt", in: fixture.source, text: "first")
    let second = try fixture.file("second.txt", in: fixture.source, text: "second")
    let destination = fixture.destination
    let legacy = LocalFileOperations(trash: { item in
        let returned = destination.appendingPathComponent(item.lastPathComponent)
        try FileManager.default.moveItem(at: item, to: returned)
        return returned
    })
    var hooks = RecoveryHooks()
    hooks.beforeSync = { path in if path == first { throw FileOperationFailure.ioFailure } }
    let engine = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy,
                                           nativeTrashPolicy: .regularFilesOnly)
    let moved = await engine.perform(.trash(sources: [first, second]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let group = try #require(try await engine.inspectOwnedTrash().groups.first)
    let firstEntry = try #require(group.entries.first { $0.originalURL == first })
    let secondEntry = try #require(group.entries.first { $0.originalURL == second })

    do {
        let journal = try OperationJournal(fixture.journal)
        let edit = try #require(try journal.openEdit(id))
        try edit.beginSelectedTrashRestore(at: secondEntry.id)
        try journal.save(edit)
    }
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, nativeTrashPolicy: .regularFilesOnly)
    try FileManager.default.linkItem(at: secondEntry.trashedURL, to: second)
    #expect(try await cold.checkOwnedTrashRestore(recordID: id, entryID: secondEntry.id) == .unconfirmed)
    try FileManager.default.removeItem(at: second)
    let occupant = Data("Unrelated generated file".utf8)
    try occupant.write(to: second, options: .withoutOverwriting)
    #expect(try await cold.checkOwnedTrashRestore(recordID: id, entryID: secondEntry.id) == .stillInTrashWithNameConflict)
    #expect(try Data(contentsOf: second) == occupant)
    #expect(try Data(contentsOf: secondEntry.trashedURL) == Data("second".utf8))
    let confirmed = try #require(try await cold.inspectOwnedTrash().groups.first)
    #expect(!confirmed.reviewRequired && confirmed.canRestoreSelectedEntry)

    let plan = try await engine.prepareOwnedTrashRestore(recordID: id, entryID: firstEntry.id)
    let interrupted = await engine.restoreOwnedTrashEntry(plan)
    #expect(interrupted.result.items.first?.status == .failed(.recoveryUncertain))
    #expect(try Data(contentsOf: first) == Data("first".utf8))
    #expect(try Data(contentsOf: second) == occupant)
    let pending = try #require(try await cold.inspectOwnedTrash().groups.first)
    #expect(pending.reviewRequired && pending.canCheckRestoreOutcome)
    #expect(!pending.canRestoreWholeGroup && !pending.canRestoreSelectedEntry)
    #expect(pending.recoveryRecord?.selectedTrashRestoreNeedsCheck == true)
    #expect(pending.entries.first { $0.id == firstEntry.id }?.state == .restoreUnconfirmed)
    #expect(await cold.recover(recordID: id).result.disposition != .succeeded)
    #expect(await cold.undo(recordID: id).result.disposition != .succeeded)
    #expect(try Data(contentsOf: second) == occupant)
    try occupant.write(to: firstEntry.trashedURL, options: .withoutOverwriting)
    #expect(try await cold.checkOwnedTrashRestore(recordID: id, entryID: firstEntry.id) == .restored)
    #expect(try Data(contentsOf: firstEntry.trashedURL) == occupant)
    let remaining = try #require(try await cold.inspectOwnedTrash().groups.first)
    #expect(!remaining.reviewRequired && remaining.canRestoreWholeGroup)
    #expect(remaining.entries.first { $0.id == firstEntry.id }?.state == .restored)
    #expect(try Data(contentsOf: secondEntry.trashedURL) == Data("second".utf8))
}

#if DEBUG
@Test func nativeDirectoryV12MarkedRootWitnessIsVersionFencedAndColdUndoBounded() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("marked-folder", isDirectory: true)
    let target = fixture.destination.appendingPathComponent("marked-folder", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("child.txt", in: source, text: "generated marked child")
    let originalMark = Data("0086;67000001;GeneratedBefore;".utf8)
    let returnedMark = Data("0082;67000002;GeneratedAfter;".utf8)
    let restoredMark = Data("0082;67000003;GeneratedRestored;".utf8)
    try setGeneratedTrashAttribute(originalMark, name: CopySecurity.quarantineName, at: source)
    var forwardHooks = RecoveryHooks()
    forwardHooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: returnedMark, osAccess: Data(repeating: 0x5A, count: 72))
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: forwardHooks,
                                            legacy: legacy, nativeTrashPolicy: .regularFilesAndDirectories)
    let moved = await service.perform(.trash(sources: [source]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    let step = try #require(record.steps.first)
    let after = try #require(step.after)
    let proof = try #require(step.nativeTrashRootAddition)
    #expect(record.version == 12 && proof.validates(before: step.before, after: after))
    #expect(!proof.validatesAdditiveRoot(before: step.before, after: after))
    #expect(step.nativeTrashDirectoryDescendantIdentity == proof.afterDescendantIdentity)
    var missing = record
    missing.steps[0].nativeTrashRootAddition = nil
    do { try OperationJournal.validate(missing); Issue.record("v12 changed-root step must keep its witness") }
    catch { }
    var missingIdentity = record
    missingIdentity.steps[0].nativeTrashDirectoryDescendantIdentity = nil
    do { try OperationJournal.validate(missingIdentity); Issue.record("v12 directory step must bind descendant identity") }
    catch { }
    var mislabeled = record
    mislabeled.version = 9
    do { try OperationJournal.validate(mislabeled); Issue.record("v9 cannot adopt a v12 root rewrite") }
    catch { }
    var coldHooks = forwardHooks
    coldHooks.nativeTrashInverseRestoredSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
        quarantine: restoredMark, osAccess: Data(repeating: 0xA5, count: 72))
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: coldHooks,
                                         nativeTrashPolicy: .regularFilesAndDirectories)
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    let undone = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(undone.state == "undone" && undone.steps.first?.undone == true)
    let restored = try verifiedTree(source, cancellation: OperationCancellation(),
                                    nativeTrashSyntheticRootMetadata: coldHooks.nativeTrashInverseRestoredSyntheticRootMetadata)
    #expect(undone.steps.first?.after == restored)
    #expect(after.identity.sameObject(as: restored.identity))
    #expect(try Data(contentsOf: source.appendingPathComponent("child.txt")) == Data("generated marked child".utf8))
}

#endif

@Test(arguments: [true, false])
func nativeDirectoryV12ColdRetrashAcceptsOnlyRootQuarantineRewrite(_ priorMarkPresent: Bool) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("marked-folder", isDirectory: true)
    let target = fixture.destination.appendingPathComponent("marked-folder", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    let child = try fixture.file("child.txt", in: source, text: "stable generated child")
    let originalMark = Data("0086;67000001;GeneratedBefore;".utf8)
    let firstMark = Data("0082;67000002;GeneratedFirst;".utf8)
    let secondMark = Data("0082;67000003;GeneratedSecond;".utf8)
    let access = Data(repeating: 0x5A, count: 72)
    if priorMarkPresent {
        try setGeneratedTrashAttribute(originalMark, name: CopySecurity.quarantineName, at: source)
    }
    try setGeneratedTrashAttribute(access, name: "com.apple.macl", at: source)
    func legacy(rewriting mark: Data) -> LocalFileOperations {
        LocalFileOperations(trash: { supplied in
            try FileManager.default.moveItem(at: supplied, to: target)
            try setGeneratedTrashAttribute(mark, name: CopySecurity.quarantineName, at: target)
            return target
        })
    }
    let first = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(),
                                          legacy: legacy(rewriting: firstMark),
                                          nativeTrashPolicy: .regularFilesAndDirectories)
    let moved = await first.perform(.trash(sources: [source]))
    #expect(moved.result.disposition == .succeeded)
    let firstID = try #require(moved.recordID)
    let firstStep = try #require(try OperationJournal(fixture.journal).inspectRecord(firstID)?.steps.first)
    let firstProof = try #require(firstStep.nativeTrashRootAddition)
    #expect((firstProof.beforeRootQuarantine != nil) == priorMarkPresent)
    #expect(firstProof.beforeOSAccess == firstProof.afterOSAccess)
    #expect(!firstProof.validates(before: firstStep.before, after: try #require(firstStep.after)))
    #expect(firstProof.validatesNativeDirectoryV12(before: firstStep.before,
        after: try #require(firstStep.after)))
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal,
                                         nativeTrashPolicy: .regularFilesAndDirectories)
    #expect(await cold.undo(recordID: firstID).result.disposition == .succeeded)
    #expect(try Data(contentsOf: child) == Data("stable generated child".utf8))
    let second = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(),
                                           legacy: legacy(rewriting: secondMark),
                                           nativeTrashPolicy: .regularFilesAndDirectories)
    let retrash = await second.perform(.trash(sources: [source]))
    #expect(retrash.result.disposition == .succeeded)
    let secondID = try #require(retrash.recordID)
    let secondStep = try #require(try OperationJournal(fixture.journal).inspectRecord(secondID)?.steps.first)
    let secondProof = try #require(secondStep.nativeTrashRootAddition)
    #expect(secondProof.beforeOSAccess == secondProof.afterOSAccess)
    #expect(secondProof.beforeRootQuarantine != nil)
    #expect(secondProof.validatesNativeDirectoryV12(before: secondStep.before,
        after: try #require(secondStep.after)))
    var older = try #require(try OperationJournal(fixture.journal).inspectRecord(secondID))
    older.version = 9
    do { try OperationJournal.validate(older); Issue.record("v9 cannot use a v12 quarantine-only root proof") }
    catch { }
}

@Test func nativeDirectoryV12ForwardRejectsSameByteChildReplacement() async throws {
    final class Calls: @unchecked Sendable {
        let lock = NSLock()
        var count = 0
        func increment() { lock.withLock { count += 1 } }
        var value: Int { lock.withLock { count } }
    }
    #if DEBUG
    let phases = ["precall", "native-call", "post-sync"]
    #else
    let phases = ["native-call", "post-sync"]
    #endif
    for phase in phases {
        let fixture = try RecoveryFixture(); defer { fixture.remove() }
        let source = fixture.source.appendingPathComponent("folder", isDirectory: true)
        let target = fixture.destination.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        let child = try fixture.file("child.txt", in: source, text: "same generated bytes")
        let calls = Calls()
        var hooks = RecoveryHooks()
        if phase == "precall" {
            #if DEBUG
            hooks.nativeTrashBeforeSourceRecheck = {
                let bytes = try Data(contentsOf: child)
                try FileManager.default.removeItem(at: child)
                try bytes.write(to: child, options: .withoutOverwriting)
            }
            #endif
        } else if phase == "post-sync" {
            hooks.beforeSync = { _ in
                let movedChild = target.appendingPathComponent("child.txt")
                let bytes = try Data(contentsOf: movedChild)
                try FileManager.default.removeItem(at: movedChild)
                try bytes.write(to: movedChild, options: .withoutOverwriting)
            }
        }
        let legacy = LocalFileOperations(trash: { supplied in
            calls.increment()
            try FileManager.default.moveItem(at: supplied, to: target)
            if phase == "native-call" {
                let movedChild = target.appendingPathComponent("child.txt")
                let bytes = try Data(contentsOf: movedChild)
                try FileManager.default.removeItem(at: movedChild)
                try bytes.write(to: movedChild, options: .withoutOverwriting)
            }
            return target
        })
        let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy,
                                                nativeTrashPolicy: .regularFilesAndDirectories)
        let result = await service.perform(.trash(sources: [source]))
        #expect(result.result.disposition != .succeeded, "\(phase)")
        #expect(calls.value == (phase == "precall" ? 0 : 1), "\(phase)")
        let id = try #require(result.recordID)
        let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
        #expect(record.state == "needsReview" && record.steps.isEmpty, "\(phase)")
        #expect(try Data(contentsOf: phase == "precall" ? child : target.appendingPathComponent("child.txt"))
                == Data("same generated bytes".utf8), "\(phase)")
    }
}

@Test func nativeDirectoryV12ColdUndoRejectsSameByteReplacedDescendant() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("folder", isDirectory: true)
    let target = fixture.destination.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("child.txt", in: source, text: "same generated bytes")
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let forward = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy,
                                            nativeTrashPolicy: .regularFilesAndDirectories)
    let moved = await forward.perform(.trash(sources: [source]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let child = target.appendingPathComponent("child.txt")
    let bytes = try Data(contentsOf: child)
    try FileManager.default.removeItem(at: child)
    try bytes.write(to: child, options: .withoutOverwriting)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal,
                                         nativeTrashPolicy: .regularFilesAndDirectories)
    #expect((await cold.undo(recordID: id)).result.disposition != .succeeded)
    #expect(try OperationJournal(fixture.journal).inspectRecord(id)?.state == "needsReview")
    #expect(FileManager.default.fileExists(atPath: target.path))
    #expect(!FileManager.default.fileExists(atPath: source.path))
}

@Test func nativeDirectoryV12InverseRejectsSameByteChildReplacementAfterRenameAndSync() async throws {
    for phase in ["after-rename", "before-sync"] {
        let fixture = try RecoveryFixture(); defer { fixture.remove() }
        let source = fixture.source.appendingPathComponent("folder", isDirectory: true)
        let target = fixture.destination.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        _ = try fixture.file("child.txt", in: source, text: "same generated bytes")
        let legacy = LocalFileOperations(trash: { supplied in
            try FileManager.default.moveItem(at: supplied, to: target)
            return target
        })
        let forward = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy,
                                                nativeTrashPolicy: .regularFilesAndDirectories)
        let moved = await forward.perform(.trash(sources: [source]))
        #expect(moved.result.disposition == .succeeded)
        let id = try #require(moved.recordID)
        var inverseHooks = RecoveryHooks()
        if phase == "after-rename" {
            inverseHooks.afterRename = {
                let child = source.appendingPathComponent("child.txt")
                let bytes = try! Data(contentsOf: child)
                try! FileManager.default.removeItem(at: child)
                try! bytes.write(to: child, options: .withoutOverwriting)
            }
        } else {
            inverseHooks.beforeSync = { _ in
                let child = source.appendingPathComponent("child.txt")
                let bytes = try Data(contentsOf: child)
                try FileManager.default.removeItem(at: child)
                try bytes.write(to: child, options: .withoutOverwriting)
            }
        }
        let cold = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: inverseHooks,
                                             nativeTrashPolicy: .regularFilesAndDirectories)
        #expect((await cold.undo(recordID: id)).result.disposition != .succeeded, "\(phase)")
        let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
        #expect(record.state == "needsReview" && record.steps.first?.undone == false, "\(phase)")
        #expect(try Data(contentsOf: source.appendingPathComponent("child.txt"))
                == Data("same generated bytes".utf8), "\(phase)")
        #expect(!FileManager.default.fileExists(atPath: target.path), "\(phase)")
    }
}

@Test func nativeDirectoryV12ColdUndoPreservesOriginalSlotCollision() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("folder", isDirectory: true)
    let target = fixture.destination.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("child.txt", in: source, text: "original generated child")
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let forward = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy,
                                            nativeTrashPolicy: .regularFilesAndDirectories)
    let moved = await forward.perform(.trash(sources: [source]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("other.txt", in: source, text: "unrelated generated child")
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal,
                                         nativeTrashPolicy: .regularFilesAndDirectories)
    let refused = await cold.undo(recordID: id)
    #expect(refused.result.items.first?.status == .failed(.conflict))
    #expect(refused.result.items.first?.recoveryURLs.isEmpty == true)
    #expect(try OperationJournal(fixture.journal).inspectRecord(id)?.state == "committed")
    #expect(try Data(contentsOf: source.appendingPathComponent("other.txt"))
            == Data("unrelated generated child".utf8))
    #expect(try Data(contentsOf: target.appendingPathComponent("child.txt"))
            == Data("original generated child".utf8))
    try FileManager.default.removeItem(at: source)
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: source.appendingPathComponent("child.txt")) == Data("original generated child".utf8))
}

@Test(arguments: ["file-conflict", "directory-conflict", "partial-conflict", "partial-stop"])
func nativeTrashGroupKeepsRemainingRestoreAfterLateRefusal(_ scenario: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let directory = scenario != "file-conflict"
    let first = try fixture.file("first.txt", text: "first")
    let second: URL
    if directory {
        second = fixture.source.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        _ = try fixture.file("child.txt", in: second, text: "second")
    } else {
        second = try fixture.file("second.txt", text: "second")
    }
    let trash = fixture.destination
    let policy: NativeTrashMutationPolicy = directory ? .regularFilesAndDirectories : .regularFilesOnly
    let forward = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(),
        legacy: LocalFileOperations(trash: { item in
            let target = trash.appendingPathComponent(item.lastPathComponent, isDirectory: item.hasDirectoryPath)
            try FileManager.default.moveItem(at: item, to: target)
            return target
        }), nativeTrashPolicy: policy)
    let moved = await forward.perform(.trash(sources: [first, second]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let partial = scenario.hasPrefix("partial")
    let blocked = partial ? first : second
    let stopped = scenario == "partial-stop"
    let occupant = Data("unrelated generated occupant".utf8)
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, destination in
        guard destination.lastPathComponent == blocked.lastPathComponent else { return }
        if stopped { throw CancellationError() }
        try occupant.write(to: destination, options: .withoutOverwriting)
    }
    let inverse = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, nativeTrashPolicy: policy)
    let refused = await inverse.undo(recordID: id)
    let outcome = try #require(refused.result.items.first { $0.destination?.lastPathComponent == blocked.lastPathComponent })
    #expect(outcome.status == (stopped ? .cancelled : .failed(.conflict)))
    #expect(refused.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
    #expect(refused.result.items.filter { $0.status == .succeeded }.count == (partial ? 1 : 0))
    if !stopped { #expect(try Data(contentsOf: blocked) == occupant) }
    let retained = trash.appendingPathComponent(blocked.lastPathComponent)
    #expect(try Data(contentsOf: directory && !partial ? retained.appendingPathComponent("child.txt") : retained)
        == Data((partial ? "first" : "second").utf8))

    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, nativeTrashPolicy: policy)
    let group = try #require(try await cold.inspectOwnedTrash().groups.first { $0.id == id })
    #expect(group.canRestoreWholeGroup && !group.reviewRequired)
    #expect(group.entries.filter { $0.state == .restored }.count == (partial ? 1 : 0))
    if !stopped { try FileManager.default.removeItem(at: blocked) }
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: first) == Data("first".utf8))
    #expect(try Data(contentsOf: directory ? second.appendingPathComponent("child.txt") : second) == Data("second".utf8))
    #expect(try await cold.inspectOwnedTrash().groups.isEmpty)
}

@Test func nativeDirectoryV12UncertainIntentStaysReviewOnly() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("folder", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
    _ = try fixture.file("child.txt", in: source, text: "generated child")
    let legacy = LocalFileOperations(trash: { _ in throw FileOperationFailure.ioFailure })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy,
                                            nativeTrashPolicy: .regularFilesAndDirectories)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition != .succeeded)
    let id = try #require(result.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(record.version == 12 && record.state == "needsReview")
    #expect(record.trashIntents.count == 1 && record.steps.isEmpty)
    let summary = try #require(try await service.inspectExistingHistory().records.first)
    #expect(summary.nativeDirectoryTrashContract && !summary.canRecover && !summary.canUndo)
    #expect(try await service.inspectOwnedTrash().groups.isEmpty)
    #expect((await service.recover(recordID: id)).result.disposition != .succeeded)
    #expect(try Data(contentsOf: source.appendingPathComponent("child.txt")) == Data("generated child".utf8))
}

#if DEBUG
@Test func olderTrashRecordCannotBorrowV11RootMarkRewrite() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("Legacy.txt", text: "Generated older contract bytes")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let originalMark = Data("0082;67000001;GeneratedLegacy;".utf8)
    let inverseMark = Data("0082;67000002;GeneratedInverse;".utf8)
    try setGeneratedTrashAttribute(originalMark, name: CopySecurity.quarantineName, at: source)
    var forwardHooks = RecoveryHooks()
    forwardHooks.nativeTrashQualificationMode = .strict
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        return target
    })
    let forward = RecoverableFileOperations(journalDirectory: fixture.journal,
        hooks: forwardHooks, legacy: legacy)
    let moved = await forward.perform(.trash(sources: [source]))
    #expect(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    let before = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(before.version == 3 && before.steps.first?.nativeTrashMarkChanged == nil)
    var inverseHooks = RecoveryHooks()
    inverseHooks.afterRename = {
        try! setGeneratedTrashAttribute(inverseMark, name: CopySecurity.quarantineName, at: source)
    }
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: inverseHooks)
    let undo = await cold.undo(recordID: id)
    #expect(undo.result.disposition != .succeeded)
    #expect(try OperationJournal(fixture.journal).inspectRecord(id)?.state == "needsReview")
    #expect(try Data(contentsOf: source) == Data("Generated older contract bytes".utf8))
}
#endif

@Test(arguments: ["quarantine-only", "other-xattr", "os-access", "content", "removed-quarantine", "empty-quarantine"])
func ordinaryColdTrashUndoRequiresOnlyNonemptyRootQuarantineRewrite(_ variant: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("Generated.txt", text: "Generated ordinary cold Undo bytes.\n")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let quarantineAfterTrash = Data("0083;67000001;GeneratedTrash;".utf8)
    let quarantineAfterInverse = Data("0083;67000002;GeneratedUndo;".utf8)
    let access = Data(repeating: 0x5A, count: 72)
    let original = try verifiedTree(source, cancellation: .init())
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        try setGeneratedTrashAttribute(quarantineAfterTrash, name: CopySecurity.quarantineName, at: target)
        try setGeneratedTrashAttribute(access, name: "com.apple.macl", at: target)
        return target
    })
    let forward = RecoverableFileOperations(journalDirectory: fixture.journal,
                                            hooks: RecoveryHooks(), legacy: legacy)
    let trashed = await forward.perform(.trash(sources: [source]))
    #expect(trashed.result.disposition == .succeeded)
    let id = try #require(trashed.recordID)
    #expect(try OperationJournal(fixture.journal).inspectRecord(id)?.version == 11)
    #expect(try OperationJournal(fixture.journal).inspectRecord(id)?.steps.first?.nativeTrashMarkChanged == true)
    let trashFamilies = NativeTrashFamilyCollector()
    let trashProjection = NativeRenameSecurityProjection()
    let trashParent = try DirectoryAnchor(target.deletingLastPathComponent(), resolve: false)
    let after = try verifiedTree(parent: trashParent.fd, name: target.lastPathComponent,
        cancellation: .init(), nativeRename: trashProjection, nativeTrashFamilyCollector: trashFamilies)
    #expect(original.identity.sameObject(as: after.identity))
    var hooks = RecoveryHooks()
    hooks.afterRename = {
        if variant == "removed-quarantine" {
            precondition(removexattr(source.path, CopySecurity.quarantineName, XATTR_NOFOLLOW) == 0)
        } else {
            try! setGeneratedTrashAttribute(variant == "empty-quarantine" ? Data() : quarantineAfterInverse,
                                             name: CopySecurity.quarantineName, at: source)
        }
        if variant == "other-xattr" {
            try! setGeneratedTrashAttribute(Data("generated unrelated metadata".utf8),
                                             name: "com.traverse.generated-other", at: source)
        } else if variant == "os-access" {
            try! setGeneratedTrashAttribute(Data(repeating: 0x6B, count: 72),
                                             name: "com.apple.macl", at: source)
        } else if variant == "content" {
            let fd = open(source.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            precondition(fd >= 0)
            let byte = Data([0x58])
            precondition(byte.withUnsafeBytes { pwrite(fd, $0.baseAddress, $0.count, 0) } == 1)
            close(fd)
        }
    }
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks)
    let undo = await cold.undo(recordID: id)
    let restoredFamilies = NativeTrashFamilyCollector()
    let restoredProjection = NativeRenameSecurityProjection()
    let restoredParent = try DirectoryAnchor(source.deletingLastPathComponent(), resolve: false)
    let restored = try verifiedTree(parent: restoredParent.fd, name: source.lastPathComponent,
        cancellation: .init(), nativeRename: restoredProjection, nativeTrashFamilyCollector: restoredFamilies)
    #expect(original.identity.sameObject(as: restored.identity))
    #expect(after.digest != restored.digest)
    let beforeFamily = try #require(trashFamilies.snapshot())
    let afterFamily = try #require(restoredFamilies.snapshot())
    let persisted = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    if variant == "quarantine-only" {
        #expect(beforeFamily.finding(comparedWith: afterFamily, before: after, returned: restored)
                == .complete(nativeChanged: [.quarantine], osAccessAttributeChanged: false))
        #expect(!trashProjection.permitsNativeTransition(to: restoredProjection,
            before: after, after: restored, origin: nil))
        #expect(undo.result.disposition == .succeeded)
        #expect(persisted.state == "undone")
    } else {
        #expect(undo.result.items.contains { $0.status == .failed(.recoveryUncertain) })
        #expect(persisted.state == "needsReview")
    }
}

@Test(arguments: [true, false])
func nativeTrashV11ExistingAccessAcceptsQuarantineOnlyRewriteAndColdUndo(_ priorMarkPresent: Bool) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("marked.zip", text: String(repeating: "Z", count: 169))
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let originalMark = Data("0083;67000000;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    let returnedMark = Data("0083;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    let access = Data(repeating: 0x5A, count: 72)
    if priorMarkPresent {
        try setGeneratedTrashAttribute(originalMark, name: CopySecurity.quarantineName, at: source)
    }
    try setGeneratedTrashAttribute(access, name: "com.apple.macl", at: source)
    let beforeCollector = NativeTrashFamilyCollector()
    let before = try verifiedTree(source, cancellation: OperationCancellation(),
                                  nativeTrashFamilyCollector: beforeCollector)
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager.default.moveItem(at: supplied, to: target)
        try setGeneratedTrashAttribute(returnedMark, name: CopySecurity.quarantineName, at: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal,
                                            hooks: RecoveryHooks(), legacy: legacy,
                                            nativeTrashPolicy: .regularFilesOnly)
    let moved = await service.perform(.trash(sources: [source]))
    #expect(moved.result.disposition == .succeeded)
    let afterCollector = NativeTrashFamilyCollector()
    let after = try verifiedTree(target, cancellation: OperationCancellation(),
                                 nativeTrashFamilyCollector: afterCollector)
    let observedBefore = try #require(beforeCollector.snapshot())
    let observedAfter = try #require(afterCollector.snapshot())
    #expect(observedBefore.finding(comparedWith: observedAfter, before: before, returned: after)
        == .complete(nativeChanged: [.quarantine], osAccessAttributeChanged: false))
    let id = try #require(moved.recordID)
    let committed = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(committed.version == 11 && committed.state == "committed")
    #expect(committed.steps.first?.nativeTrashMarkChanged == true)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal,
                                         nativeTrashPolicy: .regularFilesOnly)
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: source) == Data(String(repeating: "Z", count: 169).utf8))
}

@Test(arguments: ["other-xattr", "body-change"])
func nativeTrashExistingQuarantineTransitionRefusesUnrelatedChanges(_ variant: String) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("marked.zip", text: String(repeating: "Z", count: 169))
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let originalMark = Data("0083;67000000;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    let returnedMark = Data("0083;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    try setGeneratedTrashAttribute(originalMark, name: CopySecurity.quarantineName, at: source)
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager().moveItem(at: supplied, to: target)
        try setGeneratedTrashAttribute(returnedMark, name: CopySecurity.quarantineName, at: target)
        try setGeneratedTrashAttribute(Data(repeating: 0x5A, count: 72), name: "com.apple.macl", at: target)
        if variant == "other-xattr" {
            try setGeneratedTrashAttribute(Data("generated other".utf8),
                                           name: "com.traverse.generated-other", at: target)
        }
        if variant == "body-change" {
            let fd = open(target.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw FileOperationFailure.ioFailure }
            defer { close(fd) }
            let update = Data([0x58])
            guard update.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) == 1 else {
                throw FileOperationFailure.ioFailure
            }
        }
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal,
                                            hooks: RecoveryHooks(), legacy: legacy)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .failed)
    let id = try #require(result.recordID)
    let record = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    #expect(record.state == "needsReview")
    #expect(record.trashIntents.count == 1 && record.steps.isEmpty)
    #expect(!FileManager().fileExists(atPath: source.path))
    #expect(FileManager().fileExists(atPath: target.path))
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal)
    #expect(try await cold.recoveryRecords().records.first?.canUndo == false)
}

@Test func nativeTrashExistingQuarantineTransitionColdUndoRefusesLateEdit() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("marked.zip", text: String(repeating: "Z", count: 169))
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let originalMark = Data("0083;67000000;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    let returnedMark = Data("0083;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    try setGeneratedTrashAttribute(originalMark, name: CopySecurity.quarantineName, at: source)
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager().moveItem(at: supplied, to: target)
        try setGeneratedTrashAttribute(returnedMark, name: CopySecurity.quarantineName, at: target)
        try setGeneratedTrashAttribute(Data(repeating: 0x5A, count: 72), name: "com.apple.macl", at: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal,
                                            hooks: RecoveryHooks(), legacy: legacy)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .succeeded)
    let id = try #require(result.recordID)
    let laterMark = Data("0083;67000002;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8)
    try setGeneratedTrashAttribute(laterMark, name: CopySecurity.quarantineName, at: target)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal)
    #expect(await cold.undo(recordID: id).result.disposition == .failed)
    #expect(!FileManager().fileExists(atPath: source.path))
    #expect(FileManager().fileExists(atPath: target.path))
}

#if DEBUG
@Test func nativeTrashObservedProvenancePairUsesOrdinaryDefaultAndFullUndoGuard() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("native-provenance-pair", text: String(repeating: "Z", count: 169))
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let pair = try NativeTrashSyntheticRootMetadata(
        provenance: Data("generated provenance".utf8), osAccess: Data(repeating: 0x5A, count: 72))
    var hooks = RecoveryHooks()
    hooks.nativeTrashSyntheticRootMetadata = pair
    let legacy = LocalFileOperations(trash: { supplied in
        try FileManager().moveItem(at: supplied, to: target)
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .succeeded)
    let id = try #require(result.recordID)
    let committed = try #require(try OperationJournal(fixture.journal).inspectRecord(id))
    let virtualAfter = try verifiedTree(target, cancellation: OperationCancellation(),
                                        nativeTrashSyntheticRootMetadata: pair)
    #expect(committed.state == "committed")
    #expect(committed.steps.first?.after == virtualAfter)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal)
    #expect(await cold.undo(recordID: id).result.disposition == .failed)
    #expect(FileManager().fileExists(atPath: target.path))
    #expect(!FileManager().fileExists(atPath: source.path))
}
#endif

@Test func nativeTrashStillRejectsUnrelatedMetadataChanges() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("unrelated-metadata")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let legacy = LocalFileOperations(trash: { source in
        try FileManager().moveItem(at: source, to: target)
        let attribute = Data("changed user metadata".utf8)
        guard attribute.withUnsafeBytes({ setxattr(target.path, "com.macexplorer.unrelated-fixture", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }) == 0 else {
            throw FileOperationFailure.ioFailure
        }
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .failed)
    let record = try #require(try await service.recoveryRecords().records.first)
    #expect(record.state == "needsReview")
    #expect(!record.canUndo)
    #expect(record.locations.contains(target))
}

@Test func nativeTrashLaterAccessMetadataEditBlocksUndo() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("native-access-edit")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let legacy = LocalFileOperations(trash: { source in
        try FileManager().moveItem(at: source, to: target)
        let attribute = Data(repeating: 0, count: 72)
        guard attribute.withUnsafeBytes({ setxattr(target.path, "com.apple.macl", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }) == 0 else { throw FileOperationFailure.ioFailure }
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .succeeded)
    let changed = Data(repeating: 1, count: 72)
    #expect(changed.withUnsafeBytes({ setxattr(target.path, "com.apple.macl", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }) == 0)
    #expect(await service.undo(recordID: try #require(result.recordID)).result.disposition == .failed)
    #expect(!FileManager().fileExists(atPath: source.path))
    #expect(FileManager().fileExists(atPath: target.path))
}

@Test func nativeTrashInterruptedUndoReconcilesFullPostTrashMetadata() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("native-access-recover")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let legacy = LocalFileOperations(trash: { source in
        try FileManager().moveItem(at: source, to: target)
        let attribute = Data(repeating: 0, count: 72)
        guard attribute.withUnsafeBytes({ setxattr(target.path, "com.apple.macl", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }) == 0 else { throw FileOperationFailure.ioFailure }
        return target
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: RecoveryHooks(), legacy: legacy)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .succeeded)
    let id = try #require(result.recordID)
    do {
        let journal = try OperationJournal(fixture.journal)
        var record = try #require(try journal.inspect().records.first(where: { $0.id == id }))
        record.state = "undoing"; try journal.saveSnapshot(&record)
        let from = try DirectoryAnchor(fixture.destination)
        let to = try DirectoryAnchor(fixture.source)
        try exclusiveRename(from: from.fd, name: target.lastPathComponent, to: to.fd, name: source.lastPathComponent)
    }
    #expect(await service.recover(recordID: id).result.disposition == .succeeded)
    #expect(FileManager().fileExists(atPath: source.path))
    #expect(!FileManager().fileExists(atPath: target.path))
}

private final class NativeTrashObservationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { value += 1; return value } }
    var count: Int { lock.withLock { value } }
}

@Test func nativeTrashRetriesOnlyUnstableAccessMetadataObservation() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("native-observation-race")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let counter = NativeTrashObservationCounter()
    let legacy = LocalFileOperations(trash: { source in
        try FileManager().moveItem(at: source, to: target)
        return target
    })
    let hooks = RecoveryHooks(duringNativeTrashVerification: {
        if counter.next() == 1 {
            let attribute = Data(repeating: 0, count: 72)
            precondition(attribute.withUnsafeBytes({ setxattr(target.path, "com.apple.macl", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }) == 0)
        }
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .succeeded)
    #expect(counter.count == 2)
    #expect(await service.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
}

@Test func nativeTrashObservationRetryDoesNotAcceptBodyChangeOrSubstitution() async throws {
    for substitution in [false, true] {
        let fixture = try RecoveryFixture(); defer { fixture.remove() }
        let source = try fixture.file("native-body-race")
        let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
        let held = fixture.destination.appendingPathComponent("held-native-original")
        let counter = NativeTrashObservationCounter()
        let legacy = LocalFileOperations(trash: { source in
            try FileManager().moveItem(at: source, to: target)
            return target
        })
        let hooks = RecoveryHooks(duringNativeTrashVerification: {
            if counter.next() == 1 {
                if substitution { try! FileManager().moveItem(at: target, to: held) }
                try! Data("modified during observation".utf8).write(to: target)
            }
        })
        let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy)
        let result = await service.perform(.trash(sources: [source]))
        #expect(result.result.disposition == .failed)
        let record = try #require(try await service.recoveryRecords().records.first)
        #expect(record.state == "needsReview")
        #expect(!record.canUndo)
        #expect(try String(contentsOf: target, encoding: .utf8) == "modified during observation")
        if substitution { #expect(try String(contentsOf: held, encoding: .utf8) == "original") }
    }
}

@Test func nativeTrashUnstableObservationStopsAfterThreeAttempts() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("native-bounded-retry")
    let target = fixture.destination.appendingPathComponent(source.lastPathComponent)
    let counter = NativeTrashObservationCounter()
    let legacy = LocalFileOperations(trash: { source in
        try FileManager().moveItem(at: source, to: target)
        return target
    })
    let hooks = RecoveryHooks(duringNativeTrashVerification: {
        let attribute = Data(repeating: UInt8(counter.next()), count: 72)
        precondition(attribute.withUnsafeBytes({ setxattr(target.path, "com.apple.macl", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }) == 0)
    })
    let service = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks, legacy: legacy)
    let result = await service.perform(.trash(sources: [source]))
    #expect(result.result.disposition == .failed)
    #expect(counter.count == 3)
    #expect(result.result.items.last?.status == .failed(.sourceChanged))
    #expect(FileManager().fileExists(atPath: target.path))
}

@Test func recoverableCreateAndUndoSyncSearchOnlyDirectoryWithoutListingAccess() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let searchOnly = fixture.destination
    #expect(chmod(searchOnly.path, 0o300) == 0)
    defer { _ = chmod(searchOnly.path, 0o700) }
    let anchor = try DirectoryAnchor(searchOnly)
    let listing = openat(anchor.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    if listing >= 0 { close(listing) }
    #expect(listing == -1)
    #expect(errno == EACCES)
    try syncDirectory(anchor)
    let service = fixture.service()
    let result = await service.perform(.createFolder(parent: searchOnly, name: "known-created-child"))
    #expect(result.result.disposition == .succeeded)
    #expect(await service.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
}

@Test(arguments: [false, true])
func explicitAllSkipCompletesWithoutMutationOrOperationJournal(_ removeReadAccessAfterPlanning: Bool) async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = try fixture.file("same", text: "incoming")
    let destination = try fixture.file("same", in: fixture.destination, text: "existing")
    let checkedPreflight = OSAllocatedUnfairLock(initialState: false)
    let service = fixture.service(.init(afterAdmission: { checkedPreflight.withLock { $0 = true } }))
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: true)
    if removeReadAccessAfterPlanning { try #require(chmod(source.path, 0o000) == 0) }
    defer { _ = chmod(source.path, 0o600) }
    let result = await service.perform(plan, resolutions: [try #require(plan.conflicts.first).id: .skip])
    #expect(checkedPreflight.withLock { $0 } == !removeReadAccessAfterPlanning)
    #expect(result.result.disposition == .succeeded)
    #expect(result.result.items.count == 1)
    #expect(result.result.items.first?.status == .skipped)
    #expect(result.result.items.first?.source == source)
    #expect(result.result.items.first?.destination == destination)
    #expect(result.recordID == nil)
    #expect(result.transferIsSettled)
    #expect((result.continuation == nil) == removeReadAccessAfterPlanning)
    #expect(!result.result.cancellationRequested)
    #expect(!FileManager().fileExists(atPath: fixture.journal.path))
    if removeReadAccessAfterPlanning {
        var facts = stat()
        #expect(lstat(source.path, &facts) == 0 && (facts.st_mode & 0o777) == 0)
        try #require(chmod(source.path, 0o600) == 0)
    }
    #expect(try String(contentsOf: source, encoding: .utf8) == "incoming")
    #expect(try String(contentsOf: destination, encoding: .utf8) == "existing")
    #expect(try await service.inspectExistingHistory().records.isEmpty)
    let replay = await service.perform(plan, resolutions: [try #require(plan.conflicts.first).id: .replace])
    #expect(replay.result.items.map(\.status) == [.failed(.invalidRequest), .notStarted])
    #expect(replay.transferIsSettled && replay.recordID == nil)
    #expect(!FileManager().fileExists(atPath: fixture.journal.path))
    #expect(try String(contentsOf: destination, encoding: .utf8) == "existing")
}

@Test func mixedMoveAndSkipReportsBothAndJournalsOnlyMovedObject() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let skipped = try fixture.file("same", text: "skipped source")
    let existing = try fixture.file("same", in: fixture.destination, text: "existing destination")
    let moved = try fixture.file("moving", text: "moving source")
    let service = fixture.service()
    let plan = try await service.prepareTransfer(sources: [skipped, moved], destinationDirectory: fixture.destination, move: true)
    let result = await service.perform(plan, resolutions: [try #require(plan.conflicts.first).id: .skip])
    #expect(result.result.disposition == .succeeded)
    #expect(result.result.items.count == 2)
    #expect(result.result.items.first(where: { $0.source == skipped })?.status == .skipped)
    #expect(result.result.items.first(where: { $0.source == moved })?.status == .succeeded)
    #expect(try String(contentsOf: skipped, encoding: .utf8) == "skipped source")
    #expect(try String(contentsOf: existing, encoding: .utf8) == "existing destination")
    #expect(!FileManager().fileExists(atPath: moved.path))
    #expect(try String(contentsOf: fixture.destination.appendingPathComponent("moving"), encoding: .utf8) == "moving source")
    let id = try #require(result.recordID)
    do {
        let journal = try OperationJournal(fixture.journal)
        let record = try #require(try journal.inspect().records.first(where: { $0.id == id }))
        #expect(record.state == "committed")
        #expect(record.steps.count == 1)
        #expect(record.steps.first?.source == moved)
        #expect(!record.locations.contains(skipped))
        #expect(!record.locations.contains(existing))
    }
    #expect(await service.undo(recordID: id).result.disposition == .succeeded)
    #expect(try String(contentsOf: moved, encoding: .utf8) == "moving source")
    #expect(try String(contentsOf: skipped, encoding: .utf8) == "skipped source")
    #expect(try String(contentsOf: existing, encoding: .utf8) == "existing destination")
}

@Test func skippingOuterFolderDoesNotInventNestedSkippedOutcomes() async throws {
    let fixture = try RecoveryFixture(); defer { fixture.remove() }
    let source = fixture.source.appendingPathComponent("folder")
    let destination = fixture.destination.appendingPathComponent("folder")
    for url in [source, destination] { try FileManager().createDirectory(at: url, withIntermediateDirectories: false) }
    _ = try fixture.file("same", in: source)
    _ = try fixture.file("same", in: destination)
    let service = fixture.service()
    let plan = try await service.prepareTransfer(sources: [source], destinationDirectory: fixture.destination, move: true)
    #expect(plan.conflicts.count == 2)
    let outer = try #require(plan.conflicts.first(where: { $0.source.path == source.path }))
    let result = await service.perform(plan, resolutions: [outer.id: .skip])
    #expect(result.result.items.count == 1)
    #expect(result.result.items.first?.source?.path == source.path)
    #expect(result.result.items.first?.status == .skipped)
    #expect(result.result.disposition == .succeeded)
    #expect(result.recordID == nil)
}
