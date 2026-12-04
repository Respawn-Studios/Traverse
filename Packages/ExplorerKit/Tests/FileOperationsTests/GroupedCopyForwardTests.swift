import Darwin
import Foundation
@_spi(ApplicationOwnership) @testable import FileOperations
import Testing

/// Independent forward qualification uses only newly generated files in this
/// marked root. Execution tests are added after the production seam is frozen.
private struct GroupedForwardFixture: Sendable {
    struct Input: Sendable {
        let url: URL
        let literalName: Data
        let body: Data
        let before: VerifiedTree
    }

    let root: URL
    let source: URL
    let destination: URL
    let ordinaryDestination: URL
    let journal: URL
    let ordinaryJournal: URL
    let privateState: URL?
    private let marker: Data

    init(privateStage: Bool = false) throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let base = package.appendingPathComponent(".build/test-fixtures", isDirectory: true)
        guard base.resolvingSymlinksInPath().path == base.path else { throw FileOperationFailure.invalidRequest }
        try FileManager().createDirectory(at: base, withIntermediateDirectories: true)
        root = base.appendingPathComponent("grouped-forward-" + UUID().uuidString, isDirectory: true)
        source = root.appendingPathComponent("source", isDirectory: true)
        destination = root.appendingPathComponent("destination", isDirectory: true)
        ordinaryDestination = root.appendingPathComponent("ordinary-destination", isDirectory: true)
        privateState = privateStage ? root.appendingPathComponent("state", isDirectory: true) : nil
        journal = (privateState ?? root).appendingPathComponent("journal", isDirectory: true)
        ordinaryJournal = root.appendingPathComponent("ordinary-journal", isDirectory: true)
        marker = Data(("MacExplorer grouped forward generated fixture v1:" + UUID().uuidString).utf8)
        try FileManager().createDirectory(at: root, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        try marker.write(to: root.appendingPathComponent(".fixture-owner"), options: .withoutOverwriting)
        try OperationJournal.writeExclusive(GroupedCopyQualification.marker,
            name: GroupedCopyQualification.markerName, anchor: DirectoryAnchor(root, resolve: false))
        for directory in [source, destination, ordinaryDestination] + (privateState.map { [$0] } ?? []) {
            try FileManager().createDirectory(at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
    }

    func remove() {
        guard root.resolvingSymlinksInPath().path == root.path,
              (try? Data(contentsOf: root.appendingPathComponent(".fixture-owner"))) == marker else { return }
        try? FileManager().removeItem(at: root)
    }

    /// Use the literal native name, rather than a URL round trip, for creation.
    func file(_ name: String, ordinal: Int = 0, in parent: URL? = nil, contents: Data? = nil) throws -> Input {
        let parent = parent ?? source
        let anchor = try DirectoryAnchor(parent, resolve: false)
        let body = contents ?? Data(("generated grouped forward input \(ordinal)\n" + String(repeating: "q", count: ordinal % 31)).utf8)
        let fd = openat(anchor.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        try body.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let written = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                guard written > 0 else { throw posixFailure() }
                offset += written
            }
        }
        guard fchmod(fd, 0o640) == 0, fsync(fd) == 0 else { throw posixFailure() }
        let url = parent.appendingPathComponent(name)
        return Input(url: url, literalName: Data(name.utf8), body: body,
            before: try verifiedTree(parent: anchor.fd, name: name, cancellation: OperationCancellation()))
    }

    func files(_ count: Int) throws -> [Input] {
        try (0..<count).map { try file("member-\($0).txt", ordinal: $0) }
    }

    func literalFiles() throws -> [Input] {
        let names = ["extensionless", "UPPER.txt", ".hidden", " spaces ",
            "single-'quote.txt", "composed-\u{e9}.txt", "decomposed-e\u{301}.txt",
            String(repeating: "n", count: Int(MAXNAMLEN) - 4) + ".txt"]
        return try names.enumerated().map { try file($0.element, ordinal: $0.offset) }
    }

    func names(in directory: URL) throws -> Set<Data> {
        let anchor = try DirectoryAnchor(directory, resolve: false)
        let readable = openat(anchor.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard readable >= 0 else { throw posixFailure() }
        defer { close(readable) }
        return Set(try childNames(in: readable, cancellation: OperationCancellation(), limit: 4096)
            .map { Data($0.utf8) })
    }

    func assertSourcesPreserved(_ inputs: [Input]) throws {
        for input in inputs {
            let current = try verifiedTree(input.url, cancellation: OperationCancellation())
            #expect(input.before.matches(current))
            #expect(current.identity == input.before.identity)
            #expect(try Data(contentsOf: input.url) == input.body)
        }
    }

    /// Compare generated results independently from their journal flags. Strict
    /// fingerprints include metadata; identity separately proves a Copy object.
    enum NameSpelling { case nativeInput, foundationURL }
    func assertCopied(_ inputs: [Input], into parent: URL, spelling: NameSpelling = .nativeInput) throws {
        let nativeNames = try names(in: parent)
        for input in inputs {
            let target = parent.appendingPathComponent(String(decoding: input.literalName, as: UTF8.self))
            let expectedName = spelling == .nativeInput ? input.literalName : Data(target.lastPathComponent.utf8)
            #expect(nativeNames.contains(expectedName))
            #expect(try Data(contentsOf: target) == input.body)
            let copy = try verifiedTree(target, cancellation: OperationCancellation())
            #expect(copy.digest == input.before.digest)
            #expect(!copy.identity.sameObject(as: input.before.identity))
        }
        try assertSourcesPreserved(inputs)
    }

    func assertOrdinaryEquivalent(_ inputs: [Input]) throws {
        try assertCopied(inputs, into: destination)
        // Ordinary Copy already publishes Foundation's decomposed URL spelling.
        // Grouped Copy must retain the native input bytes, rather than repeat
        // that inherited difference. Both paths still match body and metadata.
        try assertCopied(inputs, into: ordinaryDestination, spelling: .foundationURL)
        for input in inputs {
            let name = String(decoding: input.literalName, as: UTF8.self)
            let grouped = try verifiedTree(destination.appendingPathComponent(name), cancellation: OperationCancellation())
            let ordinary = try verifiedTree(ordinaryDestination.appendingPathComponent(name), cancellation: OperationCancellation())
            #expect(grouped.digest == ordinary.digest)
        }
    }

    func service(grouped: Bool = true, groupSize: Int = 16, hooks: RecoveryHooks = RecoveryHooks()) throws -> RecoverableFileOperations {
        var configured = hooks
        if grouped { configured.groupedCopy.qualification = try GroupedCopyQualification(root: root, groupSize: groupSize) }
        return RecoverableFileOperations(journalDirectory: grouped ? journal : ordinaryJournal, hooks: configured,
            protecting: privateState.map { [$0] } ?? [], prefersPrivateTransferStorage: privateState != nil)
    }

    func record(_ id: UUID) throws -> GroupedCopyRecord {
        let store = try OperationJournal(journal)
        guard case .groupedCopyV1(let record)? = try store.inspectCatalogRecord(id) else {
            throw FileOperationFailure.recoveryUncertain
        }
        return record
    }
}

private final class CopyStageProgressReceipt: @unchecked Sendable {
    private let condition = NSCondition()
    private var progress: [OperationProgress] = []

    func observe(_ update: OperationProgress) {
        condition.withLock { progress.append(update); condition.broadcast() }
    }

    var values: [OperationProgress] { condition.withLock { progress } }

    // The worker holds an existing staging checkpoint until the real progress
    // delivery queue reports that leg. No sleep depends on file or Mac speed.
    func wait(for phase: OperationProgressPhase, after sequence: UInt64 = 0) throws -> OperationProgress {
        let deadline = Date().addingTimeInterval(3)
        condition.lock()
        defer { condition.unlock() }
        while true {
            if let sample = progress.last(where: { $0.phase == phase && $0.sequence > sequence }) { return sample }
            guard condition.wait(until: deadline) else { throw FileOperationFailure.unavailable }
        }
    }
}

private enum StagedCopyProgressCase: CaseIterable, Sendable {
    case directory, privateRegular, grouped, privateGrouped
}

@Test(arguments: StagedCopyProgressCase.allCases)
private func copyProgressMeasuresSyncAndStageVerificationSeparately(_ workload: StagedCopyProgressCase) async throws {
    let groupsFiles = workload == .grouped || workload == .privateGrouped
    let fixture = try GroupedForwardFixture(privateStage: workload == .privateRegular || workload == .privateGrouped)
    defer { fixture.remove() }
    let input: URL
    let leaves: [GroupedForwardFixture.Input]
    if workload == .directory {
        input = fixture.source.appendingPathComponent("tree", isDirectory: true)
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false)
        leaves = try [fixture.file("one", in: input), fixture.file("two", ordinal: 1, in: input)]
    } else {
        let file = try fixture.file("one")
        input = file.url
        leaves = [file]
    }
    let nodes = leaves.count + (workload == .directory ? 1 : 0)
    let logicalBytes = leaves.reduce(Int64(0)) { $0 + Int64($1.body.count) }
    let output = fixture.destination.appendingPathComponent(input.lastPathComponent, isDirectory: workload == .directory)
    let receipt = CopyStageProgressReceipt()
    let requirePostSyncVerification: @Sendable () throws -> Void = {
        let sync = try receipt.wait(for: .syncing)
        let verify = try receipt.wait(for: .verifying, after: sync.sequence)
        try #require(sync.itemsTotal == nodes && sync.bytesTotal == nil)
        try #require(verify.itemsTotal == nodes && verify.bytesTotal == logicalBytes
            && verify.itemIndex == 1 && verify.itemCount == 1)
        try #require(verify.source?.path == input.path && verify.destination?.path == output.path)
    }
    var hooks = RecoveryHooks(beforeStagingProof: { _ in _ = try receipt.wait(for: .syncing) })
    if groupsFiles {
        hooks.groupedCopy.checkpoint = { point, _ in
            if point.stage == .memberStaged { try requirePostSyncVerification() }
        }
    } else {
        hooks.afterStagingProof = requirePostSyncVerification
    }
    let engine: RecoverableFileOperations
    if workload == .privateRegular, let privateState = fixture.privateState {
        engine = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks,
            protecting: [privateState], prefersPrivateTransferStorage: true)
    } else {
        engine = try fixture.service(grouped: groupsFiles, hooks: hooks)
    }
    let result = await engine.perform(.copy(sources: [input], destinationDirectory: fixture.destination), progress: receipt.observe)
    try #require(result.result.disposition == .succeeded)
    #expect(receipt.values.last?.isTerminal == true)
    for value in receipt.values {
        if let items = value.itemsTotal, let complete = value.itemsCompleted {
            #expect(complete <= items, "Item counter overflow in \(value.phase.rawValue)")
        }
        if let bytes = value.bytesTotal, let complete = value.bytesCompleted {
            #expect(complete <= bytes, "Byte counter overflow in \(value.phase.rawValue)")
        }
    }
    try fixture.assertCopied(leaves, into: workload == .directory ? output : fixture.destination,
        spelling: groupsFiles ? .nativeInput : .foundationURL)
}

