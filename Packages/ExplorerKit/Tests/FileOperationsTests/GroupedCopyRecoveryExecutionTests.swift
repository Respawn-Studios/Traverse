import Darwin
import Dispatch
import Foundation
@_spi(ApplicationOwnership) @testable import FileOperations
import Synchronization
import Testing

private struct GroupedRecoveryFixture {
    let root: URL
    let sources: URL
    let destination: URL
    let journal: URL
    let privateState: URL?
    let inputs: [URL]
    let qualification: GroupedCopyQualification

    init(count: Int = 2, applicationStage: Bool = false) throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let base = package.appendingPathComponent(".build/test-fixtures", isDirectory: true)
        try FileManager().createDirectory(at: base, withIntermediateDirectories: true)
        root = base.appendingPathComponent("grouped-recovery-" + UUID().uuidString, isDirectory: true)
        try FileManager().createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let anchor = try DirectoryAnchor(root, resolve: false)
        try OperationJournal.writeExclusive(GroupedCopyQualification.marker, name: GroupedCopyQualification.markerName, anchor: anchor)
        qualification = try GroupedCopyQualification(root: root)
        sources = root.appendingPathComponent("sources", isDirectory: true)
        destination = root.appendingPathComponent("destination", isDirectory: true)
        privateState = applicationStage ? root.appendingPathComponent("state", isDirectory: true) : nil
        journal = (privateState ?? root).appendingPathComponent("journal", isDirectory: true)
        try FileManager().createDirectory(at: sources, withIntermediateDirectories: false)
        try FileManager().createDirectory(at: destination, withIntermediateDirectories: false)
        if let privateState {
            try FileManager().createDirectory(at: privateState, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
        }
        let sourceDirectory = sources
        inputs = (0..<count).map { sourceDirectory.appendingPathComponent("item-\($0).dat") }
        for (index, url) in inputs.enumerated() { try Data("Generated recovery payload \(index)".utf8).write(to: url) }
    }
    func remove() {
        guard root.resolvingSymlinksInPath().path == root.path,
              let anchor = try? DirectoryAnchor(root, resolve: false),
              anchor.identity.sameObject(as: qualification.identity),
              (try? OperationJournal.read(name: GroupedCopyQualification.markerName, anchor: anchor)) == GroupedCopyQualification.marker else { return }
        try? FileManager().removeItem(at: root)
    }
    func engine(automaticallyGroupingPrivateCopies: Bool = false,
                _ transform: (inout RecoveryHooks) -> Void = { _ in }) -> RecoverableFileOperations {
        var hooks = RecoveryHooks(); hooks.groupedCopy.qualification = qualification; transform(&hooks)
        return RecoverableFileOperations(journalDirectory: journal, hooks: hooks,
            protecting: privateState.map { [$0] } ?? [], prefersPrivateTransferStorage: privateState != nil,
            automaticallyGroupsPrivateCopies: automaticallyGroupingPrivateCopies)
    }
    func record(_ id: UUID) throws -> GroupedCopyRecord {
        let store = try OperationJournal(journal)
        guard case .groupedCopyV1(let record)? = try store.inspectCatalogRecord(id) else { throw FileOperationFailure.recoveryUncertain }
        return record
    }
    func seed(publication: Bool) async throws -> UUID {
        let engine = engine { hooks in
            hooks.groupedCopy.checkpoint = { point, _ in
                if publication ? point.stage == .memberPublished : point.stage == .groupSealed { throw FileOperationFailure.ioFailure }
            }
        }
        let result = await engine.perform(.copy(sources: inputs, destinationDirectory: destination))
        return try #require(result.recordID)
    }
    func completed() async throws -> UUID {
        let result = await engine().perform(.copy(sources: inputs, destinationDirectory: destination))
        #expect(result.result.disposition == .succeeded)
        return try #require(result.recordID)
    }
}

@Test func groupedRecoveryConfirmCopiesUsesExistingObjectWithoutOriginalSource() async throws {
    let fixture = try GroupedRecoveryFixture(count: 1); defer { fixture.remove() }
    let id = try await fixture.seed(publication: true)
    let publicURL = fixture.destination.appendingPathComponent(fixture.inputs[0].lastPathComponent)
    let before = try verifiedTree(publicURL, cancellation: OperationCancellation())
    try FileManager().removeItem(at: fixture.inputs[0])
    let engine = fixture.engine()
    let review = try await engine.prepareGroupedRecovery(recordID: id)
    #expect(review.availableActions == [.confirmCopies])
    let result = await engine.performGroupedRecovery(action: .confirmCopies, from: review)
    #expect(result.result.disposition == .succeeded)
    #expect(try fixture.record(id).head.state == .completed)
    #expect(before.matches(try verifiedTree(publicURL, cancellation: OperationCancellation())))
    let reused = await engine.performGroupedRecovery(action: .confirmCopies, from: review)
    #expect(reused.result.disposition == .failed)
}