@Test(arguments: [false, true])
func groupedCopyApplicationStageUsesExactPrivateRootForColdUndo(replaceRoot: Bool) async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let state = try #require(fixture.privateState)
    let inputs = try fixture.files(5)
    let engine = try fixture.service(groupSize: 2)
    let boundary = LocalFileUndoBoundary(engine: engine)
    let result = await engine.perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let record = try fixture.record(id)
    let stage = try #require(record.head.privateStage)
    #expect(result.result.disposition == .succeeded && record.head.protocolVersion == 3 && stage.location == .application)
    #expect(stage.url == PrivateTransferStorage.url(for: fixture.journal))
    #expect(record.groups.count == 3 && record.groups.allSatisfy { $0.areaURL.deletingLastPathComponent() == stage.url })
    #expect(try fixture.names(in: fixture.destination) == Set(inputs.map(\.literalName)))
    try fixture.assertCopied(inputs, into: fixture.destination)

    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [state],
        prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
    let observed = try await cold.inspectExistingHistory()
    let candidate = try #require(observed.records.first { $0.id == id })
    #expect(candidate.canUndo && boundary.permits(candidate, using: engine) && !boundary.permits(candidate, using: cold))
    let withheld = await cold.undoApplicationGroupedCopy(recordID: id, chosenCloudRoots: [fixture.destination])
    #expect(withheld.result.disposition == .failed)
    #expect(withheld.result.items.contains { $0.status == .failed(.cloudOperationUnsupported) })
    try fixture.assertCopied(inputs, into: fixture.destination)
    if replaceRoot {
        let preserved = state.appendingPathComponent("held-root", isDirectory: true)
        let rejected = state.appendingPathComponent("rejected-root", isDirectory: true)
        let marker = ".traverse-operation-payloads-owner"
        try FileManager().moveItem(at: stage.url, to: preserved)
        try FileManager().createDirectory(at: stage.url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try FileManager().copyItem(at: preserved.appendingPathComponent(marker), to: stage.url.appendingPathComponent(marker))
        #expect(await cold.undoApplicationGroupedCopy(recordID: id, chosenCloudRoots: []).result.disposition == .failed)
        try fixture.assertCopied(inputs, into: fixture.destination)
        #expect(try fixture.names(in: stage.url) == [Data(marker.utf8)])
        try FileManager().moveItem(at: stage.url, to: rejected)
        try FileManager().moveItem(at: preserved, to: stage.url)
    }
    #expect(await cold.undoApplicationGroupedCopy(recordID: id, chosenCloudRoots: []).result.disposition == .succeeded)
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    try fixture.assertSourcesPreserved(inputs)
    #expect(try fixture.record(id).head.state == .undone)
}

@Test func groupedPrivateCopyRefusesSourceChangedAfterItsStagingReceipt() async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let inputs = try fixture.files(4)
    let source = try #require(inputs.first)
    let changed = Data(repeating: 0x52, count: source.body.count)
    var hooks = RecoveryHooks()
    hooks.copyFaults.afterSecurityReceipt = { original, _ in
        guard try EntrySnapshot(fd: original) == source.before.identity else { return }
        let fd = open(source.url.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        var facts = stat()
        guard fstat(fd, &facts) == 0, EntrySnapshot(facts) == source.before.identity else {
            throw FileOperationFailure.sourceChanged
        }
        guard changed.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) == changed.count else { throw posixFailure() }
        let times = [facts.st_atimespec, facts.st_mtimespec]
        guard futimens(fd, times) == 0 else { throw posixFailure() }
    }
    let result = await (try fixture.service(groupSize: 2, hooks: hooks)).perform(
        .copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    #expect(result.result.items.contains { $0.status == .failed(.sourceChanged) })
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    #expect(try Data(contentsOf: source.url) == changed)
    for untouched in inputs.dropFirst() { #expect(try Data(contentsOf: untouched.url) == untouched.body) }
}

@Test func groupedPrivateCopyDoesNotSealAnIdenticalReplacementAfterSync() async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let inputs = try fixture.files(4)
    let original = try #require(inputs.first)
    let parked = fixture.root.appendingPathComponent("held-synced-payload")
    let custody = PrivateTransferStorage.url(for: fixture.journal)
    let hooks = RecoveryHooks(beforeStagingProof: { id in
        guard !FileManager.default.fileExists(atPath: parked.path) else { return }
        let payload = custody.appendingPathComponent(".mac-explorer-group-" + id.uuidString + "-0", isDirectory: true)
            .appendingPathComponent("member-0", isDirectory: true).appendingPathComponent("payload")
        let bytes = try Data(contentsOf: payload)
        try #require(bytes == original.body)
        try FileManager.default.moveItem(at: payload, to: parked)
        try bytes.write(to: payload, options: .withoutOverwriting)
    })
    let result = await (try fixture.service(groupSize: 2, hooks: hooks)).perform(
        .copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let record = try fixture.record(id)
    #expect(result.result.items.contains { $0.status == .failed(.sourceChanged) })
    #expect(record.members.first?.progress.seal == nil)
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    #expect(try Data(contentsOf: parked) == original.body)
    try fixture.assertSourcesPreserved(inputs)
}

@Test(arguments: [false, true])
func groupedPrivateLargeCopyVerifiesStageBytesBeforePublishing(editedStage: Bool) async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let state = try #require(fixture.privateState)
    let large = try fixture.file("Large.bin", contents: Data(repeating: 0x41, count: 8 << 20))
    let inputs = try [large] + fixture.files(3)
    var hooks = RecoveryHooks()
    if editedStage {
        hooks.beforeExclusiveRename = { payload, destination in
            guard destination.lastPathComponent == large.url.lastPathComponent else { return }
            let file = open(payload.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            guard file >= 0 else { throw posixFailure() }
            defer { close(file) }
            var original = stat(), changedByte: UInt8 = 0x42
            guard fstat(file, &original) == 0, pwrite(file, &changedByte, 1, 0) == 1,
                  futimens(file, [original.st_atimespec, original.st_mtimespec]) == 0 else { throw posixFailure() }
        }
    }
    let engine = try fixture.service(groupSize: 2, hooks: hooks)
    let result = await engine.perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let record = try fixture.record(id)
    if editedStage {
        #expect(result.result.items.contains { $0.status == .failed(.sourceChanged) })
        #expect(!result.transferIsSettled && record.head.state == .needsReview)
        let area = try #require(record.members.first?.progress.declaration?.areaURL)
        #expect(try Data(contentsOf: area.appendingPathComponent("payload")).first == 0x42)
    } else {
        #expect(result.result.disposition == .succeeded && result.transferIsSettled)
        try fixture.assertCopied(inputs, into: fixture.destination)
        let cold = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [state],
            prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
        #expect(await cold.undoApplicationGroupedCopy(recordID: id, chosenCloudRoots: []).result.disposition == .succeeded)
    }
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    try fixture.assertSourcesPreserved(inputs)
}

@Test func ordinaryGroupedCopyRefusesCorruptStageAfterItsCheckedSourceRead() async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let state = try #require(fixture.privateState)
    let inputs = try fixture.files(4)
    let original = try #require(inputs.first)
    let seed = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [state],
        prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
    let seeded = await seed.perform(.copy(sources: [original.url], destinationDirectory: fixture.ordinaryDestination))
    try #require(seeded.result.disposition == .succeeded)

    var hooks = RecoveryHooks()
    hooks.copyFaults.afterNativeCopy = { source, stage in
        guard try EntrySnapshot(fd: source) == original.before.identity else { return }
        var facts = stat()
        guard fstat(stage, &facts) == 0 else { throw posixFailure() }
        var byte: UInt8 = 0x21
        guard pwrite(stage, &byte, 1, 0) == 1,
              futimens(stage, [facts.st_atimespec, facts.st_mtimespec]) == 0 else { throw posixFailure() }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.journal, hooks: hooks,
        protecting: [state], prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
    let plan = try await engine.prepareTransfer(sources: inputs.map(\.url), destinationDirectory: fixture.destination, move: false)
    try #require(plan.groupedCopy?.qualification.application != nil)
    let copied = await engine.perform(plan)
    let record = try fixture.record(try #require(copied.recordID))
    #expect(copied.result.items[0].status == .failed(.copyContentMismatch) && record.members[0].progress.seal == nil)
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    try fixture.assertSourcesPreserved(inputs)
}

@Test(arguments: [FileOperationFailure.outOfSpace, .quotaExceeded], [false, true])
func groupedPrivateCopySettlesOnlyAnAbsentAreaAfterCreateRefusal(_ failure: FileOperationFailure, poisoned: Bool) async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let inputs = try fixture.files(5)
    let sentinel = Data("Generated object in the refused slot".utf8)
    var hooks = RecoveryHooks()
    hooks.groupedCopy.beforeMemberAreaCreation = { url in
        guard url.lastPathComponent == "member-2" else { return }
        if poisoned { try sentinel.write(to: url, options: .withoutOverwriting) }
        throw failure
    }
    let copied = await (try fixture.service(groupSize: 2, hooks: hooks)).perform(
        .copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    let id = try #require(copied.recordID)
    let record = try fixture.record(id)
    #expect(copied.result.items[2].status == .failed(failure))
    #expect(try fixture.names(in: fixture.destination) == Set(inputs.prefix(2).map(\.literalName)))
    try fixture.assertCopied(Array(inputs.prefix(2)), into: fixture.destination)
    try fixture.assertSourcesPreserved(inputs)
    if poisoned {
        #expect(!copied.transferIsSettled && record.head.state == .needsReview)
        let location = try #require(record.members[2].progress.declaration?.areaURL)
        #expect(try Data(contentsOf: location) == sentinel)
    } else {
        #expect(copied.transferIsSettled && record.head.state == .stoppedSettled)
        #expect(copied.continuation?.remainingSources == inputs.dropFirst(2).map(\.url))
        #expect(record.members[2].progress.phase == "neverStaged")
    }
}

private enum RefusedGroupedPayload: CaseIterable, Sendable {
    case emptyPrivateStage, unexpectedPayload, occupiedDestination, destinationStage
}

private enum GroupedPublicationConflict: CaseIterable, Sendable {
    case isolated, changedEarlierCopy, changedLaterStage, adjacentStage
}

private enum PrivateGroupNamespaceChange: String, CaseIterable, Sendable {
    case foreignName, regularInMemberSlot, linkInMemberSlot, relabeledActiveMember, relabeledGroup
}

@Test(arguments: PrivateGroupNamespaceChange.allCases)
private func privateGroupedCopyRefusesChangedStageNamespace(_ change: PrivateGroupNamespaceChange) async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let inputs = try fixture.files(4)
    let outsider = Data("unrelated generated bytes".utf8)
    var hooks = RecoveryHooks()
    hooks.groupedCopy.beforeMemberAreaCreation = { area in
        guard area.lastPathComponent == "member-0" else { return }
        let group = area.deletingLastPathComponent()
        switch change {
        case .foreignName: try outsider.write(to: group.appendingPathComponent("outside"), options: .withoutOverwriting)
        case .regularInMemberSlot: try outsider.write(to: group.appendingPathComponent("member-1"), options: .withoutOverwriting)
        case .linkInMemberSlot:
            try FileManager().createSymbolicLink(at: group.appendingPathComponent("member-1"), withDestinationURL: fixture.source)
        case .relabeledActiveMember, .relabeledGroup: break
        }
    }
    hooks.beforeExclusiveRename = { payload, _ in
        let area = payload.deletingLastPathComponent()
        guard area.lastPathComponent == "member-0" else { return }
        let relabeled: URL
        switch change {
        case .relabeledActiveMember: relabeled = area
        case .relabeledGroup: relabeled = area.deletingLastPathComponent()
        default: return
        }
        let owner = relabeled.deletingLastPathComponent()
        let intermediate = owner.appendingPathComponent("generated-rename-intermediate", isDirectory: true)
        try FileManager().moveItem(at: relabeled, to: intermediate)
        let alternative = owner.appendingPathComponent(relabeled.lastPathComponent.uppercased(), isDirectory: true)
        try FileManager().moveItem(at: intermediate, to: alternative)
    }
    let engine = try fixture.service(groupSize: 3, hooks: hooks)
    let result = await engine.perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    let record = try fixture.record(try #require(result.recordID))
    #expect(!result.transferIsSettled && result.continuation == nil)
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    try fixture.assertSourcesPreserved(inputs)
    let group = try #require(record.groups.first?.areaURL)
    switch change {
    case .foreignName: #expect(try Data(contentsOf: group.appendingPathComponent("outside")) == outsider)
    case .regularInMemberSlot: #expect(try Data(contentsOf: group.appendingPathComponent("member-1")) == outsider)
    case .linkInMemberSlot:
        #expect(try FileManager().destinationOfSymbolicLink(atPath: group.appendingPathComponent("member-1").path) == fixture.source.path)
    case .relabeledActiveMember:
        #expect(try fixture.names(in: group).contains(Data("MEMBER-0".utf8)))
        #expect(try Data(contentsOf: group.appendingPathComponent("MEMBER-0/payload")) == inputs[0].body)
    case .relabeledGroup:
        let parent = group.deletingLastPathComponent()
        #expect(try fixture.names(in: parent).contains(Data(group.lastPathComponent.uppercased().utf8)))
    }
}

@Test(arguments: GroupedPublicationConflict.allCases)
private func groupedCopySettlesOnlyACheckedPrivatePublicationConflict(_ scenario: GroupedPublicationConflict) async throws {
    let fixture = try GroupedForwardFixture(privateStage: scenario != .adjacentStage)
    defer { fixture.remove() }
    let inputs = try fixture.files(5)
    let earlier = fixture.destination.appendingPathComponent(inputs[0].url.lastPathComponent)
    let occupied = fixture.destination.appendingPathComponent(inputs[1].url.lastPathComponent)
    let unrelated = Data("Independent file created after planning".utf8)
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { payload, destination in
        guard destination == occupied else { return }
        try unrelated.write(to: occupied, options: .withoutOverwriting)
        if scenario == .changedEarlierCopy { try unrelated.write(to: earlier) }
        if scenario == .changedLaterStage {
            let later = payload.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("member-2/payload")
            try unrelated.write(to: later)
        }
    }
    let engine = try fixture.service(groupSize: 3, hooks: hooks)
    let result = await engine.perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let record = try fixture.record(id)
    #expect(result.result.items.map(\.status) == [.succeeded, .failed(.conflict), .notStarted, .notStarted, .notStarted])
    #expect(try Data(contentsOf: occupied) == unrelated)
    let stage = try #require(record.members[1].progress.declaration?.areaURL).appendingPathComponent("payload")
    #expect(try Data(contentsOf: stage) == inputs[1].body)
    try fixture.assertSourcesPreserved(inputs)
    if scenario == .isolated {
        #expect(result.transferIsSettled && record.head.state == .stoppedSettled)
        #expect(result.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
        let continuation = try #require(result.continuation)
        #expect(continuation.remainingSources == inputs.dropFirst().map(\.url))
        await #expect(throws: FileOperationFailure.conflict) { try await engine.prepareContinuation(continuation) }
        let state = try #require(fixture.privateState)
        let cold = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [state],
            prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
        let history = try await cold.inspectExistingHistory()
        #expect(history.unfinishedCount == 0)
        let summary = try #require(history.records.first { $0.id == id })
        #expect(summary.canUndoApplicationGroupedCopy)
        #expect(await cold.undoApplicationGroupedCopy(recordID: id, chosenCloudRoots: []).result.disposition == .succeeded)
        #expect(!cold.retireGroupedContinuation(continuation, afterUndoOf: id))
        #expect(!engine.retireGroupedContinuation(continuation, afterUndoOf: UUID()))
        #expect(continuation.isUnclaimed)
        #expect(engine.retireGroupedContinuation(continuation, afterUndoOf: id))
        #expect(!continuation.isUnclaimed && !engine.retireGroupedContinuation(continuation, afterUndoOf: id))
        await #expect(throws: FileOperationFailure.invalidRequest) { try await engine.prepareContinuation(continuation) }
        #expect(try fixture.names(in: fixture.destination) == [inputs[1].literalName])
        #expect(try Data(contentsOf: occupied) == unrelated)
    } else {
        #expect(!result.transferIsSettled && record.head.state == .needsReview && result.continuation == nil)
    }
}

@Test(arguments: RefusedGroupedPayload.allCases, [FileOperationFailure.outOfSpace, .quotaExceeded])
private func groupedCopySettlesCapacityOnlyAfterRetiringItsEmptyPrivateArea(_ scenario: RefusedGroupedPayload,
                                                                        _ failure: FileOperationFailure) async throws {
    let fixture = try GroupedForwardFixture(privateStage: scenario != .destinationStage)
    defer { fixture.remove() }
    let inputs = try fixture.files(5)
    let destination = fixture.destination.appendingPathComponent(inputs[2].url.lastPathComponent)
    let unrelated = Data("Generated file outside the copy's custody".utf8)
    var hooks = RecoveryHooks()
    hooks.groupedCopy.beforePayloadCreation = { payload in
        guard payload.deletingLastPathComponent().lastPathComponent == "member-2" else { return }
        if scenario == .unexpectedPayload { try unrelated.write(to: payload, options: .withoutOverwriting) }
        if scenario == .occupiedDestination { try unrelated.write(to: destination, options: .withoutOverwriting) }
        throw failure
    }
    let service = try fixture.service(groupSize: 2, hooks: hooks)
    let copied = await service.perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    let id = try #require(copied.recordID)
    let record = try fixture.record(id)
    let area = try #require(record.members[2].progress.declaration?.areaURL)
    #expect(copied.result.items.map(\.status) == [.succeeded, .succeeded, .failed(failure), .notStarted, .notStarted])
    try fixture.assertCopied(Array(inputs.prefix(2)), into: fixture.destination)
    try fixture.assertSourcesPreserved(inputs)
    if scenario == .emptyPrivateStage {
        #expect(copied.transferIsSettled && record.head.state == .stoppedSettled)
        #expect(copied.continuation?.remainingSources == inputs.dropFirst(2).map(\.url))
        #expect(record.members[2].progress.phase == "neverStaged")
        #expect(!FileManager().fileExists(atPath: area.path) && copied.result.items[2].recoveryURLs.isEmpty)
        let state = try #require(fixture.privateState)
        let cold = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [state],
            prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
        #expect(try await cold.inspectExistingHistory().unfinishedCount == 0)
    } else {
        #expect(!copied.transferIsSettled && record.head.state == .needsReview && copied.continuation == nil)
        #expect(FileManager().fileExists(atPath: area.path))
        if scenario == .unexpectedPayload { #expect(try Data(contentsOf: area.appendingPathComponent("payload")) == unrelated) }
        if scenario == .occupiedDestination { #expect(try Data(contentsOf: destination) == unrelated) }
    }
}

private enum InterruptedGroupedStage: CaseIterable, Sendable {
    case full, quota, cancelled, replacedPayload, extraPrivateFile, occupiedDestination, adjacentStage

    var canSettle: Bool { self == .full || self == .quota || self == .cancelled }
}

@Test(arguments: InterruptedGroupedStage.allCases)
private func groupedCopySettlesOnlyItsOwnIncompletePrivateStage(_ fault: InterruptedGroupedStage) async throws {
    let fixture = try GroupedForwardFixture(privateStage: fault != .adjacentStage)
    defer { fixture.remove() }
    let inputs = try fixture.files(5)
    let interrupted = inputs[2]
    let destination = fixture.destination.appendingPathComponent(interrupted.url.lastPathComponent)
    let unrelated = Data("Unrelated generated object".utf8)
    var hooks = RecoveryHooks()
    hooks.copyFaults.beforeNativeCopy = { source, stage in
        guard try EntrySnapshot(fd: source) == interrupted.before.identity else { return }
        let partial = Data("partial".utf8)
        guard partial.withUnsafeBytes({ Darwin.write(stage, $0.baseAddress, $0.count) }) == partial.count,
              let payload = entryURL(for: stage, matching: try EntrySnapshot(fd: stage)) else {
            throw FileOperationFailure.ioFailure
        }
        switch fault {
        case .replacedPayload:
            try FileManager().moveItem(at: payload, to: payload.deletingLastPathComponent().appendingPathComponent("held-payload"))
            try unrelated.write(to: payload, options: .withoutOverwriting)
        case .extraPrivateFile:
            try unrelated.write(to: payload.deletingLastPathComponent().appendingPathComponent("unrelated"), options: .withoutOverwriting)
        case .occupiedDestination:
            try unrelated.write(to: destination, options: .withoutOverwriting)
        default: break
        }
        if fault == .cancelled { throw CancellationError() }
        throw fault == .quota ? FileOperationFailure.quotaExceeded : .outOfSpace
    }
    let service = try fixture.service(groupSize: 2, hooks: hooks)
    let result = await service.perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    let id = try #require(result.recordID)
    let record = try fixture.record(id)
    let expected: FileOperationStatus = switch fault {
    case .cancelled: .cancelled
    case .quota: .failed(.quotaExceeded)
    default: .failed(.outOfSpace)
    }
    #expect(result.result.items.map(\.status) == [.succeeded, .succeeded, expected, .notStarted, .notStarted])
    #expect(result.transferIsSettled == fault.canSettle)
    #expect(record.head.state == (fault.canSettle ? .stoppedSettled : .needsReview))
    let area = try #require(record.members[2].progress.declaration?.areaURL)
    if fault.canSettle {
        #expect(result.result.items[2].recoveryURLs.isEmpty)
        #expect(record.members[2].progress.phase == "neverStaged")
        #expect(!FileManager().fileExists(atPath: area.path))
        #expect(try fixture.names(in: area.deletingLastPathComponent()) == [Data(GroupedCopyGroup.markerName.utf8)])
        let state = try #require(fixture.privateState)
        let cold = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [state],
            prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
        #expect(try await cold.inspectExistingHistory().unfinishedCount == 0)
        let review = try await cold.prepareGroupedRecovery(recordID: id)
        #expect(review.canUndo && review.availableActions.isEmpty)
        #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
        #expect(try fixture.names(in: fixture.destination).isEmpty)
    } else {
        #expect(record.members[2].progress.phase == "declared")
        #expect(!result.result.items[2].recoveryURLs.isEmpty)
        let payload = area.appendingPathComponent("payload")
        #expect(try Data(contentsOf: payload) == (fault == .replacedPayload ? unrelated : Data("partial".utf8)))
        if fault == .extraPrivateFile {
            #expect(try Data(contentsOf: area.appendingPathComponent("unrelated")) == unrelated)
        }
        if fault == .occupiedDestination { #expect(try Data(contentsOf: destination) == unrelated) }
        try fixture.assertCopied(Array(inputs.prefix(2)), into: fixture.destination)
    }
    try fixture.assertSourcesPreserved(inputs)
}

@Test(arguments: [false, true], [false, true])
func ordinaryPrivateTransferStartsGroupedReadyOnlyForNewOwnedJournal(preexistingJournal: Bool, directoryHint: Bool) async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let state = try #require(fixture.privateState)
    let inputs = try fixture.files(17)
    let journal = URL(fileURLWithPath: fixture.journal.path, isDirectory: directoryHint)
    let engine = RecoverableFileOperations(journalDirectory: journal, protecting: [state],
        prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
    if preexistingJournal {
        try FileManager().createDirectory(at: fixture.journal, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let existing = try DirectoryAnchor(fixture.journal, resolve: false)
        try OperationJournal.writeExclusive(Data(UUID().uuidString.utf8), name: OperationJournal.ownerMarker, anchor: existing)
    }
    let urls = inputs.map(\.url)
    let initial = try await engine.prepareTransfer(sources: urls, destinationDirectory: fixture.destination, move: false)
    #expect(initial.groupedCopy == nil)
    #expect(FileManager().fileExists(atPath: fixture.journal.path) == preexistingJournal)

    let ordinary = await engine.perform(.copy(sources: [urls[0]], destinationDirectory: fixture.ordinaryDestination))
    #expect(ordinary.result.disposition == .succeeded)
    let ordinaryID = try #require(ordinary.recordID)
    let history = try await engine.inspectExistingHistory()
    #expect(history.readiness == .available(catalogVersion: preexistingJournal ? 3 : 4))
    #expect(history.records.map(\.id) == [ordinaryID] && history.records.first?.kind != .groupedCopy)
    try fixture.assertCopied(Array(inputs.prefix(1)), into: fixture.ordinaryDestination)

    let next = try await engine.prepareTransfer(sources: urls, destinationDirectory: fixture.destination, move: false)
    if preexistingJournal {
        #expect(next.groupedCopy == nil)
    } else {
        #expect(next.executionDecision == .groupedCopy(maximumMembersPerGroup: 16))
        let copied = await engine.perform(next)
        #expect(copied.result.disposition == .succeeded)
        let record = try fixture.record(try #require(copied.recordID))
        #expect(record.head.privateStage?.location == .application)
        try fixture.assertCopied(inputs, into: fixture.destination)
    }
}

@Test(arguments: ["unchanged", "stage replaced", "catalog replaced"])
func normalPrivateCopyGroupsOnlyWithEstablishedCustody(change: String) async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let state = try #require(fixture.privateState)
    let inputs = try fixture.files(17)
    let urls = inputs.map(\.url)
    let engine = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [state],
        prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
    func prepare(_ count: Int = 17, move: Bool = false) async throws -> TransferPlan {
        try await engine.prepareTransfer(sources: Array(urls.prefix(count)), destinationDirectory: fixture.destination, move: move)
    }

    #expect(try await prepare().groupedCopy == nil)
    do {
        let legacy = try OperationJournal(fixture.journal)
        #expect(legacy.inspectionReadiness == .available(catalogVersion: 3))
    }
    #expect(await engine.perform(.copy(sources: [urls[0]], destinationDirectory: fixture.ordinaryDestination))
        .result.disposition == .succeeded)
    #expect(try await engine.inspectExistingHistory().readiness == .available(catalogVersion: 3))
    #expect(try await prepare().groupedCopy == nil)
    try OperationJournal(fixture.journal).upgradeForGroupedCopy()
    #expect(try await prepare(3).groupedCopy == nil)
    #expect(try await prepare(4).executionDecision == .groupedCopy(maximumMembersPerGroup: 16))
    #expect(try await prepare(move: true).groupedCopy == nil)
    let plan = try await prepare()
    #expect(plan.executionDecision == .groupedCopy(maximumMembersPerGroup: 16))
    if change == "stage replaced" {
        let stage = PrivateTransferStorage.url(for: fixture.journal)
        let savedStage = state.appendingPathComponent("saved-stage", isDirectory: true)
        try FileManager().moveItem(at: stage, to: savedStage)
        try FileManager().copyItem(at: savedStage, to: stage)
    } else if change == "catalog replaced" {
        let database = fixture.journal.appendingPathComponent(SQLiteJournalStore.name)
        let savedDatabase = state.appendingPathComponent("saved-catalog")
        try FileManager().moveItem(at: database, to: savedDatabase)
        try FileManager().copyItem(at: savedDatabase, to: database)
    }
    let result = await engine.perform(plan)
    if change == "unchanged" {
        #expect(result.result.disposition == .succeeded)
        let record = try fixture.record(try #require(result.recordID))
        #expect(record.head.privateStage?.location == .application)
        try fixture.assertCopied(inputs, into: fixture.destination)
    } else {
        #expect(result.result.disposition == .failed && result.recordID == nil && result.transferIsSettled)
        #expect(try fixture.names(in: fixture.destination).isEmpty)
    }
    try fixture.assertSourcesPreserved(inputs)
}

@Test func stoppedPrivateGroupContinuesOnlyItsRemainingFiles() async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let inputs = try fixture.files(5)
    var hooks = RecoveryHooks()
    hooks.groupedCopy.checkpoint = { event, cancellation in
        if event.stage == .groupOutcomesRecorded && event.groupOrdinal == 0 { cancellation.cancel() }
    }
    let engine = try fixture.service(groupSize: 2, hooks: hooks)
    let stopped = await engine.perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    #expect(stopped.result.cancellationRequested && stopped.transferIsSettled)
    #expect(try fixture.names(in: fixture.destination) == Set(inputs.prefix(2).map(\.literalName)))
    let token = try #require(stopped.continuation)
    let remaining = try await engine.prepareContinuation(token)
    #expect(remaining.sources == inputs.dropFirst(2).map(\.url))
    #expect(await engine.perform(remaining).result.disposition == .succeeded)
    try fixture.assertCopied(inputs, into: fixture.destination)
    try fixture.assertSourcesPreserved(inputs)
}

private enum PrivateContinuationBoundary: CaseIterable, Sendable {
    case beforeArea, beforeMember, afterStage

    func stops(at event: GroupedCopyCheckpoint) -> Bool {
        switch self {
        case .beforeArea: event.groupOrdinal == 1 && event.stage == .groupDeclared
        case .beforeMember: event.memberOrdinal == 2 && event.stage == .memberWillStage
        case .afterStage: event.memberOrdinal == 3 && event.stage == .memberWillStage
        }
    }
}

@Test(arguments: PrivateContinuationBoundary.allCases)
private func continuedPrivateCopyKeepsPriorColdUndoIsolated(_ boundary: PrivateContinuationBoundary) async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let inputs = try fixture.files(5)
    var hooks = RecoveryHooks()
    hooks.groupedCopy.checkpoint = { event, cancellation in
        if boundary.stops(at: event) { cancellation.cancel() }
    }
    let engine = try fixture.service(groupSize: 2, hooks: hooks)
    let stopped = await engine.perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    #expect(stopped.result.cancellationRequested && stopped.transferIsSettled)
    let id = try #require(stopped.recordID)
    let record = try fixture.record(id)
    #expect(record.head.state == .stoppedSettled)
    #expect(record.members[2].progress.phase == (boundary == .afterStage ? "sealed" : "neverStaged"))
    #expect(record.groups[1].creationClosure == (boundary == .beforeArea ? .neverCreated : nil))
    try fixture.assertCopied(Array(inputs.prefix(2)), into: fixture.destination)
    let token = try #require(stopped.continuation)
    let remaining = Array(inputs.dropFirst(2))
    let occupied = fixture.destination.appendingPathComponent(remaining[0].url.lastPathComponent)
    let unrelated = Data("an unrelated occupant".utf8)
    try unrelated.write(to: occupied, options: .withoutOverwriting)
    await #expect(throws: FileOperationFailure.conflict) { try await engine.prepareContinuation(token) }
    #expect(try Data(contentsOf: occupied) == unrelated)
    let state = try #require(fixture.privateState)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [state],
        prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
    #expect(try await cold.prepareGroupedRecovery(recordID: id).canUndo)
    try FileManager.default.removeItem(at: occupied)
    let resumed = try await engine.prepareContinuation(token)
    #expect(resumed.sources == remaining.map(\.url))
    #expect(await engine.perform(resumed).result.disposition == .succeeded)
    await #expect(throws: FileOperationFailure.invalidRequest) { try await engine.prepareContinuation(token) }
    try fixture.assertCopied(remaining, into: fixture.destination)
    #expect(try await cold.prepareGroupedRecovery(recordID: id).canUndo)
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    #expect(try fixture.names(in: fixture.destination) == Set(remaining.map(\.literalName)))
    try fixture.assertCopied(remaining, into: fixture.destination)
    try fixture.assertSourcesPreserved(inputs)
}

@Test func privateCopyContinuationRefusesAChangedRetainedStage() async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let inputs = try fixture.files(4)
    var hooks = RecoveryHooks()
    hooks.groupedCopy.checkpoint = { event, cancellation in
        if PrivateContinuationBoundary.afterStage.stops(at: event) { cancellation.cancel() }
    }
    let engine = try fixture.service(groupSize: 2, hooks: hooks)
    let stopped = await engine.perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    let record = try fixture.record(try #require(stopped.recordID))
    let token = try #require(stopped.continuation)
    let declaration = try #require(record.members[2].progress.declaration)
    let payload = declaration.areaURL.appendingPathComponent(String(decoding: declaration.payloadName, as: UTF8.self))
    let changed = Data("A changed staged file".utf8)
    try changed.write(to: payload, options: .atomic)
    await #expect(throws: FileOperationFailure.recoveryUncertain) { try await engine.prepareContinuation(token) }
    #expect(try Data(contentsOf: payload) == changed)
    try fixture.assertCopied(Array(inputs.prefix(2)), into: fixture.destination)
    #expect(try fixture.names(in: fixture.destination) == Set(inputs.prefix(2).map(\.literalName)))
    try fixture.assertSourcesPreserved(inputs)
}

/// Hook callbacks run off main and must expose causal ordering without sleeps.
private final class GroupedForwardProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [GroupedCopyCheckpoint] = []
    private var sawMain = false
    func record(_ event: GroupedCopyCheckpoint) {
        lock.withLock { events.append(event); sawMain = sawMain || Thread.isMainThread }
    }
    var snapshot: [GroupedCopyCheckpoint] { lock.withLock { events } }
    var ranOnMain: Bool { lock.withLock { sawMain } }
}

@Test(arguments: [TransferMetadataPolicy.strict, .destinationOwnership])
func groupedForwardLiteralFilesMatchOrdinaryCopy(policy: TransferMetadataPolicy) async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let inputs = try fixture.literalFiles()
    let sourceURLs = inputs.map(\.url)
    let grouped = try fixture.service()
    let plan = try await grouped.prepareTransfer(sources: sourceURLs, destinationDirectory: fixture.destination,
        move: false, metadataPolicy: policy)
    #expect(plan.groupedCopy != nil)
    #expect(plan.metadataPolicy == policy)
    let copied = await grouped.perform(plan)
    let ordinary = try await fixture.service(grouped: false).perform(.copy(sources: sourceURLs,
        destinationDirectory: fixture.ordinaryDestination), metadataPolicy: policy)
    #expect(copied.result.items.map(\.status) == ordinary.result.items.map(\.status))
    #expect(copied.result.disposition == .succeeded && ordinary.result.disposition == .succeeded)
    #expect(copied.result.items.allSatisfy { $0.status == .succeeded })
    let record = try fixture.record(try #require(copied.recordID))
    #expect(record.head.state == .completed)
    #expect(record.head.metadataPolicy == policy)
    #expect(record.members.map { $0.manifest.destination.nameBytes } == inputs.map(\.literalName))
    try fixture.assertOrdinaryEquivalent(inputs)
}

@Test(arguments: [1, 16, 17, 31, 33])
func groupedForwardExplicitTailsAndAcknowledgedCompletion(count: Int) async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let inputs = try fixture.files(count)
    let probe = GroupedForwardProbe()
    var hooks = RecoveryHooks()
    hooks.groupedCopy.checkpoint = { event, _ in probe.record(event) }
    let service = try fixture.service(hooks: hooks)
    let plan = try await service.prepareTransfer(sources: inputs.map(\.url), destinationDirectory: fixture.destination, move: false)
    #expect(plan.groupedCopy != nil)
    let result = await service.perform(plan)
    #expect(result.result.items.compactMap(\.source) == inputs.map(\.url))
    #expect(result.result.items.allSatisfy { $0.status == .succeeded })
    let id = try #require(result.recordID)
    let record = try fixture.record(id)
    #expect(record.head.state == .completed)
    #expect(record.members.count == count)
    #expect(record.groups.map(\.members) == stride(from: 0, to: count, by: 16).map { Array($0..<min($0 + 16, count)) })
    #expect(record.groups.allSatisfy { $0.phase == .settled })
    #expect(record.members.allSatisfy { $0.progress.phase == "published" })
    let events = probe.snapshot
    #expect(!probe.ranOnMain)
    #expect(events.allSatisfy { $0.jobID == plan.jobID && $0.recordID == id })
    #expect(events.filter { $0.stage == .memberPublished }.compactMap(\.memberOrdinal) == Array(0..<count))
    #expect(events.last?.stage == .terminalCommitted)
    for group in record.groups.dropFirst() {
        let predecessor = try #require(events.firstIndex { $0.stage == .groupOutcomesRecorded && $0.groupOrdinal == group.ordinal - 1 })
        let next = try #require(events.firstIndex { $0.stage == .groupWillDeclare && $0.groupOrdinal == group.ordinal })
        #expect(predecessor < next)
    }
    try fixture.assertCopied(inputs, into: fixture.destination)
}

private enum GroupedForwardUnsupported: String, CaseIterable, Sendable { case folder, symbolicLink, hardLink }

@Test(arguments: GroupedForwardUnsupported.allCases)
private func groupedForwardUnsupportedSeventeenthMemberSelectsWholeOrdinaryJob(kind: GroupedForwardUnsupported) async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let inputs = try fixture.files(16)
    let tail = fixture.source.appendingPathComponent("unsupported-tail")
    switch kind {
    case .folder:
        try FileManager().createDirectory(at: tail, withIntermediateDirectories: false)
        _ = try fixture.file("inside", in: tail)
    case .symbolicLink: try FileManager().createSymbolicLink(at: tail, withDestinationURL: inputs[0].url)
    case .hardLink:
        let original = try fixture.file("unselected-hardlink-original", ordinal: 99)
        try FileManager().linkItem(at: original.url, to: tail)
    }
    let tailBefore = try verifiedTree(tail, cancellation: OperationCancellation())
    let probe = GroupedForwardProbe()
    var hooks = RecoveryHooks(); hooks.groupedCopy.checkpoint = { event, _ in probe.record(event) }
    let service = try fixture.service(hooks: hooks)
    let plan = try await service.prepareTransfer(sources: inputs.map(\.url) + [tail], destinationDirectory: fixture.destination, move: false)
    #expect(plan.groupedCopy == nil)
    let result = await service.perform(plan)
    let ordinary = try await fixture.service(grouped: false).perform(.copy(sources: inputs.map(\.url) + [tail],
        destinationDirectory: fixture.ordinaryDestination))
    #expect(probe.snapshot.isEmpty)
    #expect(result.result.items.map(\.status) == ordinary.result.items.map(\.status))
    #expect(result.result.items.filter { $0.role == .transfer }.count == 17)
    if kind == .hardLink {
        // Existing ordinary Copy refuses an isolated selected hard link because
        // its nlink=2 structure cannot match a newly copied nlink=1 object.
        let expected: [FileOperationStatus] = Array(repeating: .succeeded, count: 16) + [.failed(.copyContentMismatch)]
        #expect(result.result.items.map(\.status) == expected)
        #expect(ordinary.result.items.map(\.status) == expected)
        #expect(result.result.disposition == .partial && ordinary.result.disposition == .partial)
        try fixture.assertCopied(inputs, into: fixture.destination)
        try fixture.assertCopied(inputs, into: fixture.ordinaryDestination)
        #expect(!FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("unsupported-tail").path))
        #expect(!FileManager().fileExists(atPath: fixture.ordinaryDestination.appendingPathComponent("unsupported-tail").path))
    } else {
        #expect(result.result.disposition == .succeeded && ordinary.result.disposition == .succeeded)
        #expect(result.result.items.allSatisfy { $0.status == .succeeded })
    }
    try fixture.assertSourcesPreserved(inputs)
    let tailAfter = try verifiedTree(tail, cancellation: OperationCancellation())
    #expect(tailBefore.matches(tailAfter) && tailBefore.identity == tailAfter.identity)
}

@Test func groupedForwardDuplicateWholeJobRefusesWithoutStaging() async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let input = try fixture.file("repeated")
    let service = try fixture.service()
    await #expect(throws: (any Error).self) {
        _ = try await service.prepareTransfer(sources: [input.url, input.url], destinationDirectory: fixture.destination, move: false)
    }
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    #expect(!FileManager().fileExists(atPath: fixture.journal.path))
    try fixture.assertSourcesPreserved([input])
}