@Test(arguments: [GroupedCopyRecoveryCheckpointStage.reviewIntentCommitted, .reviewWillSync, .reviewSynced, .reviewWillRecordOutcomes])
func groupedRecoveryInterruptedConfirmationNeedsFreshIntent(stage: GroupedCopyRecoveryCheckpointStage) async throws {
    let fixture = try GroupedRecoveryFixture(count: 1); defer { fixture.remove() }
    let id = try await fixture.seed(publication: true)
    let failing = fixture.engine { hooks in
        hooks.groupedRecovery.checkpoint = { point, _ in if point.stage == stage { throw FileOperationFailure.ioFailure } }
    }
    let review = try await failing.prepareGroupedRecovery(recordID: id)
    let result = await failing.performGroupedRecovery(action: .confirmCopies, from: review)
    #expect(result.result.disposition == .failed)
    let pending = try fixture.record(id)
    #expect(pending.head.state == .needsReview)
    #expect(pending.head.reviewIntent != nil)
    #expect(pending.members[0].progress.phase == "sealed")
    let fresh = fixture.engine()
    let renewed = try await fresh.prepareGroupedRecovery(recordID: id)
    #expect(renewed.availableActions == [.confirmCopies])
    let completed = await fresh.performGroupedRecovery(action: .confirmCopies, from: renewed)
    #expect(completed.result.disposition == .succeeded)
    #expect(try fixture.record(id).head.reviewIntent == nil)
}

@Test func groupedRecoveryStaleInventoryAndForeignEngineCannotUseReview() async throws {
    let fixture = try GroupedRecoveryFixture(count: 1); defer { fixture.remove() }
    let id = try await fixture.seed(publication: true)
    let engine = fixture.engine(), foreign = fixture.engine()
    let review = try await engine.prepareGroupedRecovery(recordID: id)
    let rejected = await foreign.performGroupedRecovery(action: .confirmCopies, from: review)
    #expect(rejected.result.disposition == .failed)
    try Data("Changed generated payload".utf8).write(to: fixture.destination.appendingPathComponent(fixture.inputs[0].lastPathComponent))
    let stale = await engine.performGroupedRecovery(action: .confirmCopies, from: review)
    #expect(stale.result.disposition == .failed)
    #expect(try fixture.record(id).members[0].progress.phase == "sealed")
}

@Test func groupedRecoveryFinishReviewRetainsUnpublishedCopies() async throws {
    let fixture = try GroupedRecoveryFixture(count: 2); defer { fixture.remove() }
    let id = try await fixture.seed(publication: false)
    let engine = fixture.engine()
    let review = try await engine.prepareGroupedRecovery(recordID: id)
    #expect(review.availableActions == [.finishReview])
    let before = try fixture.record(id)
    let result = await engine.performGroupedRecovery(action: .finishReview, from: review)
    #expect(result.result.disposition == .succeeded)
    #expect(try fixture.record(id).head.state == .stoppedSettled)
    for member in before.members {
        #expect(!FileManager().fileExists(atPath: member.manifest.destination.url.path))
        let declaration = try #require(member.progress.declaration)
        #expect(FileManager().fileExists(atPath: declaration.areaURL.appendingPathComponent("payload").path))
    }
}

@Test(arguments: [(2, false, 0), (17, true, 0), (65, true, 4)])
func groupedRecoveryUndoIgnoresLaterOriginalChangesAndPreservesObject(_ layout: (inputs: Int, privateStage: Bool, lanes: Int)) async throws {
    let fixture = try GroupedRecoveryFixture(count: layout.inputs, applicationStage: layout.privateStage)
    defer { fixture.remove() }
    let marked = try #require(fixture.inputs.last)
    let quarantine = Data("0083;67000000;MacExplorerGeneratedFixture;00000000-0000-0000-0000-000000000002".utf8)
    guard quarantine.withUnsafeBytes({
        setxattr(marked.path, CopySecurity.quarantineName, $0.baseAddress, quarantine.count, 0, XATTR_NOFOLLOW)
    }) == 0 else { throw posixFailure() }
    let id = try await fixture.completed()
    let before = try fixture.record(id)
    #expect(before.groups.count == (layout.inputs + 15) / 16)
    #expect((before.head.privateStage?.location == .application) == layout.privateStage)
    try Data("Original source edited later".utf8).write(to: fixture.inputs[0])
    try FileManager().removeItem(at: fixture.inputs[1])
    let updates = Mutex([OperationProgress]())
    let observed = Mutex(Set<Int>())
    let engine = fixture.engine { hooks in
        hooks.groupedRecovery.inventoryLanes = layout.lanes
        hooks.groupedRecovery.beforeInventoryLaneRead = { lane in _ = observed.withLock { $0.insert(lane) } }
    }
    let result = await engine.undo(recordID: id) { update in
        updates.withLock { $0.append(update) }
    }
    #expect(result.result.disposition == .succeeded)
    #expect(observed.withLock { $0 } == Set(0..<layout.lanes))
    let reported = updates.withLock { $0 }
    let checkingItems = reported.filter { $0.phase == .verifying && $0.itemIndex != nil }
    let positions = checkingItems.compactMap(\.itemIndex)
    // Verification may report more than once for an item or coalesce intermediate snapshots.
    #expect(!positions.isEmpty && positions == positions.sorted())
    #expect(checkingItems.allSatisfy { update in
        guard let index = update.itemIndex, (1...fixture.inputs.count).contains(index) else { return false }
        let member = before.members[fixture.inputs.count - index]
        return update.itemCount == fixture.inputs.count && update.source == member.manifest.destination.url
    })
    #expect(reported.allSatisfy { $0.destination == nil })
    #expect(reported.dropLast().allSatisfy { !$0.isTerminal && $0.fractionCompleted == nil })
    #expect(reported.last?.isTerminal == true && reported.last?.fractionCompleted == 1)
    let after = try fixture.record(id)
    #expect(after.head.state == .undone)
    for member in after.members {
        guard case .undone(let declaration, _, _, _, let restored) = member.progress else { Issue.record("Missing reverse outcome"); continue }
        #expect(before.members[member.ordinal].progress.publication?.matches(restored) == true)
        #expect(restored.matches(try verifiedTree(declaration.areaURL.appendingPathComponent("payload"), cancellation: OperationCancellation())))
        #expect(!FileManager().fileExists(atPath: member.manifest.destination.url.path))
    }
    #expect(try Data(contentsOf: fixture.inputs[0]) == Data("Original source edited later".utf8))
}