@Test func groupedForwardInheritedControlCharacterPolicyRefusesWholeJob() async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let supported = try fixture.file("ordinary-input")
    let controlName = try fixture.file("line\nbreak.txt")
    let sourceNames = try fixture.names(in: fixture.source)
    for grouped in [true, false] {
        let service = try fixture.service(grouped: grouped)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            _ = try await service.prepareTransfer(sources: [supported.url, controlName.url],
                destinationDirectory: grouped ? fixture.destination : fixture.ordinaryDestination, move: false)
        }
    }
    #expect(try fixture.names(in: fixture.source) == sourceNames)
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    #expect(try fixture.names(in: fixture.ordinaryDestination).isEmpty)
    #expect(!FileManager().fileExists(atPath: fixture.journal.path))
    #expect(!FileManager().fileExists(atPath: fixture.ordinaryJournal.path))
    // Descriptor-based checks keep the intentionally unsupported name outside
    // path validation, while proving the original object/bytes remain intact.
    let anchor = try DirectoryAnchor(fixture.source, resolve: false)
    for input in [supported, controlName] {
        let name = String(decoding: input.literalName, as: UTF8.self)
        #expect(try EntrySnapshot(parent: anchor.fd, name: name) == input.before.identity)
        #expect(input.before.matches(try verifiedTree(parent: anchor.fd, name: name, cancellation: OperationCancellation())))
    }
}

@Test(arguments: [GroupedCopyCheckpointStage.groupWillDeclare, .groupDeclared, .groupCreated,
    .memberWillStage, .memberStaged, .groupSealed, .memberPublished, .memberSynced,
    .groupOutcomesRecorded, .terminalWillCommit])
func groupedForwardStopRetainsOnlyAcknowledgedSubset(stage: GroupedCopyCheckpointStage) async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let inputs = try fixture.files(17)
    let probe = GroupedForwardProbe()
    var hooks = RecoveryHooks()
    hooks.groupedCopy.checkpoint = { event, cancellation in
        probe.record(event)
        if event.stage == stage { cancellation.cancel() }
    }
    let service = try fixture.service(hooks: hooks)
    let plan = try await service.prepareTransfer(sources: inputs.map(\.url), destinationDirectory: fixture.destination, move: false)
    let result = await service.perform(plan)
    #expect(result.result.cancellationRequested)
    let record = try fixture.record(try #require(result.recordID))
    let publications = record.members.filter { $0.progress.phase == "published" }
    let visible = try fixture.names(in: fixture.destination)
    #expect(publications.allSatisfy { visible.contains($0.manifest.destination.nameBytes) })
    #expect(result.result.items.filter { $0.status == .succeeded }.count == publications.count)
    if stage == .memberPublished || stage == .memberSynced {
        #expect(publications.map(\.ordinal) == [0])
        #expect(probe.snapshot.contains { $0.stage == .memberSynced && $0.memberOrdinal == 0 })
        #expect(!probe.snapshot.contains { $0.stage == .memberPublished && $0.memberOrdinal == 1 })
    }
    if stage != .terminalWillCommit {
        #expect(!probe.snapshot.contains { $0.stage == .groupDeclared && $0.groupOrdinal == 1 })
    }
    #expect(![.completed, .undone].contains(record.head.state) || stage == .terminalWillCommit)
    try fixture.assertSourcesPreserved(inputs)
}