enum GroupedRecoveryUndoChange: CaseIterable, Sendable {
    case siblingBeforeRename, replacedPayloadAfterSync, replacedMemberAreaAfterSync, quarantineAfterSync
    case siblingAfterSync, groupMarkerAfterSync, syncFailure, beforeClose
}

@Test(arguments: GroupedRecoveryUndoChange.allCases)
func groupedRecoveryUndoRefusesLateChanges(_ change: GroupedRecoveryUndoChange) async throws {
    let crossGroup = [.siblingBeforeRename, .siblingAfterSync, .groupMarkerAfterSync].contains(change)
    let fixture = try GroupedRecoveryFixture(count: crossGroup ? 17 : 2, applicationStage: true)
    defer { fixture.remove() }
    let id = try await fixture.completed(), before = try fixture.record(id)
    let active = try #require(before.members.last)
    let sibling = before.members[0].manifest.destination.url
    let declaration = try #require(active.progress.declaration)
    let payload = declaration.areaURL.appendingPathComponent("payload")
    let body = try Data(contentsOf: active.manifest.destination.url)
    let displaced = fixture.root.appendingPathComponent("original-retained-object.dat")
    let displacedArea = fixture.root.appendingPathComponent("original-retained-area", isDirectory: true)
    let marker = before.groups[0].areaURL.appendingPathComponent(GroupedCopyGroup.markerName)
    let changed = Data("Modified generated Undo evidence".utf8)
    let engine = fixture.engine { hooks in
        if crossGroup { hooks.groupedRecovery.inventoryLanes = 2 }
        if change == .syncFailure { hooks.beforeSync = { _ in throw FileOperationFailure.ioFailure } }
        hooks.groupedRecovery.checkpoint = { point, _ in
            if point.stage == .reverseTerminalWillCommit && change == .beforeClose {
                try changed.write(to: payload)
            }
            guard point.memberOrdinal == active.ordinal else { return }
            switch (change, point.stage) {
            case (.siblingBeforeRename, .reverseWillRename), (.siblingAfterSync, .reverseWillRecordOutcome):
                try changed.write(to: sibling)
            case (.replacedPayloadAfterSync, .reverseWillRecordOutcome):
                try FileManager().moveItem(at: payload, to: displaced)
                try body.write(to: payload, options: .withoutOverwriting)
            case (.replacedMemberAreaAfterSync, .reverseWillRecordOutcome):
                try FileManager().moveItem(at: declaration.areaURL, to: displacedArea)
                try FileManager().createDirectory(at: declaration.areaURL, withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700])
                try FileManager().moveItem(at: displacedArea.appendingPathComponent("payload"), to: payload)
            case (.quarantineAfterSync, .reverseWillRecordOutcome):
                let mark = Data("0083;67000000;MacExplorerGeneratedFixture;00000000-0000-0000-0000-000000000009".utf8)
                guard mark.withUnsafeBytes({
                    setxattr(payload.path, CopySecurity.quarantineName, $0.baseAddress, mark.count, 0, XATTR_NOFOLLOW)
                }) == 0 else { throw posixFailure() }
            case (.groupMarkerAfterSync, .reverseWillRecordOutcome):
                try changed.write(to: marker)
            default: break
            }
        }
    }
    let result = await engine.undo(recordID: id)
    let cold = try fixture.record(id)
    let review = try await fixture.engine().prepareGroupedRecovery(recordID: id)
    #expect(result.result.disposition != .succeeded && cold.head.state == .needsReview && !review.canUndo)
    if change == .beforeClose {
        #expect(cold.members.allSatisfy { $0.progress.phase == "undone" })
        #expect(review.items[active.ordinal].state == .protected)
        #expect(result.result.items.contains { $0.role == .job && $0.status == .failed(.recoveryUncertain) })
        return
    }
    #expect(cold.members[active.ordinal].progress.phase == "reverseIntent")
    #expect(cold.members.dropLast().allSatisfy { $0.progress.phase == "published" })
    #expect(try Data(contentsOf: fixture.inputs[active.ordinal]) == body)
    let beforeMove = change == .siblingBeforeRename
    #expect(FileManager().fileExists(atPath: active.manifest.destination.url.path) == beforeMove)
    #expect(FileManager().fileExists(atPath: payload.path) != beforeMove)
    if crossGroup { #expect(review.items[0].state == .protected) }
    switch change {
    case .siblingBeforeRename:
        #expect(review.items[active.ordinal].state == .undoPending && !review.availableActions.contains(.confirmUndo))
    case .replacedPayloadAfterSync, .replacedMemberAreaAfterSync, .quarantineAfterSync:
        #expect(review.items[active.ordinal].state == .protected && !review.availableActions.contains(.confirmUndo))
    default:
        #expect(review.items[active.ordinal].state == .undoNeedsConfirmation && review.availableActions == [.confirmUndo])
    }
    if change == .replacedPayloadAfterSync {
        let original = try #require(active.progress.publication)
        #expect(original.matches(try verifiedTree(displaced, cancellation: OperationCancellation())))
        #expect(try Data(contentsOf: payload) == body)
    }
    if change == .replacedMemberAreaAfterSync {
        let original = try #require(active.progress.publication)
        let seal = try #require(active.progress.seal)
        #expect(original.matches(try verifiedTree(payload, cancellation: OperationCancellation())))
        #expect(seal.areaIdentity.sameObject(as: try DirectoryAnchor(displacedArea, resolve: false).identity))
    }
}