@Test func groupedForwardConflictAfterAdmissionDoesNotReplaceOrCreateJournal() async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let inputs = try fixture.files(17)
    let service = try fixture.service()
    let plan = try await service.prepareTransfer(sources: inputs.map(\.url), destinationDirectory: fixture.destination, move: false)
    let replacement = try fixture.file("member-16.txt", ordinal: 99, in: fixture.destination)
    let result = await service.perform(plan)
    #expect(result.result.disposition != .succeeded)
    #expect(result.recordID == nil)
    #expect(try fixture.names(in: fixture.destination) == [replacement.literalName])
    #expect(!FileManager().fileExists(atPath: fixture.journal.path))
    try fixture.assertSourcesPreserved(inputs + [replacement])
}

@Test func groupedForwardEqualBytesDifferentSourceObjectRefusesBeforeDeclaration() async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let input = try fixture.file("input")
    let service = try fixture.service()
    let plan = try await service.prepareTransfer(sources: [input.url], destinationDirectory: fixture.destination, move: false)
    let retained = fixture.source.appendingPathComponent("retained-original")
    try FileManager().moveItem(at: input.url, to: retained)
    try input.body.write(to: input.url, options: .withoutOverwriting)
    let replacement = try verifiedTree(input.url, cancellation: OperationCancellation())
    let result = await service.perform(plan)
    #expect(result.result.disposition != .succeeded)
    #expect(result.recordID == nil)
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    #expect(!FileManager().fileExists(atPath: fixture.journal.path))
    #expect(replacement.matches(try verifiedTree(input.url, cancellation: OperationCancellation())))
    #expect(try Data(contentsOf: retained) == input.body)
}