enum GroupedUndoReadStop: CaseIterable, Sendable { case initialInventory, initialRefusedReader, afterRename }

@Test(arguments: GroupedUndoReadStop.allCases, [2, 4, 6])
func groupedRecoveryStopDrainsInventoryReaders(_ stop: GroupedUndoReadStop, lanes: Int) async throws {
    let fixture = try GroupedRecoveryFixture(count: 16 * (lanes - 1) + 1, applicationStage: true)
    defer { fixture.remove() }
    let id = try await fixture.completed()
    let before = try fixture.record(id)
    try #require(before.groups.count == lanes)
    let expectedReversed = stop == .afterRename ? 1 : 0
    let (entered, reportEntry) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(2))
    let release = DispatchSemaphore(value: 0)
    let state = Mutex((mayHold: stop != .afterRename, held: false, released: false, writerRanAhead: false))
    let engine = fixture.engine(automaticallyGroupingPrivateCopies: true) { hooks in
        hooks.groupedRecovery.inventoryLanes = lanes
        hooks.groupedRecovery.beforeInventoryLaneRead = { lane in
            if lane == 0 && stop == .initialRefusedReader {
                reportEntry.yield()
                throw FileOperationFailure.destinationChanged
            }
            guard lane == lanes - 1, state.withLock({ value in
                guard value.mayHold, !value.held else { return false }
                value.held = true
                return true
            }) else { return }
            reportEntry.yield()
            guard release.wait(timeout: .now() + 15) == .success else { throw FileOperationFailure.unavailable }
        }
        hooks.groupedRecovery.checkpoint = { point, _ in
            state.withLock { value in
                if stop == .afterRename && point.stage == .reverseWillRecordOutcome { value.mayHold = true }
                if value.held && !value.released { value.writerRanAhead = true }
            }
        }
    }
    let worker = Task {
        defer { reportEntry.finish() }
        return await engine.undoApplicationGroupedCopy(recordID: id, chosenCloudRoots: [])
    }
    var events = entered.makeAsyncIterator()
    for _ in 0..<(stop == .initialRefusedReader ? 2 : 1) {
        guard await events.next() != nil else {
            release.signal()
            let result = await worker.value
            Issue.record("The grouped Undo never reached its expected inventory readers: \(result.result.items.map(\.status))")
            return
        }
    }
    worker.cancel()
    let publishedWhileHeld = before.members.filter { FileManager().fileExists(atPath: $0.manifest.destination.url.path) }.count
    state.withLock { $0.released = true }
    release.signal()
    let stopped = await worker.value
    #expect(publishedWhileHeld == before.members.count - expectedReversed)
    #expect(state.withLock { !$0.writerRanAhead })
    #expect(stopped.result.cancellationRequested)
    if stop == .initialRefusedReader {
        #expect(!stopped.transferIsSettled)
        #expect(stopped.result.items.contains { $0.status == .failed(.destinationChanged) })
    } else {
        #expect(stopped.transferIsSettled)
        #expect(stopped.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
    }
    let cold = try fixture.record(id)
    #expect(cold.head.state == (stop == .afterRename ? .stoppedSettled : .completed))
    #expect(cold.members.filter { $0.progress.phase == "undone" }.count == expectedReversed)
    if stop != .afterRename { #expect(cold.head.revision == before.head.revision) }
    let next = await fixture.engine(automaticallyGroupingPrivateCopies: true)
        .undoApplicationGroupedCopy(recordID: id, chosenCloudRoots: [])
    #expect(next.result.disposition == .succeeded)
    #expect(try fixture.record(id).head.state == .undone)
}

@Test func groupedRecoveryReaderBudgetMatchesJobSizeAndAvailableProcessors() {
    #expect(GroupedCopyFilesystemEvidence.privateInventoryLanes(groupCount: 7, availableProcessors: 12) == 0)
    #expect(GroupedCopyFilesystemEvidence.privateInventoryLanes(groupCount: 8, availableProcessors: 12) == 2)
    #expect(GroupedCopyFilesystemEvidence.privateInventoryLanes(groupCount: 15, availableProcessors: 12) == 2)
    #expect(GroupedCopyFilesystemEvidence.privateInventoryLanes(groupCount: 16, availableProcessors: 7) == 2)
    #expect(GroupedCopyFilesystemEvidence.privateInventoryLanes(groupCount: 16, availableProcessors: 8) == 4)
    #expect(GroupedCopyFilesystemEvidence.privateInventoryLanes(groupCount: 16, availableProcessors: 11) == 4)
    #expect(GroupedCopyFilesystemEvidence.privateInventoryLanes(groupCount: 16, availableProcessors: 12) == 6)
}

enum GroupedUndoStopBeforeRename: CaseIterable, Sendable {
    case beforeWorker, beforeFirstIntent, firstMember, laterMember, changedSibling, failedSettlement
}

@Test(arguments: GroupedUndoStopBeforeRename.allCases)
func groupedRecoveryStopBeforeReverseRenameKeepsAvailableUndo(_ stop: GroupedUndoStopBeforeRename) async throws {
    let fixture = try GroupedRecoveryFixture(count: 3, applicationStage: true)
    defer { fixture.remove() }
    let id = try await fixture.completed()
    let before = try fixture.record(id)
    let ordinal = stop == .laterMember ? 1 : 2
    let active = before.members[ordinal]
    let published = try #require(active.progress.publication)
    let area = try #require(active.progress.declaration).areaURL
    let sibling = before.members[0].manifest.destination.url
    let didStop = Mutex(false)
    let engine = fixture.engine { hooks in
        if stop == .failedSettlement {
            hooks.journalHooks.beforeSaveCommit = {
                if didStop.withLock({ $0 }) { throw FileOperationFailure.ioFailure }
            }
        }
        hooks.groupedRecovery.checkpoint = { point, cancellation in
            let stopAt: GroupedCopyRecoveryCheckpointStage = stop == .beforeFirstIntent ? .reverseIntentWillCommit : .reverseWillRename
            guard point.stage == stopAt, point.memberOrdinal == ordinal else { return }
            if stop == .changedSibling { try Data("Changed generated sibling".utf8).write(to: sibling) }
            didStop.withLock { $0 = true }
            cancellation.cancel()
        }
    }

    let result: RecoverableOperationResult
    if stop == .beforeWorker {
        result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await engine.undoApplicationGroupedCopy(recordID: id, chosenCloudRoots: [])
        }.value
        #expect(result.recordID == nil)
    } else {
        result = await engine.undo(recordID: id)
        #expect(didStop.withLock { $0 })
    }
    #expect(result.result.cancellationRequested)
    let cold = try fixture.record(id)
    #expect(published.matches(try verifiedTree(active.manifest.destination.url, cancellation: OperationCancellation())))
    #expect(!FileManager().fileExists(atPath: area.appendingPathComponent("payload").path))
    let state = try #require(fixture.privateState)
    let fresh = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [state],
        prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
    let review = try await fresh.prepareGroupedRecovery(recordID: id)
    let summary = try #require(try await fresh.inspectExistingHistory().records.first { $0.id == id })
    switch stop {
    case .beforeWorker, .beforeFirstIntent, .firstMember, .laterMember:
        #expect(cold.head.state == (stop == .laterMember ? .stoppedSettled : .completed))
        #expect(cold.members[ordinal].progress.phase == "published" && review.canUndo)
        #expect(result.transferIsSettled)
        #expect(result.result.items.allSatisfy { $0.recoveryURLs.isEmpty })
        #expect(summary.canUndoApplicationGroupedCopy)
        if stop == .beforeWorker || stop == .beforeFirstIntent { #expect(cold.head.revision == before.head.revision) }
        if stop == .laterMember { #expect(cold.members[2].progress.phase == "undone") }
        let retried = await fresh.undoApplicationGroupedCopy(recordID: id, chosenCloudRoots: [])
        #expect(retried.result.disposition == .succeeded)
        #expect(try fixture.record(id).head.state == .undone)
    case .changedSibling, .failedSettlement:
        #expect([.active, .needsReview].contains(cold.head.state))
        #expect(cold.members[ordinal].progress.phase == "reverseIntent")
        #expect(!result.transferIsSettled)
        #expect(result.result.items.contains { !$0.recoveryURLs.isEmpty })
        #expect(!summary.canUndoApplicationGroupedCopy)
        if stop == .changedSibling { #expect(!review.canUndo) }
    }
}

@Test(arguments: [false, true])
func ordinaryUndoOfStoppedPrivateCopyChecksEarlierPublicationsAgain(replaced: Bool) async throws {
    let fixture = try GroupedRecoveryFixture(count: 3, applicationStage: true)
    defer { fixture.remove() }
    let engine = fixture.engine { hooks in
        hooks.groupedCopy.checkpoint = { point, cancellation in
            if point.stage == .memberSynced && point.memberOrdinal == 0 { cancellation.cancel() }
        }
    }
    let stopped = await engine.perform(.copy(sources: fixture.inputs, destinationDirectory: fixture.destination))
    let id = try #require(stopped.recordID)
    let before = try fixture.record(id)
    #expect(stopped.transferIsSettled && before.head.state == .stoppedSettled)
    let state = try #require(fixture.privateState)
    let cold = RecoverableFileOperations(journalDirectory: fixture.journal, protecting: [state],
        prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
    let summary = try #require(try await cold.inspectExistingHistory().records.first { $0.id == id })
    #expect(summary.canUndoApplicationGroupedCopy)
    let output = before.members[0].manifest.destination.url
    let protected = try Data(contentsOf: output)
    if replaced { try protected.write(to: output, options: .atomic) }

    let undone = await cold.undoApplicationGroupedCopy(recordID: id, chosenCloudRoots: [])
    let after = try fixture.record(id)
    if replaced {
        #expect(undone.result.disposition == .failed && after.head.revision == before.head.revision)
        #expect(try Data(contentsOf: output) == protected)
        #expect(undone.result.items.contains { $0.status == .failed(.recoveryUncertain) })
    } else {
        #expect(undone.result.disposition == .succeeded && after.head.state == .undone)
        #expect(!FileManager().fileExists(atPath: output.path))
        #expect(after.members[1].progress.phase == "sealed")
        #expect(after.members[2].progress.phase == "sealed")
    }
    #expect(try Data(contentsOf: fixture.inputs[0]) == protected)
}

@Test(arguments: [false, true])
func groupedRecoveryStopAfterReverseRenameDrainsOneMember(applicationStage: Bool) async throws {
    let fixture = try GroupedRecoveryFixture(count: 2, applicationStage: applicationStage); defer { fixture.remove() }
    let id = try await fixture.completed()
    let engine = fixture.engine { hooks in
        hooks.groupedRecovery.checkpoint = { point, cancellation in if point.stage == .reverseRenamed { cancellation.cancel() } }
    }
    let result = await engine.undo(recordID: id)
    #expect(result.result.cancellationRequested)
    let record = try fixture.record(id)
    #expect(record.head.state == .stoppedSettled)
    #expect(record.members.filter { $0.progress.phase == "undone" }.count == 1)
    #expect(record.members.filter { $0.progress.phase == "published" }.count == 1)
    let completed = await fixture.engine().undo(recordID: id)
    #expect(completed.result.disposition == .succeeded)
    #expect(try fixture.record(id).head.state == .undone)
}

@Test func groupedRecoveryPendingReverseNeedsFreshExplicitUndoRetry() async throws {
    let fixture = try GroupedRecoveryFixture(count: 1); defer { fixture.remove() }
    let id = try await fixture.completed()
    let failing = fixture.engine { hooks in
        hooks.groupedRecovery.checkpoint = { point, _ in if point.stage == .reverseIntentCommitted { throw FileOperationFailure.ioFailure } }
    }
    _ = await failing.undo(recordID: id)
    let old = try fixture.record(id)
    guard case .reverseIntent(_, _, _, let oldIntent) = old.members[0].progress else { Issue.record("Missing pending reverse"); return }
    let fresh = fixture.engine()
    let review = try await fresh.prepareGroupedRecovery(recordID: id)
    #expect(review.canUndo)
    #expect(!review.availableActions.contains(.confirmUndo))
    let result = await fresh.undo(recordID: id)
    #expect(result.result.disposition == .succeeded)
    guard case .undone(_, _, _, let newIntent, _) = try fixture.record(id).members[0].progress else { Issue.record("Missing retried reverse"); return }
    #expect(newIntent != oldIntent)
}

@Test func groupedRecoveryConfirmCompletedUndoDoesNotRepeatRename() async throws {
    let fixture = try GroupedRecoveryFixture(count: 1); defer { fixture.remove() }
    let id = try await fixture.completed()
    let interrupted = fixture.engine { hooks in
        hooks.groupedRecovery.checkpoint = { point, _ in if point.stage == .reverseRenamed { throw FileOperationFailure.ioFailure } }
    }
    _ = await interrupted.undo(recordID: id)
    let fresh = fixture.engine { hooks in
        hooks.beforeExclusiveRename = { _, _ in throw FileOperationFailure.ioFailure }
    }
    let review = try await fresh.prepareGroupedRecovery(recordID: id)
    #expect(review.availableActions == [.confirmUndo])
    let result = await fresh.performGroupedRecovery(action: .confirmUndo, from: review)
    #expect(result.result.disposition == .succeeded)
    #expect(try fixture.record(id).head.state == .undone)
}

@Test func groupedRecoveryPartialConfirmationKeepsProtectedSiblingPending() async throws {
    let fixture = try GroupedRecoveryFixture(count: 2); defer { fixture.remove() }
    let id = try await fixture.seed(publication: true)
    let record = try fixture.record(id)
    let declaration = try #require(record.members[1].progress.declaration)
    let payload = declaration.areaURL.appendingPathComponent("payload")
    try FileManager().moveItem(at: payload, to: fixture.root.appendingPathComponent("held-original"))
    try Data("Foreign replacement in generated fixture".utf8).write(to: payload)
    let engine = fixture.engine()
    let review = try await engine.prepareGroupedRecovery(recordID: id)
    #expect(review.availableActions == [.confirmCopies])
    #expect(review.items[1].state == .protected)
    let result = await engine.performGroupedRecovery(action: .confirmCopies, from: review)
    #expect(result.result.disposition == .succeeded)
    let after = try fixture.record(id)
    #expect(after.members[0].progress.phase == "published")
    #expect(after.members[1].progress.phase == "sealed")
    #expect(after.head.state == .needsReview)
}

@Test func groupedRecoveryRevisionChangeRejectsSameInventoryReview() async throws {
    let fixture = try GroupedRecoveryFixture(count: 1); defer { fixture.remove() }
    let id = try await fixture.seed(publication: true)
    let engine = fixture.engine()
    let review = try await engine.prepareGroupedRecovery(recordID: id)
    do {
        let journal = try OperationJournal(fixture.journal)
        let edit = try #require(try journal.openGroupedEdit(id))
        try edit.markNeedsReview(); try journal.save(edit)
    }
    let result = await engine.performGroupedRecovery(action: .confirmCopies, from: review)
    #expect(result.result.disposition == .failed)
    #expect(try fixture.record(id).members[0].progress.phase == "sealed")
}

private final class GroupedRecoveryCommitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    func arm() { lock.withLock { armed = true } }
    func failOnce() throws {
        let fail = lock.withLock { let value = armed; armed = false; return value }
        if fail { throw FileOperationFailure.ioFailure }
    }
}

@Test func groupedRecoveryLostConfirmationAcknowledgementUsesColdRecordedOutcome() async throws {
    let fixture = try GroupedRecoveryFixture(count: 1); defer { fixture.remove() }
    let id = try await fixture.seed(publication: true)
    let gate = GroupedRecoveryCommitGate()
    let failing = fixture.engine { hooks in
        hooks.groupedRecovery.checkpoint = { point, _ in if point.stage == .reviewWillRecordOutcomes { gate.arm() } }
        hooks.journalHooks.afterCommitBeforeAcknowledgement = { try gate.failOnce() }
    }
    let review = try await failing.prepareGroupedRecovery(recordID: id)
    let result = await failing.performGroupedRecovery(action: .confirmCopies, from: review)
    #expect(result.result.disposition == .failed)
    let cold = try fixture.record(id)
    #expect(cold.head.state == .completed)
    #expect(cold.members[0].progress.phase == "published")
    let fresh = try await fixture.engine().prepareGroupedRecovery(recordID: id)
    #expect(fresh.availableActions.isEmpty)
}

@Test func groupedRecoveryLostUndoAcknowledgementNeedsExplicitTerminalClosure() async throws {
    let fixture = try GroupedRecoveryFixture(count: 1); defer { fixture.remove() }
    let id = try await fixture.completed()
    let gate = GroupedRecoveryCommitGate()
    let failing = fixture.engine { hooks in
        hooks.groupedRecovery.checkpoint = { point, _ in if point.stage == .reverseWillRecordOutcome { gate.arm() } }
        hooks.journalHooks.afterCommitBeforeAcknowledgement = { try gate.failOnce() }
    }
    let result = await failing.undo(recordID: id)
    #expect(result.result.disposition == .failed)
    let cold = try fixture.record(id)
    #expect(cold.head.state == .active)
    #expect(cold.members[0].progress.phase == "undone")
    let fresh = fixture.engine()
    let review = try await fresh.prepareGroupedRecovery(recordID: id)
    #expect(review.availableActions == [.finishReview])
    let completed = await fresh.performGroupedRecovery(action: .finishReview, from: review)
    #expect(completed.result.disposition == .succeeded)
    #expect(try fixture.record(id).head.state == .undone)
}

private func groupedRecoveryStoppedTail(_ fixture: GroupedRecoveryFixture,
    afterRename: (@Sendable () -> Void)? = nil) async throws -> (RecoverableFileOperations, RecoverableOperationResult, TransferContinuation) {
    let engine = fixture.engine { hooks in
        hooks.groupedCopy.checkpoint = { point, cancellation in
            if point.stage == .groupOutcomesRecorded, point.groupOrdinal == 0 { cancellation.cancel() }
        }
        hooks.afterRename = afterRename
    }
    let result = await engine.perform(.copy(sources: fixture.inputs, destinationDirectory: fixture.destination))
    let token = try #require(result.continuation)
    return (engine, result, token)
}

@Test func groupedRecoveryContinuationSelectsOnlyNeverDeclaredTailAndFreshOrdinaryJob() async throws {
    let fixture = try GroupedRecoveryFixture(count: 17); defer { fixture.remove() }
    let (engine, first, token) = try await groupedRecoveryStoppedTail(fixture)
    let id = try #require(first.recordID)
    #expect(try fixture.record(id).head.state == .stoppedSettled)
    #expect(token.remainingSources == [fixture.inputs[16]])
    #expect(token.groupedRecords.count == 1 && token.groupedRecords[0].memberOrdinals == [16])
    let firstObjects = try (0..<16).map { index in
        try verifiedTree(fixture.destination.appendingPathComponent(fixture.inputs[index].lastPathComponent), cancellation: OperationCancellation())
    }
    // A newer caller selection does not replace the token's captured remaining set.
    var newerSelection = fixture.inputs
    newerSelection.removeAll(); newerSelection.append(fixture.inputs[0])
    _ = try await engine.prepareTransfer(sources: newerSelection, destinationDirectory: fixture.root, move: false)
    let prepared = try await engine.prepareContinuation(token)
    #expect(prepared.groupedCopy == nil && prepared.sources == [fixture.inputs[16]])
    let result = await engine.perform(prepared)
    #expect(result.result.disposition == .succeeded)
    let nextID = try #require(result.recordID)
    #expect(nextID != id)
    do {
        let journal = try OperationJournal(fixture.journal)
        guard case .treeV3? = try journal.inspectCatalogRecord(nextID) else { Issue.record("Continuation must use ordinary protocol"); return }
    }
    #expect(result.continuation == nil)
    for index in 0..<16 {
        #expect(firstObjects[index].matches(try verifiedTree(fixture.destination.appendingPathComponent(fixture.inputs[index].lastPathComponent), cancellation: OperationCancellation())))
    }
}

@Test(arguments: ["sourceEdit", "destinationRefill", "revision", "undo", "cleanup"])
func groupedRecoveryContinuationRejectsChangedAuthority(change: String) async throws {
    let fixture = try GroupedRecoveryFixture(count: 17); defer { fixture.remove() }
    let (engine, first, token) = try await groupedRecoveryStoppedTail(fixture)
    let id = try #require(first.recordID)
    switch change {
    case "sourceEdit": try Data("Changed tail source".utf8).write(to: fixture.inputs[16])
    case "destinationRefill": try Data("New destination occupant".utf8).write(to: fixture.destination.appendingPathComponent(fixture.inputs[16].lastPathComponent))
    case "undo":
        let undone = await engine.undo(recordID: id)
        #expect(undone.result.disposition == .succeeded)
    case "cleanup":
        let journal = try OperationJournal(fixture.journal)
        let edit = try #require(try journal.openGroupedEdit(id))
        try edit.beginCleanup(); try journal.save(edit)
    default:
        let journal = try OperationJournal(fixture.journal)
        let edit = try #require(try journal.openGroupedEdit(id))
        try journal.save(edit)
    }
    do { _ = try await engine.prepareContinuation(token); Issue.record("Changed continuation authority was accepted") }
    catch {}
}

@Test func groupedRecoveryContinuationPreservesNativeComposedUnicodeTail() async throws {
    let fixture = try GroupedRecoveryFixture(count: 17); defer { fixture.remove() }
    let nativeName = "composed-\u{e9}.dat"
    let source = try DirectoryAnchor(fixture.sources, resolve: false)
    try exclusiveRename(from: source.fd, name: fixture.inputs[16].lastPathComponent,
                        to: source.fd, name: nativeName)
    var inputs = fixture.inputs
    inputs[16] = fixture.sources.appendingPathComponent(nativeName)
    let nativeBefore = try NativeRenameEntry.observe(parent: source, name: nativeName)
    #expect(nativeBefore.nameBytes == Data(nativeName.utf8))
    let sourceBefore = try verifiedTree(parent: source.fd, name: nativeName, cancellation: OperationCancellation())
    let engine = fixture.engine { hooks in
        hooks.groupedCopy.checkpoint = { point, cancellation in
            if point.stage == .groupOutcomesRecorded, point.groupOrdinal == 0 { cancellation.cancel() }
        }
    }
    let first = await engine.perform(.copy(sources: inputs, destinationDirectory: fixture.destination))
    let id = try #require(first.recordID)
    let token = try #require(first.continuation)
    let record = try fixture.record(id)
    #expect(record.members[16].progress.phase == "notDeclared")
    #expect(record.members[16].manifest.source.nameBytes == Data(nativeName.utf8))
    #expect(record.members[16].manifest.destination.nameBytes == Data(nativeName.utf8))
    let publishedBefore = try record.members.prefix(16).map {
        try verifiedTree($0.manifest.destination.url, cancellation: OperationCancellation())
    }
    let prepared = try await engine.prepareContinuation(token)
    #expect(prepared.groupedCopy == nil && prepared.sources == [inputs[16]])
    let continued = await engine.perform(prepared)
    #expect(continued.result.disposition == .succeeded)
    let nextID = try #require(continued.recordID)
    #expect(nextID != id && continued.continuation == nil)
    do {
        let journal = try OperationJournal(fixture.journal)
        guard case .treeV3? = try journal.inspectCatalogRecord(nextID) else {
            Issue.record("Unicode tail continuation must use ordinary protocol"); return
        }
    }
    let sourceAfter = try verifiedTree(parent: source.fd, name: nativeName, cancellation: OperationCancellation())
    #expect(sourceBefore.matches(sourceAfter))
    #expect(try NativeRenameEntry.observe(parent: source, name: nativeName).nameBytes == nativeBefore.nameBytes)
    // Ordinary Copy retains its existing URL spelling policy. Verify its exact
    // prepared destination and full payload/metadata, without rewriting the source.
    let output = try verifiedTree(prepared.entries[0].destination, cancellation: OperationCancellation())
    #expect(output.digest == sourceBefore.digest)
    #expect(!output.identity.sameObject(as: sourceBefore.identity))
    for index in 0..<16 {
        #expect(publishedBefore[index].matches(try verifiedTree(record.members[index].manifest.destination.url,
            cancellation: OperationCancellation())))
    }
}