@Test func groupedForwardReplacedDestinationParentIsNotAdopted() async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let input = try fixture.file("input")
    let service = try fixture.service()
    let plan = try await service.prepareTransfer(sources: [input.url], destinationDirectory: fixture.destination, move: false)
    let retained = fixture.root.appendingPathComponent("retained-destination", isDirectory: true)
    try FileManager().moveItem(at: fixture.destination, to: retained)
    try FileManager().createDirectory(at: fixture.destination, withIntermediateDirectories: false)
    let replacement = try DirectoryAnchor(fixture.destination, resolve: false).identity
    let result = await service.perform(plan)
    #expect(result.result.disposition != .succeeded)
    #expect(result.recordID == nil)
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    #expect(try fixture.names(in: retained).isEmpty)
    #expect(try DirectoryAnchor(fixture.destination, resolve: false).identity.sameObject(as: replacement))
    try fixture.assertSourcesPreserved([input])
}

@Test func groupedForwardPublicSlotReplacementDuringDrainStaysProtected() async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let inputs = try fixture.files(17)
    let target = fixture.destination.appendingPathComponent("member-0.txt")
    let retained = fixture.root.appendingPathComponent("retained-published-object")
    var hooks = RecoveryHooks()
    hooks.groupedCopy.checkpoint = { event, _ in
        if event.stage == .memberPublished && event.memberOrdinal == 0 {
            try FileManager().moveItem(at: target, to: retained)
            try inputs[0].body.write(to: target, options: .withoutOverwriting)
        }
    }
    let result = try await fixture.service(hooks: hooks).perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    #expect(result.result.disposition != .succeeded)
    let record = try fixture.record(try #require(result.recordID))
    #expect(record.head.state == .needsReview)
    #expect(record.members.allSatisfy { $0.progress.phase != "published" })
    #expect(record.groups.count == 1)
    #expect(try Data(contentsOf: target) == inputs[0].body)
    #expect(try Data(contentsOf: retained) == inputs[0].body)
    #expect(!FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("member-1.txt").path))
    try fixture.assertSourcesPreserved(inputs)
}

private final class GroupedForwardFaultGate: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false
    private var manifestRecord: UUID?
    var recordID: UUID? { lock.withLock { manifestRecord } }
    func enable(recordID: UUID? = nil) {
        lock.withLock {
            enabled = true
            manifestRecord = recordID
        }
    }
    func disable() { lock.withLock { enabled = false } }
    func failIfEnabled() throws {
        if lock.withLock({ enabled }) { throw FileOperationFailure.ioFailure }
    }
}