@Test func groupedRecoveryDifferentSourceParentsWithDuplicateBasenameRefuseBeforeHistory() async throws {
    let fixture = try GroupedRecoveryFixture(count: 1); defer { fixture.remove() }
    let otherParent = fixture.root.appendingPathComponent("other-sources", isDirectory: true)
    try FileManager().createDirectory(at: otherParent, withIntermediateDirectories: false)
    let otherSource = otherParent.appendingPathComponent(fixture.inputs[0].lastPathComponent)
    try Data("Distinct generated source with the same basename".utf8).write(to: otherSource)
    let inputs = [fixture.inputs[0], otherSource]
    let before = try inputs.map { try verifiedTree($0, cancellation: OperationCancellation()) }
    #expect(!before[0].identity.sameObject(as: before[1].identity))
    let engine = fixture.engine()
    do {
        _ = try await engine.prepareTransfer(sources: inputs, destinationDirectory: fixture.destination, move: false)
        Issue.record("Different source parents cannot resolve duplicate public destination names")
    } catch let failure as FileOperationFailure {
        #expect(failure == .invalidRequest)
    }
    #expect(!FileManager().fileExists(atPath: fixture.journal.path))
    let destination = try DirectoryAnchor(fixture.destination, resolve: false)
    #expect(try GroupedCopyFilesystemEvidence.children(in: destination, cancellation: OperationCancellation(), limit: 8).isEmpty)
    for index in inputs.indices {
        #expect(before[index].matches(try verifiedTree(inputs[index], cancellation: OperationCancellation())))
    }
}

private final class GroupedRecoveryContinuationPause: @unchecked Sendable {
    private let lock = NSLock()
    private var armed = false
    let reached = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    func arm() { lock.withLock { armed = true } }
    func waitUntilReached() -> Bool { reached.wait(timeout: .now() + 10) == .success }
    func observeRename() {
        let pause = lock.withLock { let result = armed; armed = false; return result }
        guard pause else { return }
        reached.signal()
        _ = release.wait(timeout: .now() + 10)
    }
}

@Test func groupedRecoveryOrdinaryContinuationCarriesOriginalGroupedDependency() async throws {
    let fixture = try GroupedRecoveryFixture(count: 18); defer { fixture.remove() }
    let pause = GroupedRecoveryContinuationPause()
    let (engine, first, token) = try await groupedRecoveryStoppedTail(fixture, afterRename: { pause.observeRename() })
    let originalID = try #require(first.recordID)
    let prepared = try await engine.prepareContinuation(token)
    pause.arm()
    let task = Task { await engine.perform(prepared) }
    let reached = await Task.detached { pause.waitUntilReached() }.value
    #expect(reached)
    task.cancel(); pause.release.signal()
    let partial = await task.value
    let remaining = try #require(partial.continuation)
    #expect(remaining.remainingSources == [fixture.inputs[17]])
    #expect(remaining.groupedRecords.count == 1 && remaining.groupedRecords[0].id == originalID)
    #expect(remaining.records.count == 1)
    #expect(await engine.undo(recordID: originalID).result.disposition == .succeeded)
    do { _ = try await engine.prepareContinuation(remaining); Issue.record("Original Undo must invalidate descendant continuation") }
    catch {}
}