@Test(arguments: [false, true])
func firstGroupedManifestFailureUsesOnlyThePinnedCatalogEvidence(lostAcknowledgement: Bool) async throws {
    let fixture = try GroupedForwardFixture(privateStage: true)
    defer { fixture.remove() }
    let inputs = try fixture.files(4)
    let gate = GroupedForwardFaultGate()
    var hooks = RecoveryHooks()
    hooks.groupedCopy.checkpoint = { event, _ in
        if event.stage == .manifestWillCommit { gate.enable(recordID: event.recordID) }
    }
    if lostAcknowledgement { hooks.journalHooks.afterCommitBeforeAcknowledgement = { try gate.failIfEnabled() } }
    else { hooks.journalHooks.beforeSaveCommit = { try gate.failIfEnabled() } }

    let engine = try fixture.service(hooks: hooks)
    let boundary = LocalFileUndoBoundary(engine: engine)
    let result = await engine.perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    let id = try #require(gate.recordID)
    gate.disable()
    #expect(result.result.disposition == .failed && result.continuation == nil)
    #expect(result.result.items.filter { $0.role == .transfer }.allSatisfy { $0.status == .notStarted })
    #expect(result.result.items.contains { $0.role == .job && $0.status == .failed(.ioFailure) && $0.recoveryURLs.isEmpty })
    #expect(result.transferIsSettled != lostAcknowledgement)
    #expect(result.initialJournalWriteRefused != lostAcknowledgement)
    #expect(result.recordID == (lostAcknowledgement ? id : nil))
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    try fixture.assertSourcesPreserved(inputs)

    let fresh = try await engine.inspectExistingHistory(limit: 1, page: .record(id))
    if lostAcknowledgement {
        let manifested = try #require(fresh.records.first)
        let record = try fixture.record(id)
        #expect(record.groups.isEmpty && record.members.allSatisfy { $0.progress.declaration == nil })
        #expect(manifested.id == id && manifested.state == "preparing" && !manifested.canUndo && !manifested.isSettledInHistory)
        #expect(boundary.permits(manifested, using: engine))
        #expect(!LocalFileUndoBoundary(engine: engine).permits(manifested, using: engine))
        let otherEngine = try fixture.service()
        #expect(!boundary.permits(manifested, using: otherEngine))

        let review = try await engine.prepareGroupedRecovery(recordID: id)
        #expect(review.availableActions == [.finishReview] && !review.canUndo)
        let completed = await engine.performGroupedRecovery(action: .finishReview, from: review)
        #expect(completed.result.disposition == .succeeded)
        let checked = try await engine.inspectExistingHistory(limit: 1, page: .record(id))
        let settled = try #require(checked.records.first)
        #expect(settled.id == id && settled.isSettledInHistory && !settled.canUndo && boundary.permits(settled, using: engine))
    } else {
        #expect(fresh.records.isEmpty)
        await #expect(throws: FileOperationFailure.notFound) {
            try await engine.prepareGroupedRecovery(recordID: id)
        }
    }
    #expect(try fixture.names(in: fixture.destination).isEmpty)
    try fixture.assertSourcesPreserved(inputs)
}

@Test(arguments: [false, true])
func groupedForwardOutcomeSaveFailureAndLostAcknowledgementAreReview(lostAcknowledgement: Bool) async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let inputs = try fixture.files(17)
    let gate = GroupedForwardFaultGate()
    var hooks = RecoveryHooks()
    hooks.groupedCopy.checkpoint = { event, _ in
        if event.stage == .groupWillRecordOutcomes { gate.enable() }
    }
    if lostAcknowledgement { hooks.journalHooks.afterCommitBeforeAcknowledgement = { try gate.failIfEnabled() } }
    else { hooks.journalHooks.beforeSaveCommit = { try gate.failIfEnabled() } }
    let result = try await fixture.service(hooks: hooks).perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    #expect(result.result.disposition != .succeeded)
    let record = try fixture.record(try #require(result.recordID))
    #expect(record.groups.count == 1)
    #expect(record.members[16].progress.phase == "notDeclared")
    #expect(record.head.state != .completed)
    #expect(record.members.filter { $0.progress.phase == "published" }.count == (lostAcknowledgement ? 16 : 0))
    try fixture.assertCopied(Array(inputs.prefix(16)), into: fixture.destination)
    try fixture.assertSourcesPreserved(inputs)
}

@Test func groupedForwardDirectorySyncFailureCannotSealOrPublish() async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let inputs = try fixture.files(17)
    var hooks = RecoveryHooks()
    hooks.beforeSync = { _ in throw FileOperationFailure.ioFailure }
    let result = try await fixture.service(hooks: hooks).perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    #expect(result.result.disposition != .succeeded)
    let record = try fixture.record(try #require(result.recordID))
    #expect(record.head.state == .needsReview)
    #expect(record.members.allSatisfy { $0.progress.phase != "published" })
    #expect(record.groups.count == 1)
    for input in inputs { #expect(!FileManager().fileExists(atPath: fixture.destination.appendingPathComponent(String(decoding: input.literalName, as: UTF8.self)).path)) }
    try fixture.assertSourcesPreserved(inputs)
}

@Test func groupedForwardSourceEditAfterSealCannotPublish() async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let inputs = try fixture.files(17)
    let edited = Data("generated deliberate source edit after sealing".utf8)
    var hooks = RecoveryHooks()
    hooks.groupedCopy.checkpoint = { event, _ in
        if event.stage == .groupSealed && event.groupOrdinal == 0 { try edited.write(to: inputs[0].url) }
    }
    let result = try await fixture.service(hooks: hooks).perform(.copy(sources: inputs.map(\.url), destinationDirectory: fixture.destination))
    #expect(result.result.disposition != .succeeded)
    let record = try fixture.record(try #require(result.recordID))
    #expect(record.head.state == .needsReview && record.groups.count == 1)
    #expect(record.members.allSatisfy { $0.progress.phase != "published" })
    #expect(try Data(contentsOf: inputs[0].url) == edited)
    #expect(!FileManager().fileExists(atPath: fixture.destination.appendingPathComponent("member-0.txt").path))
    try fixture.assertSourcesPreserved(Array(inputs.dropFirst()))
}

private func groupedForwardAttribute(_ url: URL, name: String) throws -> Data {
    let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw posixFailure() }; defer { close(fd) }
    let length = fgetxattr(fd, name, nil, 0, 0, 0)
    guard length >= 0, length <= 4096 else { throw FileOperationFailure.ioFailure }
    var data = Data(count: length)
    let received = data.withUnsafeMutableBytes { fgetxattr(fd, name, $0.baseAddress, length, 0, 0) }
    guard received == length else { throw FileOperationFailure.ioFailure }
    return data
}

@Test(arguments: [TransferMetadataPolicy.strict, .destinationOwnership])
func groupedForwardNativeSecurityAndCustomMetadataMatchOrdinarySemantics(policy: TransferMetadataPolicy) async throws {
    let fixture = try GroupedForwardFixture(); defer { fixture.remove() }
    let initial = try fixture.file("security-input")
    let customName = "com.macexplorer.grouped-generated-fixture"
    let custom = Data("generated retained custom attribute".utf8)
    let quarantine = Data("0083;67000000;MacExplorerGeneratedFixture;00000000-0000-0000-0000-000000000002".utf8)
    for (name, value) in [(customName, custom), (CopySecurity.quarantineName, quarantine)] {
        guard value.withUnsafeBytes({ setxattr(initial.url.path, name, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }) == 0 else { throw posixFailure() }
    }
    let input = GroupedForwardFixture.Input(url: initial.url, literalName: initial.literalName, body: initial.body,
        before: try verifiedTree(initial.url, cancellation: OperationCancellation()))
    let grouped = try await fixture.service().perform(.copy(sources: [input.url], destinationDirectory: fixture.destination), metadataPolicy: policy)
    let ordinary = try await fixture.service(grouped: false).perform(.copy(sources: [input.url], destinationDirectory: fixture.ordinaryDestination), metadataPolicy: policy)
    #expect(grouped.result.disposition == .succeeded && ordinary.result.disposition == .succeeded)
    let record = try fixture.record(try #require(grouped.recordID))
    let output = fixture.destination.appendingPathComponent("security-input")
    let reference = fixture.ordinaryDestination.appendingPathComponent("security-input")
    let groupedTree = try verifiedTree(output, cancellation: OperationCancellation())
    let ordinaryTree = try verifiedTree(reference, cancellation: OperationCancellation())
    #expect(record.members[0].progress.publication?.matches(groupedTree) == true)
    #expect(try groupedForwardAttribute(output, name: customName) == custom)
    #expect(try groupedForwardAttribute(reference, name: customName) == custom)
    #expect(!(try groupedForwardAttribute(output, name: CopySecurity.quarantineName)).isEmpty)
    #expect(!(try groupedForwardAttribute(reference, name: CopySecurity.quarantineName)).isEmpty)
    #expect(groupedTree.identity.mode == ordinaryTree.identity.mode)
    #expect(groupedTree.identity.modifiedSeconds == ordinaryTree.identity.modifiedSeconds)
    #expect(groupedTree.identity.modifiedNanos == ordinaryTree.identity.modifiedNanos)
    #expect(try Data(contentsOf: output) == input.body)
    #expect(try Data(contentsOf: reference) == input.body)
    try fixture.assertSourcesPreserved([input])
}
