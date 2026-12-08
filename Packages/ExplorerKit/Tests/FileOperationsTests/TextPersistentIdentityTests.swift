import CoreServices
import Darwin
@_spi(ApplicationOwnership) import ExplorerCore
import Foundation
@_spi(ApplicationOwnership) @testable import FileOperations
import Synchronization
import Testing

private struct TextIdentityFixture {
    let root: URL, state: URL, history: URL, file: URL
    let original = Data("Generated private text baseline\n".utf8)

    init() throws {
        let base = try FileOperationTestFixtures.base()
        root = base.appendingPathComponent("text-identity-" + UUID().uuidString, isDirectory: true)
        state = root.appendingPathComponent("state", isDirectory: true)
        history = state.appendingPathComponent("operation-recovery", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        file = source.appendingPathComponent("Editor.txt")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try original.write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
    func engine(prefersPrivateTransferStorage: Bool = false) -> RecoverableFileOperations {
        RecoverableFileOperations(journalDirectory: history, protecting: [state],
                                  prefersPrivateTransferStorage: prefersPrivateTransferStorage)
    }
    func upgrade() async throws {
        #expect(await engine().upgradeLocalTextHistory().status == .succeeded)
    }
    func priorDevice() throws -> (current: dev_t, old: dev_t) {
        let current = try DirectoryAnchor(file.deletingLastPathComponent(), resolve: false).identity.device
        return (current, current == Int32.max ? current - 1 : current + 1)
    }
    func rebased<T: Codable>(_ value: T, current: dev_t, old: dev_t) throws -> T {
        let encoded = try JSONEncoder().encode(value)
        let object = try JSONSerialization.jsonObject(with: encoded)
        func visit(_ value: Any) -> Any {
            if var fields = value as? [String: Any] {
                for (key, member) in fields {
                    if key == "device", let number = member as? NSNumber, number.int32Value == current {
                        fields[key] = NSNumber(value: old)
                    } else { fields[key] = visit(member) }
                }
                return fields
            }
            if let array = value as? [Any] { return array.map(visit) }
            return value
        }
        return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: visit(object)))
    }
    func rebasedForwardEpoch(_ record: TextRevisionRecordV2) throws -> TextRevisionRecordV2 {
        let devices = try priorDevice()
        let manifest: TextRevisionManifestV2 = try rebased(record.manifest, current: devices.current, old: devices.old)
        var events = record.events
        guard let last = events.firstIndex(where: { if case .applied = $0 { return true }; return false }) else {
            throw FileOperationFailure.recoveryUncertain
        }
        for index in 0...last {
            events[index] = try rebased(events[index], current: devices.current, old: devices.old)
        }
        return TextRevisionRecordV2(manifest: manifest, events: events)
    }
    func insertLegacyRecord(syntheticOldDevice: Bool = false) throws -> UUID {
        let journal = try OperationJournal(history)
        let pinned = try TextPinnedFileV2(file)
        let parent = pinned.parent
        let id = UUID()
        let area = try textCreatePrivateDirectory(parent: parent, name: ".traverse-text-" + id.uuidString,
                                                  owner: journal.owner)
        let devices = try priorDevice()
        let parentIdentity = syntheticOldDevice
            ? try rebased(parent.identity, current: devices.current, old: devices.old) : parent.identity
        let areaIdentity = syntheticOldDevice
            ? try rebased(area.identity, current: devices.current, old: devices.old) : area.identity
        let read = syntheticOldDevice
            ? try rebased(pinned.witness, current: devices.current, old: devices.old) : pinned.witness
        let slot = try textRevisionSlotV2(target: file, parent: parentIdentity)
        let head = TextRevisionHeadV2(slot: slot, lineage: UUID(), sequence: 0, job: nil, witness: read)
        let manifest = TextRevisionManifestV2(version: 3, owner: journal.owner, id: id, generation: UUID(),
            createdAt: Date(), target: file, parent: parentIdentity, area: area.url,
            areaIdentity: areaIdentity, slot: slot, base: head, read: read, baseline: nil, persistentVolume: nil)
        _ = try journal.beginTextV2(manifest)
        return id
    }
}

@Test func iCloudRenameKeepsTheExactFileAndConsumesItsSelection() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let engine = fixture.engine(), parent = fixture.file.deletingLastPathComponent()
    let admitted = ICloudResidentAdmission(folder: { $0.path == parent.path }, currentFile: { url in
        #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        return url.lastPathComponent == fixture.file.lastPathComponent
    })
    let scope = try await engine.observeICloudTextCopyFolder(parent, admitting: admitted.folder)
    let observation = try iCloudRenameTestRow(fixture.file)
    let anchor = try DirectoryAnchor(parent, resolve: false)
    let original = try EntrySnapshot(parent: anchor.fd, name: fixture.file.lastPathComponent)
    let marker = Data("project-specific metadata".utf8)
    try #require(marker.withUnsafeBytes { setxattr(fixture.file.path, "com.traverse.generated-rename", $0.baseAddress, $0.count, 0, 0) } == 0)
    let selection = try await engine.observeICloudRename(observation, in: scope, admission: admitted)
    #expect(selection.issue(with: "EDITOR.txt") != nil && selection.issue(with: "Moved.md") != nil)
    let target = parent.appendingPathComponent("Updated.txt")
    let renamed = try await engine.renameICloudFile(selection, to: target.lastPathComponent, admission: admitted)
    #expect(renamed == .renamedLocally(target, privateReviewPending: false))
    #expect(try EntrySnapshot(parent: anchor.fd, name: target.lastPathComponent).sameObject(as: original))
    #expect(try Data(contentsOf: target) == fixture.original && !FileManager().fileExists(atPath: fixture.file.path))
    var saved = Data(count: marker.count)
    #expect(saved.withUnsafeMutableBytes { getxattr(target.path, "com.traverse.generated-rename", $0.baseAddress, $0.count, 0, 0) } == marker.count)
    #expect(saved == marker)
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await engine.renameICloudFile(selection, to: "Another.txt", admission: admitted)
    }
    #expect(try await engine.pendingICloudRenames(in: scope, admission: admitted).isEmpty)
}

@Test func iCloudEmptyFolderRenameKeepsExactDirectoryIdentityAndMetadata() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let engine = fixture.engine(), parent = fixture.file.deletingLastPathComponent()
    let original = parent.appendingPathComponent("New Folder", isDirectory: true)
    let renamed = parent.appendingPathComponent("Ready.2026", isDirectory: true)
    try FileManager().createDirectory(at: original, withIntermediateDirectories: false)
    let marker = Data("Generated directory attribute".utf8)
    let attribute = "com.traverse.generated-folder-rename"
    try #require(marker.withUnsafeBytes { setxattr(original.path, attribute, $0.baseAddress, $0.count, 0, 0) } == 0)
    let admission = ICloudResidentAdmission(folder: { $0.path == parent.path }, currentFile: { _ in false }, emptyFolder: { url in
        #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        return url.path == original.path
    })
    let scope = try await engine.observeICloudTextCopyFolder(parent, admitting: admission.folder)
    let row = try iCloudRenameTestRow(original, kind: .directory)
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await engine.observeICloudRename(row, in: scope, admission: admission)
    }
    let selection = try await engine.observeICloudRename(row, in: scope, admission: admission, emptyFolder: true)
    #expect(selection.isFolder && selection.issue(with: "NEW FOLDER") != nil && selection.issue(with: renamed.lastPathComponent) == nil)
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await engine.renameICloudFile(selection, to: renamed.lastPathComponent, admission: admission)
    }
    let outcome = try await engine.renameICloudEmptyFolder(selection, to: renamed.lastPathComponent, admission: admission)
    #expect(outcome == .renamedLocally(renamed, privateReviewPending: false))
    #expect(try iCloudRenameTestRow(renamed, kind: .directory).identifiesSameListedItem(as: row))
    #expect(try FileManager().contentsOfDirectory(atPath: renamed.path).isEmpty)
    #expect(!FileManager().fileExists(atPath: original.path))
    var readback = Data(count: marker.count)
    let count = readback.withUnsafeMutableBytes { getxattr(renamed.path, attribute, $0.baseAddress, $0.count, 0, 0) }
    #expect(count == marker.count && readback == marker)
    #expect(try await engine.pendingICloudRenames(in: scope, admission: admission).isEmpty)
}

@Test(arguments: [false, true])
func iCloudEmptyFolderRenameDetectsAChildAppearingBeforeOrAfterSubmission(afterSubmission: Bool) async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let parent = fixture.file.deletingLastPathComponent()
    let original = parent.appendingPathComponent("Empty", isDirectory: true)
    let target = parent.appendingPathComponent("Renamed", isDirectory: true)
    try FileManager().createDirectory(at: original, withIntermediateDirectories: false)
    let actual = (afterSubmission ? target : original).appendingPathComponent("Arrived.txt")
    let data = Data("Never remove an arriving child".utf8)
    var hooks = RecoveryHooks()
    if afterSubmission {
        hooks.beforeSync = { url in
            if url.path == target.path { try data.write(to: actual, options: .withoutOverwriting) }
        }
    } else {
        hooks.beforeExclusiveRename = { _, url in
            if url.path == target.path { try data.write(to: actual, options: .withoutOverwriting) }
        }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let admission = ICloudResidentAdmission(folder: { $0.path == parent.path }, currentFile: { _ in false }, emptyFolder: { _ in true })
    let scope = try await engine.observeICloudTextCopyFolder(parent, admitting: admission.folder)
    let row = try iCloudRenameTestRow(original, kind: .directory)
    let selection = try await engine.observeICloudRename(row, in: scope, admission: admission, emptyFolder: true)
    if afterSubmission {
        let outcome = try await engine.renameICloudEmptyFolder(selection, to: target.lastPathComponent, admission: admission)
        guard case .needsReview(let id) = outcome else {
            Issue.record("A child arrived before verification of an accepted rename"); return
        }
        let cold = fixture.engine()
        let renewed = try await cold.observeICloudTextCopyFolder(parent, admitting: admission.folder)
        let records = try await cold.pendingICloudRenames(in: renewed, admission: admission)
        let record = try #require(records.first)
        #expect(record.id == id && record.state == .atNewName)
        #expect(try iCloudRenameTestRow(target, kind: .directory).identifiesSameListedItem(as: row))
        #expect(!FileManager().fileExists(atPath: original.path))
        try await cold.retireICloudRename(record, in: renewed, admission: admission)
    } else {
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await engine.renameICloudEmptyFolder(selection, to: target.lastPathComponent, admission: admission)
        }
        #expect(!FileManager().fileExists(atPath: target.path))
        #expect(try await engine.pendingICloudRenames(in: scope, admission: admission).isEmpty)
        await #expect(throws: FileOperationFailure.cloudRenameUnsupported) {
            try await engine.observeICloudRename(row, in: scope, admission: admission, emptyFolder: true)
        }
    }
    #expect(try Data(contentsOf: actual) == data)
}

@Test func iCloudRenameRefusesAChangedCurrentFlagAndAnOccupiedName() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let parent = fixture.file.deletingLastPathComponent()
    let target = parent.appendingPathComponent("Taken.txt"), occupant = Data("Generated incumbent".utf8)
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, to in
        if to.lastPathComponent == target.lastPathComponent { try occupant.write(to: to, options: .withoutOverwriting) }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let admission = ICloudResidentAdmission(folder: { $0.path == parent.path }, currentFile: { _ in true })
    let scope = try await engine.observeICloudTextCopyFolder(parent, admitting: admission.folder)
    let row = try iCloudRenameTestRow(fixture.file)
    let stale = try await engine.observeICloudRename(row, in: scope, admission: admission)
    let notCurrent = ICloudResidentAdmission(folder: admission.folder, currentFile: { _ in false })
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.renameICloudFile(stale, to: "Other.txt", admission: notCurrent)
    }
    let fresh = try await engine.observeICloudRename(row, in: scope, admission: admission)
    await #expect(throws: FileOperationFailure.conflict) {
        try await engine.renameICloudFile(fresh, to: target.lastPathComponent, admission: admission)
    }
    #expect(try Data(contentsOf: fixture.file) == fixture.original && Data(contentsOf: target) == occupant)
    #expect(try await engine.pendingICloudRenames(in: scope, admission: admission).isEmpty)
    let checked = try await engine.observeICloudRename(row, in: scope, admission: admission)
    let retained = parent.appendingPathComponent("Original Preserved.txt")
    try FileManager().moveItem(at: fixture.file, to: retained)
    try fixture.original.write(to: fixture.file, options: .withoutOverwriting)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await engine.renameICloudFile(checked, to: "Replacement Refused.txt", admission: admission)
    }
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await engine.observeICloudRename(row, in: scope, admission: admission)
    }
}

@Test func iCloudRenameRequiresDurableCustodyBeforeSubmission() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let parent = fixture.file.deletingLastPathComponent()
    let target = parent.appendingPathComponent("Renamed.txt")
    let profile = fixture.state
    var hooks = RecoveryHooks()
    hooks.beforeSync = { url in
        if url.path == profile.path { throw FileOperationFailure.ioFailure }
    }
    let first = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let admission = ICloudResidentAdmission(folder: { $0.path == parent.path }, currentFile: { _ in true })
    let row = try iCloudRenameTestRow(fixture.file)
    let scope = try await first.observeICloudTextCopyFolder(parent, admitting: admission.folder)
    let selection = try await first.observeICloudRename(row, in: scope, admission: admission)
    await #expect(throws: FileOperationFailure.ioFailure) {
        try await first.renameICloudFile(selection, to: target.lastPathComponent, admission: admission)
    }
    #expect(try Data(contentsOf: fixture.file) == fixture.original && !FileManager().fileExists(atPath: target.path))
    #expect(try await first.pendingICloudRenames(in: scope, admission: admission).isEmpty)

    let second = fixture.engine()
    let renewed = try await second.observeICloudTextCopyFolder(parent, admitting: admission.folder)
    let retry = try await second.observeICloudRename(row, in: renewed, admission: admission)
    #expect(try await second.renameICloudFile(retry, to: target.lastPathComponent, admission: admission)
        == .renamedLocally(target, privateReviewPending: false))
}

@Test func iCloudRenameReopensColdWithoutMovingEitherNameAgain() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let parent = fixture.file.deletingLastPathComponent()
    let target = parent.appendingPathComponent("Renamed.txt")
    var hooks = RecoveryHooks()
    hooks.beforeSync = { url in
        if url.lastPathComponent == target.lastPathComponent { throw FileOperationFailure.ioFailure }
    }
    let warm = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let admission = ICloudResidentAdmission(folder: { $0.path == parent.path }, currentFile: { _ in true })
    let scope = try await warm.observeICloudTextCopyFolder(parent, admitting: admission.folder)
    let selection = try await warm.observeICloudRename(iCloudRenameTestRow(fixture.file), in: scope, admission: admission)
    guard case .needsReview(let id) = try await warm.renameICloudFile(selection, to: target.lastPathComponent, admission: admission) else {
        Issue.record("Expected retained rename after failed sync"); return
    }
    let cold = fixture.engine(), renewed = try await cold.observeICloudTextCopyFolder(parent, admitting: admission.folder)
    #expect(try await cold.hasICloudRenameReview(in: renewed))
    await #expect(throws: FileOperationFailure.invalidRequest) { try await cold.hasICloudRenameReview(in: scope) }
    let another = fixture.root.appendingPathComponent("another-folder", isDirectory: true)
    try FileManager().createDirectory(at: another, withIntermediateDirectories: false)
    let unrelated = try await cold.observeICloudTextCopyFolder(another, admitting: { _ in true })
    #expect(try await !cold.hasICloudRenameReview(in: unrelated))
    let unavailable = fixture.root.appendingPathComponent("unavailable-folder", isDirectory: true)
    try FileManager().moveItem(at: parent, to: unavailable)
    #expect(try await cold.hasICloudRenameReview(in: renewed))
    try FileManager().moveItem(at: unavailable, to: parent)

    let first = try await cold.pendingICloudRenames(in: renewed, admission: admission)
    let review = try #require(first.first)
    #expect(first.count == 1 && review.id == id && review.state == .atNewName && review.canRetire)
    let retained = parent.appendingPathComponent("Retained.txt")
    try FileManager().moveItem(at: target, to: retained)
    try fixture.original.write(to: target, options: .withoutOverwriting)
    #expect(try await cold.pendingICloudRenames(in: renewed, admission: admission).first?.state == .uncertain)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await cold.retireICloudRename(review, in: renewed, admission: admission)
    }
    try FileManager().moveItem(at: target, to: parent.appendingPathComponent("Replacement.txt"))
    try FileManager().moveItem(at: retained, to: target)
    try await cold.retireICloudRename(review, in: renewed, admission: admission)
    #expect(try Data(contentsOf: target) == fixture.original && !FileManager().fileExists(atPath: fixture.file.path))
    #expect(try await cold.pendingICloudRenames(in: renewed, admission: admission).isEmpty)
    #expect(try await !cold.hasICloudRenameReview(in: renewed))
}

private func iCloudMoveScopes(_ fixture: TextIdentityFixture, engine: RecoverableFileOperations,
                             admission: ICloudPaneMoveAdmission, createChild: Bool = true) async throws
    -> (ICloudTextCopyFolder, ICloudTextCopyFolder) {
    let root = fixture.file.deletingLastPathComponent()
    let child = root.appendingPathComponent("Receiving pane", isDirectory: true)
    if createChild { try FileManager.default.createDirectory(at: child, withIntermediateDirectories: false) }
    var facts = stat()
    try #require(lstat(child.path, &facts) == 0)
    var row = FileEntry(url: child, name: child.lastPathComponent, kind: .directory)
    row.recordListedIdentity(facts)
    let origin = try await engine.observeICloudTextCopyFolder(root, admitting: admission.resident.folder)
    let destination = try await engine.observeNeighboringICloudTextCopyFolder(child, from: origin, matching: row,
        admitting: admission.resident.folder)
    return try (origin, #require(destination))
}

private let generatedICloudMoveAdmission = ICloudPaneMoveAdmission(
    resident: .init(folder: { _ in true }, currentFile: { _ in
        #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        return true
    }), isUnshared: { _ in true })

@Test func iCloudPaneMoveKeepsFileIdentityDataAndMetadata() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let engine = fixture.engine(), admission = generatedICloudMoveAdmission
    let (origin, destination) = try await iCloudMoveScopes(fixture, engine: engine, admission: admission)
    let initialRow = try iCloudRenameTestRow(fixture.file)
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.observeICloudPaneMove(initialRow, from: origin, to: destination, admitting: admission)
    }
    try #require(chmod(fixture.file.path, 0o600) == 0)
    let value = Data("Generated metadata".utf8), attribute = "com.traverse.generated-pane-move"
    try #require(value.withUnsafeBytes { setxattr(fixture.file.path, attribute, $0.baseAddress, $0.count, 0, 0) } == 0)
    let row = try iCloudRenameTestRow(fixture.file)
    let separate = try await engine.observeICloudTextCopyFolder(destination.url, admitting: admission.resident.folder)
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await engine.observeICloudPaneMove(row, from: origin, to: separate, admitting: admission)
    }
    let shared = ICloudPaneMoveAdmission(resident: admission.resident, isUnshared: { $0 != destination.url })
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.observeICloudPaneMove(row, from: origin, to: destination, admitting: shared)
    }
    let originAnchor = try DirectoryAnchor(origin.url)
    let old = try EntrySnapshot(parent: originAnchor.fd, name: row.name)
    let selection = try await engine.observeICloudPaneMove(row, from: origin, to: destination, admitting: admission)
    let result = try await engine.moveICloudFile(selection, admitting: admission)
    #expect(result == .movedLocally(selection.destinationURL, privateReviewPending: false))
    let destinationAnchor = try DirectoryAnchor(destination.url)
    let installed = try EntrySnapshot(parent: destinationAnchor.fd, name: row.name)
    #expect(installed.sameObject(as: old) && installed.mode == old.mode)
    #expect(try Data(contentsOf: selection.destinationURL) == fixture.original)
    #expect(!FileManager().fileExists(atPath: row.url.path))
    var readback = Data(count: value.count)
    #expect(readback.withUnsafeMutableBytes { getxattr(selection.destinationURL.path, attribute, $0.baseAddress, $0.count, 0, 0) } == value.count)
    #expect(readback == value)
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await engine.moveICloudFile(selection, admitting: admission)
    }
    #expect(try await !engine.hasICloudMoveReview(in: destination))
}

@Test(arguments: [false, true])
func iCloudPaneMoveRefusesALateOccupiedDestination(blockRetirement: Bool) async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    try #require(chmod(fixture.file.path, 0o600) == 0)
    let occupant = Data("Generated occupant".utf8)
    let custody = fixture.state.appendingPathComponent("icloud-moves", isDirectory: true)
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, target in
        try occupant.write(to: target, options: .withoutOverwriting)
        if blockRetirement {
            let names = try FileManager.default.contentsOfDirectory(atPath: custody.path)
            let active = try #require(names.first(where: { $0.hasPrefix(".icloud-move-") }))
            try FileManager.default.createDirectory(at: custody.appendingPathComponent(".retired-" + active.dropFirst()),
                withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let admission = generatedICloudMoveAdmission
    let (old, new) = try await iCloudMoveScopes(fixture, engine: engine, admission: admission)
    let row = try iCloudRenameTestRow(fixture.file)
    let selected = try await engine.observeICloudPaneMove(row, from: old, to: new, admitting: admission)
    if blockRetirement {
        guard case .notMovedNeedsReview(let id) = try await engine.moveICloudFile(selected, admitting: admission) else {
            Issue.record("Expected the refused move's private cleanup to be pending"); return
        }
        let reviews = try await engine.pendingICloudMoves(in: old, admission: admission)
        #expect(reviews.contains { $0.id == id && $0.state == .notMoved })
    } else {
        await #expect(throws: FileOperationFailure.conflict) {
            try await engine.moveICloudFile(selected, admitting: admission)
        }
    }
    #expect(try Data(contentsOf: row.url) == fixture.original)
    #expect(try Data(contentsOf: selected.destinationURL) == occupant)
    #expect(try await !engine.hasICloudMoveReview(in: old))
}

@Test func iCloudPaneMoveRefusesALateReplacementOfTheReceivingFolder() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    try #require(chmod(fixture.file.path, 0o600) == 0)
    let parked = fixture.root.appendingPathComponent("Retained receiving pane", isDirectory: true)
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, target in
        let parent = target.deletingLastPathComponent()
        try FileManager().moveItem(at: parent, to: parked)
        try FileManager().createDirectory(at: parent, withIntermediateDirectories: false)
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let admission = generatedICloudMoveAdmission
    let (origin, destination) = try await iCloudMoveScopes(fixture, engine: engine, admission: admission)
    let row = try iCloudRenameTestRow(fixture.file)
    let selected = try await engine.observeICloudPaneMove(row, from: origin, to: destination, admitting: admission)
    await #expect(throws: FileOperationFailure.destinationChanged) {
        try await engine.moveICloudFile(selected, admitting: admission)
    }
    #expect(FileManager().fileExists(atPath: parked.path))
    #expect(try iCloudRenameTestRow(fixture.file).identifiesSameListedFile(as: row))
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
    #expect(!FileManager().fileExists(atPath: selected.destinationURL.path))
    #expect(!FileManager().fileExists(atPath: parked.appendingPathComponent(row.name).path))
    #expect(try await !engine.hasICloudMoveReview(in: origin))
}

@Test func iCloudPaneMoveColdReviewChecksBothNamesAndOnlyRetiresPrivateRecord() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    try #require(chmod(fixture.file.path, 0o600) == 0)
    let admission = generatedICloudMoveAdmission
    var hooks = RecoveryHooks()
    hooks.beforeSync = { url in
        if url.lastPathComponent == fixture.file.lastPathComponent { throw FileOperationFailure.ioFailure }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let (old, new) = try await iCloudMoveScopes(fixture, engine: engine, admission: admission)
    let selected = try await engine.observeICloudPaneMove(iCloudRenameTestRow(fixture.file), from: old, to: new, admitting: admission)
    guard case .needsReview(let id) = try await engine.moveICloudFile(selected, admitting: admission) else {
        Issue.record("Expected the interrupted sync to retain Move Activity"); return
    }
    let reopened = fixture.engine()
    let (renewedOld, renewedNew) = try await iCloudMoveScopes(fixture, engine: reopened, admission: admission, createChild: false)
    #expect(try await reopened.hasICloudMoveReview(in: renewedOld))
    #expect(try await reopened.hasICloudMoveReview(in: renewedNew))
    let reviews = try await reopened.pendingICloudMoves(in: renewedNew, admission: admission)
    let review = try #require(reviews.first)
    #expect(reviews.count == 1 && review.id == id && review.state == .atDestination)
    let parked = renewedNew.url.appendingPathComponent("Held.txt")
    try FileManager.default.moveItem(at: selected.destinationURL, to: parked)
    let secondMove = try await reopened.observeICloudPaneMove(iCloudRenameTestRow(parked),
        from: renewedNew, to: renewedOld, admitting: admission)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await reopened.moveICloudFile(secondMove, admitting: admission)
    }
    #expect(try Data(contentsOf: parked) == fixture.original)
    #expect(!FileManager().fileExists(atPath: secondMove.destinationURL.path))
    try fixture.original.write(to: selected.destinationURL, options: .withoutOverwriting)
    #expect(try await reopened.pendingICloudMoves(in: renewedOld, admission: admission).first?.state == .uncertain)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await reopened.retireICloudMove(review, in: renewedOld, admission: admission)
    }
    try FileManager.default.moveItem(at: selected.destinationURL, to: renewedNew.url.appendingPathComponent("Replacement.txt"))
    try FileManager.default.moveItem(at: parked, to: selected.destinationURL)
    try await reopened.retireICloudMove(review, in: renewedOld, admission: admission)
    #expect(try await !reopened.hasICloudMoveReview(in: renewedNew))
    #expect(try Data(contentsOf: selected.destinationURL) == fixture.original)
    #expect(!FileManager().fileExists(atPath: selected.sourceURL.path))
}

@Test func iCloudPaneMoveRetiredRecordsStayAvailableForExplicitReview() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    try #require(chmod(fixture.file.path, 0o600) == 0)
    let admission = generatedICloudMoveAdmission
    var hooks = RecoveryHooks()
    hooks.beforeSync = { url in
        if url.lastPathComponent == fixture.file.lastPathComponent { throw FileOperationFailure.ioFailure }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let (origin, destination) = try await iCloudMoveScopes(fixture, engine: engine, admission: admission)
    let selected = try await engine.observeICloudPaneMove(iCloudRenameTestRow(fixture.file),
        from: origin, to: destination, admitting: admission)
    guard case .needsReview(let id) = try await engine.moveICloudFile(selected, admitting: admission) else {
        Issue.record("Expected the interrupted sync to retain Move Activity"); return
    }

    let custody = fixture.state.appendingPathComponent("icloud-moves", isDirectory: true)
    let active = custody.appendingPathComponent(".icloud-move-" + id.uuidString, isDirectory: true)
    let retired = custody.appendingPathComponent(".retired-icloud-move-" + id.uuidString, isDirectory: true)
    try FileManager.default.moveItem(at: active, to: retired)
    let otherURL = fixture.root.appendingPathComponent("Unrelated iCloud folder", isDirectory: true)
    try FileManager.default.createDirectory(at: otherURL, withIntermediateDirectories: false)

    let reopened = fixture.engine()
    let (renewedOrigin, renewedDestination) = try await iCloudMoveScopes(fixture, engine: reopened,
        admission: admission, createChild: false)
    let other = try await reopened.observeICloudTextCopyFolder(otherURL, admitting: admission.resident.folder)
    #expect(try await !reopened.hasICloudMoveReview(in: renewedOrigin))
    let reviews = try await reopened.pendingICloudMoves(in: renewedDestination, admission: admission)
    let review = try #require(reviews.first)
    #expect(reviews.count == 1 && review.id == id && review.state == .retirementPending)
    #expect(try await !reopened.hasICloudMoveReview(in: other))
    #expect(try await reopened.pendingICloudMoves(in: other, admission: admission).isEmpty)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await reopened.retireICloudMove(review, in: other, admission: admission)
    }

    try FileManager.default.removeItem(at: retired.appendingPathComponent("intent.json"))
    #expect(try await !reopened.hasICloudMoveReview(in: other))
    let remaining = try await reopened.pendingICloudMoves(in: other, admission: admission)
    #expect(remaining == [review] && review.name == nil && review.source == nil && review.destination == nil)
    try await reopened.retireICloudMove(review, in: other, admission: admission)
    #expect(try await !reopened.hasICloudMoveReview(in: renewedOrigin))
    #expect(try Data(contentsOf: selected.destinationURL) == fixture.original)
    #expect(!FileManager().fileExists(atPath: selected.sourceURL.path))
}

private func iCloudRenameTestRow(_ url: URL, kind: FileKind = .file) throws -> FileEntry {
    var status = stat()
    try #require(lstat(url.path, &status) == 0)
    var entry = FileEntry(url: url, name: url.lastPathComponent, kind: kind, byteCount: kind == .file ? status.st_size : nil)
    entry.recordListedIdentity(status)
    return entry
}

@Test(arguments: [false, true])
func iCloudResidentCopyKeepsCheckedBytesAndPrivatePermissions(isImage: Bool) async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let folder = fixture.file.deletingLastPathComponent()
    let file: URL, expected: Data
    if isImage {
        file = folder.appendingPathComponent("Generated.png")
        expected = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j9BkAAAAASUVORK5CYII="))
        try expected.write(to: file, options: .withoutOverwriting)
        let oversized = folder.appendingPathComponent("Oversized.pdf")
        try Data().write(to: oversized, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: oversized)
        try handle.truncate(atOffset: UInt64(ICloudResidentCopySelection.maximumDocumentBytes + 1))
        try handle.close()
        #expect(try !ICloudResidentCopySelection.supports(iCloudRenameTestRow(oversized)))
    } else {
        file = fixture.file
        expected = fixture.original
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, protecting: [fixture.state],
        receivedDownloadPublicQuarantinePolicy: .sourceQualification)
    let target = fixture.root.appendingPathComponent("Received", isDirectory: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    let admitting = ICloudResidentAdmission(folder: { $0 == folder }, currentFile: { $0 == file })
    let source = try await engine.observeICloudTextCopyFolder(folder, admitting: admitting.folder)
    let row = try iCloudRenameTestRow(file)
    let chosen = try await engine.observeICloudResidentCopy(row, in: source, admission: admitting)
    let parent = try await LocalFileOperations().observeDirectory(target, preventingMaterialization: true)
    let output = target.appendingPathComponent(row.name)
    try Data("Occupied".utf8).write(to: output, options: .withoutOverwriting)
    await #expect(throws: FileOperationFailure.conflict) {
        try await engine.prepareICloudResidentCopy(chosen, into: target, observing: parent,
            excluding: [], retaining: (), admission: admitting)
    }
    #expect(try Data(contentsOf: output) == Data("Occupied".utf8))
    try FileManager.default.removeItem(at: output)
    let plan = try await engine.prepareICloudResidentCopy(chosen, into: target, observing: parent,
        excluding: [], retaining: (), admission: admitting)
    #expect(!FileManager.default.fileExists(atPath: output.path))
    let result = await engine.performReceivedFile(plan)
    #expect(result.result.disposition == .succeeded)
    let record = try #require(result.recordID)
    #expect(try Data(contentsOf: output) == expected)
    let permissions = try FileManager.default.attributesOfItem(atPath: output.path)[.posixPermissions] as? NSNumber
    #expect(permissions?.intValue == 0o600)
    #expect(try Data(contentsOf: file) == expected)
    #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
    #expect(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties == nil)
    let cold = RecoverableFileOperations(journalDirectory: fixture.history, protecting: [fixture.state],
        receivedDownloadPublicQuarantinePolicy: .sourceQualification)
    #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(try Data(contentsOf: file) == expected)
}

@Test(arguments: [(4 << 20) + 37, ICloudResidentCopySelection.maximumDocumentBytes])
func iCloudResidentMediaStreamsIntoTheMarkedStageAndUndoesCold(bytes: Int) async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let folder = fixture.file.deletingLastPathComponent()
    let source = folder.appendingPathComponent("Generated.pdf")
    let target = fixture.root.appendingPathComponent("Received", isDirectory: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    let expected = try writeICloudMediaFixture(source, bytes: bytes)
    let originalSecurity = try iCloudMediaFixtureSecurity(source)
    let firstChunks = Mutex<[Int64]>([])
    var hooks = RecoveryHooks()
    hooks.archiveProduction.stage = { stage, url in
        guard stage == .iCloudDocumentFirstChunk else { return }
        let info = try FileManager.default.attributesOfItem(atPath: url.path)
        let count = try #require(info[.size] as? NSNumber).int64Value
        try #require((info[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        try #require(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        firstChunks.withLock { $0.append(count) }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state],
        receivedDownloadPublicQuarantinePolicy: .sourceQualification)
    let admitting = ICloudResidentAdmission(folder: { $0 == folder }, currentFile: { $0 == source })
    let chosen = try await engine.observeICloudTextCopyFolder(folder, admitting: admitting.folder)
    let row = try iCloudRenameTestRow(source)
    let selected = try await engine.observeICloudResidentCopy(row, in: chosen, admission: admitting)
    let observed = try await LocalFileOperations().observeDirectory(target, preventingMaterialization: true)
    let plan = try await engine.prepareICloudResidentCopy(selected, into: target, observing: observed,
        excluding: [], retaining: (), admission: admitting)
    #expect(plan.logicalBytes == UInt64(bytes))
    #expect(firstChunks.withLock { $0.isEmpty } && !FileManager.default.fileExists(atPath: plan.destination.path))
    let result = await engine.performReceivedFile(plan)
    try #require(result.result.disposition == .succeeded)
    let record = try #require(result.recordID)
    let retained = try #require(try OperationJournal(fixture.history).inspectRecord(record))
    #expect(retained.version == 3)
    let output = plan.destination
    #expect(firstChunks.withLock { $0 } == [64 << 10])
    #expect(try Data(contentsOf: output) == expected)
    let attributes = try FileManager.default.attributesOfItem(atPath: output.path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
    let outputSecurity = try iCloudMediaFixtureSecurity(output)
    #expect(outputSecurity.quarantine != nil)
    if originalSecurity.provenance != nil { #expect(outputSecurity.provenance != nil) }
    #expect((await engine.performReceivedFile(plan)).result.items.first?.status == .failed(.invalidRequest))
    #expect(firstChunks.withLock { $0 } == [64 << 10])

    let cold = RecoverableFileOperations(journalDirectory: fixture.history, protecting: [fixture.state],
        receivedDownloadPublicQuarantinePolicy: .sourceQualification)
    #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(try Data(contentsOf: source) == expected)
    #expect(try iCloudMediaFixtureSecurity(source) == originalSecurity)
}

enum ICloudResidentMediaFault: CaseIterable, Equatable, Sendable {
    case stopBeforeRead, stopDuringRead, changedSource, replacedDestination, markedSource
}

@Test(arguments: ICloudResidentMediaFault.allCases)
func iCloudResidentMediaStreamStopsOrRefusesBeforePublishing(_ fault: ICloudResidentMediaFault) async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let folder = fixture.file.deletingLastPathComponent()
    let source = folder.appendingPathComponent("Generated.pdf")
    let target = fixture.root.appendingPathComponent("Received", isDirectory: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    let expected = try writeICloudMediaFixture(source, bytes: (4 << 20) + 37)
    if fault == .markedSource {
        let mark = Data("0081;5f000000;Traverse generated fixture;".utf8)
        try #require(mark.withUnsafeBytes {
            setxattr(source.path, CopySecurity.quarantineName, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        } == 0)
    }
    let originalSecurity = try iCloudMediaFixtureSecurity(source)

    let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let firstChunks = Mutex(0)
    var hooks = RecoveryHooks()
    hooks.archiveProduction.stage = { stage, _ in
        if stage == .iCloudDocumentFirstChunk { firstChunks.withLock { $0 += 1 } }
        guard (fault == .stopBeforeRead && stage == .payloadCreated)
                || (fault == .stopDuringRead && stage == .iCloudDocumentFirstChunk) else { return }
        entered.signal()
        guard release.wait(timeout: .now() + 5) == .success else { throw FileOperationFailure.ioFailure }
    }
    if fault == .changedSource {
        let lastOffset = off_t(expected.count - 1)
        hooks.beforeExclusiveRename = { _, _ in
            let descriptor = open(source.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw posixFailure() }
            defer { close(descriptor) }
            var status = stat(), byte: UInt8 = 0x42
            try #require(fstat(descriptor, &status) == 0)
            try #require(pwrite(descriptor, &byte, 1, lastOffset) == 1)
            var times = [status.st_atimespec, status.st_mtimespec]
            try #require(futimens(descriptor, &times) == 0)
        }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state],
        receivedDownloadPublicQuarantinePolicy: .sourceQualification)
    let admission = ICloudResidentAdmission(folder: { $0 == folder }, currentFile: { $0 == source })
    let chosen = try await engine.observeICloudTextCopyFolder(folder, admitting: admission.folder)
    let selected = try await engine.observeICloudResidentCopy(iCloudRenameTestRow(source), in: chosen, admission: admission)
    let observed = try await LocalFileOperations().observeDirectory(target, preventingMaterialization: true)
    let plan = try await engine.prepareICloudResidentCopy(selected, into: target, observing: observed,
        excluding: [], retaining: (), admission: admission)
    #expect(firstChunks.withLock { $0 } == 0)
    let occupant = Data("Occupied fixture\n".utf8)
    if fault == .replacedDestination {
        let parked = fixture.root.appendingPathComponent("Previous Receiver", isDirectory: true)
        try FileManager.default.moveItem(at: target, to: parked)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try occupant.write(to: plan.destination, options: .withoutOverwriting)
    }

    let operation = Task { await engine.performReceivedFile(plan) }
    if fault == .stopBeforeRead || fault == .stopDuringRead {
        let reachedStage = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: entered.wait(timeout: .now() + 5) == .success)
            }
        }
        #expect(reachedStage)
        operation.cancel()
        release.signal()
    }
    let result = await operation.value
    #expect(engine.isIdleForCopyPreview)
    #expect(result.result.disposition != .succeeded)
    #expect(firstChunks.withLock { $0 } == ((fault == .stopDuringRead || fault == .changedSource) ? 1 : 0))
    if fault == .replacedDestination { #expect(try Data(contentsOf: plan.destination) == occupant) }
    else { #expect(!FileManager.default.fileExists(atPath: plan.destination.path)) }
    if fault == .stopBeforeRead || fault == .stopDuringRead {
        #expect(result.result.cancellationRequested)
        #expect(result.result.items.first?.status == .cancelled)
    }
    if fault == .changedSource {
        #expect(result.result.items.first?.status == .failed(.sourceChanged))
        var changed = expected
        changed[changed.count - 1] = 0x42
        #expect(try Data(contentsOf: source) == changed)
    } else { #expect(try Data(contentsOf: source) == expected) }
    if fault == .markedSource { #expect(result.result.items.first?.status == .failed(.copyMetadataMismatch)) }
    #expect(try iCloudMediaFixtureSecurity(source) == originalSecurity)
}

private func writeICloudMediaFixture(_ url: URL, bytes: Int) throws -> Data {
    var data = Data(repeating: 0x32, count: bytes)
    for index in [0, (64 << 10) - 1, 64 << 10, 4 << 20, bytes - 1] { data[index] = 0x17 }
    try data.write(to: url, options: .withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    return data
}

private func iCloudMediaFixtureSecurity(_ url: URL) throws -> CopySecurity {
    let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard descriptor >= 0 else { throw posixFailure() }
    defer { close(descriptor) }
    return try CopySecurity.read(descriptor)
}

enum ICloudResidentDuplicateCase: CaseIterable, Sendable {
    case verified, coldReview, occupied, lateOccupied, replacedSource, changedBody, notCurrent, protectedSource
}

@Test(arguments: ICloudResidentDuplicateCase.allCases)
func iCloudResidentDuplicatePublishesOnlyTheCheckedSibling(_ scenario: ICloudResidentDuplicateCase) async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let source = fixture.file, bytes = fixture.original
    let parent = source.deletingLastPathComponent()
    let name = "Editor copy.txt", destination = parent.appendingPathComponent(name)
    let occupant = Data("Another generated file\n".utf8)
    let changed = Data(repeating: 65, count: bytes.count)
    if scenario == .occupied { try occupant.write(to: destination, options: .withoutOverwriting) }
    if scenario == .protectedSource {
        try #require(occupant.withUnsafeBytes {
            setxattr(source.path, "com.traverse.generated", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        } == 0)
    }

    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, actual in
        guard actual == destination else { throw FileOperationFailure.destinationChanged }
        if scenario == .lateOccupied { try occupant.write(to: actual, options: .withoutOverwriting) }
        if scenario == .replacedSource { try bytes.write(to: source, options: .atomic) }
        if scenario == .changedBody {
            let fd = open(source.path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw posixFailure() }
            defer { close(fd) }
            var status = stat()
            guard fstat(fd, &status) == 0 else { throw posixFailure() }
            try writeAllFileBytes(changed, to: fd, check: {})
            var times = [status.st_atimespec, status.st_mtimespec]
            guard futimens(fd, &times) == 0 else { throw posixFailure() }
        }
    }
    hooks.textEditor.boundary = { step, _ in
        if scenario == .coldReview, step == "afterICloudCopyRename" { throw FileOperationFailure.ioFailure }
    }
    let warm = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let admission = ICloudResidentAdmission(folder: { $0 == parent }, currentFile: { $0 == source })
    let folder = try await warm.observeICloudTextCopyFolder(parent, admitting: admission.folder)
    let row = try iCloudRenameTestRow(source)
    #expect(ICloudResidentCopySelection.supportsDuplicate(row))
    let selection = try await warm.observeICloudResidentCopy(row, in: folder, admission: admission)
    #expect(selection.duplicateNameIssue("eDITOR.txt") != nil && selection.duplicateNameIssue("Editor copy.md") != nil)
    if scenario == .occupied {
        await #expect(throws: FileOperationFailure.conflict) {
            try await warm.prepareICloudResidentDuplicate(selection, named: name, admission: admission)
        }
        #expect(try Data(contentsOf: destination) == occupant)
        #expect(try Data(contentsOf: source) == bytes)
        return
    }

    let plan = try await warm.prepareICloudResidentDuplicate(selection, named: name, admission: admission)
    #expect(plan.destination == destination)
    func publish() async throws -> ICloudTextCopyOutcome {
        try await warm.publishICloudTextCopy(plan, admitting: admission.folder,
            admittingResidentFile: { scenario != .notCurrent && $0 == source })
    }
    switch scenario {
    case .verified:
        guard case .createdLocally(let publication, false) = try await publish() else {
            Issue.record("Expected one locally verified duplicate")
            return
        }
        #expect(try publication.matchesListedItem(iCloudRenameTestRow(destination)))
    case .coldReview:
        guard case .needsReview(let intendedDestination) = try await publish() else {
            Issue.record("Expected the submitted copy to need review")
            return
        }
        #expect(intendedDestination == destination)
        let cold = fixture.engine()
        let renewed = try await cold.observeICloudTextCopyFolder(parent, admitting: admission.folder)
        let pending = try await cold.pendingICloudTextCopies(in: renewed)
        try #require(pending.count == 1 && pending[0].intendedDestination == destination)
        #expect(try await cold.verifyICloudTextCopy(pending[0].id, in: renewed, admitting: admission.folder) == destination)
        #expect(try await cold.pendingICloudTextCopies(in: renewed).isEmpty)
    case .lateOccupied:
        await #expect(throws: FileOperationFailure.conflict) { try await publish() }
        #expect(try Data(contentsOf: destination) == occupant)
    case .replacedSource:
        await #expect(throws: FileOperationFailure.sourceChanged) { try await publish() }
        #expect(try !iCloudRenameTestRow(source).identifiesSameListedFile(as: row))
    case .changedBody:
        await #expect(throws: FileOperationFailure.sourceChanged) { try await publish() }
    case .notCurrent, .protectedSource:
        await #expect(throws: FileOperationFailure.unsupported) { try await publish() }
    case .occupied:
        Issue.record("The preflight collision should have returned earlier")
    }
    if scenario == .verified || scenario == .coldReview {
        #expect(try Data(contentsOf: destination) == bytes)
        let mode = try FileManager.default.attributesOfItem(atPath: destination.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    } else if scenario != .lateOccupied {
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }
    #expect(try Data(contentsOf: source) == (scenario == .changedBody ? changed : bytes))
    if scenario != .replacedSource { #expect(try iCloudRenameTestRow(source).identifiesSameListedFile(as: row)) }
    #expect(try await warm.pendingICloudTextCopies().isEmpty)
    await #expect(throws: FileOperationFailure.invalidRequest) { try await publish() }
}

@Test func iCloudResidentTextRefusesAChangedSourceBeforePublishingFrozenBytes() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, protecting: [fixture.state],
        receivedDownloadPublicQuarantinePolicy: .sourceQualification)
    let folder = fixture.file.deletingLastPathComponent()
    let target = fixture.root.appendingPathComponent("Received", isDirectory: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    let admission = ICloudResidentAdmission(folder: { $0 == folder }, currentFile: { $0 == fixture.file })
    let source = try await engine.observeICloudTextCopyFolder(folder, admitting: admission.folder)
    let row = try iCloudRenameTestRow(fixture.file)
    let chosen = try await engine.observeICloudResidentCopy(row, in: source, admission: admission)
    let parent = try await LocalFileOperations().observeDirectory(target, preventingMaterialization: true)
    let plan = try await engine.prepareICloudResidentCopy(chosen, into: target, observing: parent,
        excluding: [], retaining: (), admission: admission)
    try fixture.original.write(to: fixture.file, options: .atomic)
    let result = await engine.performReceivedFile(plan)
    #expect(result.recordID == nil && result.result.disposition == .failed)
    #expect(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await engine.observeICloudResidentCopy(row, in: source, admission: admission)
    }
}

@Test func iCloudDraftComparisonReadsTheSameOriginalAndRefusesReplacement() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let engine = fixture.engine(), file = fixture.file, folder = file.deletingLastPathComponent()
    let parent = try DirectoryAnchor(folder, resolve: false)
    let original = LocalTextPreviewCopySource(url: file, parent: parent.identity,
        file: try EntrySnapshot(parent: parent.fd, name: file.lastPathComponent))
    let admission = ICloudResidentAdmission(folder: { $0 == folder }, currentFile: { $0 == file })
    let selected = try await engine.observeICloudTextCopyFolder(folder, admitting: admission.folder)
    let initial = try iCloudRenameTestRow(file)
    let capture = try await engine.readICloudDraftOriginal(original, row: initial, in: selected, admission: admission)
    #expect(capture.encoded == fixture.original)

    let change = Data("Generated edited original\r\n".utf8)
    let writer = try FileHandle(forWritingTo: file)
    try writer.truncate(atOffset: 0)
    try writer.write(contentsOf: change)
    try writer.close()
    let updatedRow = try iCloudRenameTestRow(file)
    #expect(try await engine.readICloudDraftOriginal(original, row: updatedRow, in: selected, admission: admission).encoded == change)
    let unavailable = ICloudResidentAdmission(folder: admission.folder, currentFile: { _ in false })
    await #expect(throws: FileOperationFailure.unsupported) {
        _ = try await engine.readICloudDraftOriginal(original, row: updatedRow, in: selected, admission: unavailable)
    }
    let parked = file.appendingPathExtension("retained")
    try FileManager().moveItem(at: file, to: parked)
    try change.write(to: file, options: .withoutOverwriting)
    let replacement = try iCloudRenameTestRow(file)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        _ = try await engine.readICloudDraftOriginal(original, row: replacement, in: selected, admission: admission)
    }
    #expect(try Data(contentsOf: parked) == change)
    #expect(!FileManager().fileExists(atPath: fixture.history.path))
}

@Test(arguments: [true, false])
func iCloudResidentTextRechecksSourceAndStageAfterThePublicationIntent(changeSource: Bool) async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let folder = fixture.file.deletingLastPathComponent()
    let target = fixture.root.appendingPathComponent("Received", isDirectory: true)
    let output = target.appendingPathComponent(fixture.file.lastPathComponent)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    let engine = RecoverableFileOperations(journalDirectory: fixture.history,
        hooks: RecoveryHooks(beforeExclusiveRename: { stage, destination in
            guard destination == output else { return }
            if changeSource { try fixture.original.write(to: fixture.file, options: .atomic) }
            else { try #require(chmod(stage.path, 0o604) == 0) }
        }), receivedDownloadPublicQuarantinePolicy: .sourceQualification)
    let admission = ICloudResidentAdmission(folder: { $0 == folder }, currentFile: { $0 == fixture.file })
    let source = try await engine.observeICloudTextCopyFolder(folder, admitting: admission.folder)
    let row = try iCloudRenameTestRow(fixture.file)
    let chosen = try await engine.observeICloudResidentCopy(row, in: source, admission: admission)
    let parent = try await LocalFileOperations().observeDirectory(target, preventingMaterialization: true)
    let plan = try await engine.prepareICloudResidentCopy(chosen, into: target, observing: parent,
        excluding: [], retaining: (), admission: admission)
    let result = await engine.performReceivedFile(plan)
    #expect(result.recordID != nil)
    #expect(result.result.items.first?.status == .failed(changeSource ? .sourceChanged : .copyMetadataMismatch))
    #expect(!FileManager.default.fileExists(atPath: output.path))
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
}

#if DEBUG
// These two suites depend on the Debug-only synthetic native Trash metadata
// hook. Ordinary persistent identity, Save, recovery and Undo tests below also
// exercise the optimized production implementation.
@Test func iCloudTextCopyPublishesOnlyANewFileAtTheCheckedFolder() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let engine = fixture.engine()
    let folder = fixture.file.deletingLastPathComponent()
    let draft = try TextDocumentValue.original(Data("Generated iCloud copy 🧭\n".utf8))
    let admitted: ICloudTextCopyFolder.NativeAdmission = { $0.path.utf8.elementsEqual(folder.path.utf8) }

    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.observeICloudTextCopyFolder(folder, admitting: { _ in false })
    }
    let selected = try await engine.observeICloudTextCopyFolder(folder, admitting: admitted)
    let collision = try await engine.prepareICloudTextCopy(draft, in: selected, name: "Occupied.txt", admitting: admitted)
    let occupant = Data("Existing generated companion\n".utf8)
    try occupant.write(to: collision.destination, options: .withoutOverwriting)
    await #expect(throws: FileOperationFailure.conflict) {
        try await engine.publishICloudTextCopy(collision, admitting: admitted)
    }
    #expect(try Data(contentsOf: collision.destination) == occupant)

    let stale = try await engine.prepareICloudTextCopy(draft, in: selected, name: "Stale.txt", admitting: admitted)
    let retained = fixture.root.appendingPathComponent("retained-source", isDirectory: true)
    try FileManager.default.moveItem(at: folder, to: retained)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    await #expect(throws: FileOperationFailure.destinationChanged) {
        try await engine.publishICloudTextCopy(stale, admitting: admitted)
    }
    await #expect(throws: FileOperationFailure.destinationChanged) {
        try await engine.prepareICloudTextCopy(draft, in: selected, name: "Different.txt", admitting: admitted)
    }
    #expect(!FileManager.default.fileExists(atPath: stale.destination.path))
    #expect(try Data(contentsOf: retained.appendingPathComponent(fixture.file.lastPathComponent)) == fixture.original)

    let renewed = try await engine.observeICloudTextCopyFolder(folder, admitting: admitted)
    let plan = try await engine.prepareICloudTextCopy(draft, in: renewed, name: "Copy.txt", admitting: admitted)
    guard case .createdLocally(let publication, false) = try await engine.publishICloudTextCopy(plan, admitting: admitted) else {
        Issue.record("The checked generated copy requires review"); return
    }
    let destination = publication.destination
    #expect(destination == plan.destination)
    #expect(try publication.matchesListedItem(iCloudRenameTestRow(destination)))
    #expect(try Data(contentsOf: destination) == draft.encoded)
    #expect(try await fixture.engine().pendingICloudTextCopies().isEmpty)
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await engine.publishICloudTextCopy(plan, admitting: admitted)
    }
    try FileManager().moveItem(at: destination, to: folder.appendingPathComponent("Retained Copy.txt"))
    try draft.encoded.write(to: destination, options: .withoutOverwriting)
    #expect(try !publication.matchesListedItem(iCloudRenameTestRow(destination)))

    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, destination in
        try occupant.write(to: destination, options: .withoutOverwriting)
    }
    let challenged = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let observed = try await challenged.observeICloudTextCopyFolder(folder, admitting: admitted)
    let late = try await challenged.prepareICloudTextCopy(draft, in: observed, name: "Late.txt", admitting: admitted)
    await #expect(throws: FileOperationFailure.conflict) {
        try await challenged.publishICloudTextCopy(late, admitting: admitted)
    }
    #expect(try Data(contentsOf: late.destination) == occupant)
    #expect(try await fixture.engine().pendingICloudTextCopies().isEmpty)
}

@Test func iCloudTextCopyRetainsAnInterruptedLocalPublicationForColdReview() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let folder = fixture.file.deletingLastPathComponent()
    let draft = try TextDocumentValue.original(Data("Generated interrupted copy\n".utf8))
    let admitted: ICloudTextCopyFolder.NativeAdmission = { $0.path.utf8.elementsEqual(folder.path.utf8) }
    var hooks = RecoveryHooks()
    hooks.textEditor.boundary = { step, _ in
        if step == "afterICloudCopyRename" { throw FileOperationFailure.ioFailure }
    }
    let warm = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let selected = try await warm.observeICloudTextCopyFolder(folder, admitting: admitted)
    let plan = try await warm.prepareICloudTextCopy(draft, in: selected, name: "Pending.txt", admitting: admitted)
    guard case .needsReview(let intended) = try await warm.publishICloudTextCopy(plan, admitting: admitted) else {
        Issue.record("An interrupted output should be reviewed"); return
    }
    #expect(intended == plan.destination)
    #expect(try Data(contentsOf: intended) == draft.encoded)
    #expect(try Data(contentsOf: fixture.file) == fixture.original)

    let cold = fixture.engine()
    let pending = try await cold.pendingICloudTextCopies()
    #expect(pending.count == 1 && pending.first?.intendedDestination == intended && pending.first?.locallyVerified == false)
    // Moving only the generated fixture output does not clear uncertain custody.
    let parked = fixture.root.appendingPathComponent("parked-output")
    try FileManager.default.moveItem(at: intended, to: parked)
    let renewed = try await cold.observeICloudTextCopyFolder(folder, admitting: admitted)
    #expect(try await cold.pendingICloudTextCopies(in: renewed).map(\.id) == pending.map(\.id))
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await cold.pendingICloudTextCopies(in: selected)
    }
    let neighboring = fixture.root.appendingPathComponent("Other Generated Cloud Folder", isDirectory: true)
    try FileManager.default.createDirectory(at: neighboring, withIntermediateDirectories: false)
    let other = try await cold.observeICloudTextCopyFolder(neighboring, admitting: { _ in true })
    #expect(try await cold.pendingICloudTextCopies(in: other).isEmpty)
    let duplicate = try await cold.prepareICloudTextCopy(draft, in: renewed, name: "Pending.txt", admitting: admitted)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await cold.publishICloudTextCopy(duplicate, admitting: admitted)
    }
    #expect(!FileManager.default.fileExists(atPath: intended.path))

    let retained = fixture.root.appendingPathComponent("retained-cloud-folder", isDirectory: true)
    try FileManager.default.moveItem(at: folder, to: retained)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let replacement = try await cold.observeICloudTextCopyFolder(folder, admitting: admitted)
    let samePath = try await cold.prepareICloudTextCopy(draft, in: replacement, name: "Pending.txt", admitting: admitted)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await cold.publishICloudTextCopy(samePath, admitting: admitted)
    }
    let custody = try DirectoryAnchor(fixture.state.appendingPathComponent("icloud-copies", isDirectory: true), resolve: false)
    let stopped = UUID()
    _ = try textCreatePrivateDirectory(parent: custody, name: ".icloud-copy-" + stopped.uuidString, owner: stopped)
    let afterUnrecorded = try await fixture.engine().pendingICloudTextCopies()
    #expect(afterUnrecorded.count == 2 && afterUnrecorded.contains { $0.intendedDestination == nil })
    #expect(try await cold.pendingICloudTextCopies(in: replacement).map(\.id) == pending.map(\.id))

    let candidate = try #require(pending.first)
    await #expect(throws: FileOperationFailure.destinationChanged) {
        try await cold.verifyICloudTextCopy(candidate.id, in: replacement, admitting: admitted)
    }
    try FileManager.default.removeItem(at: folder)
    try FileManager.default.moveItem(at: retained, to: folder)
    try FileManager.default.moveItem(at: parked, to: intended)
    let verifying = try await cold.observeICloudTextCopyFolder(folder, admitting: admitted)
    #expect(try await cold.verifyICloudTextCopy(candidate.id, in: verifying, admitting: admitted) == intended)
    #expect(try Data(contentsOf: intended) == draft.encoded)
    let remaining = try await fixture.engine().pendingICloudTextCopies()
    #expect(remaining.count == 1 && remaining.first?.id == stopped)
    #expect(try await cold.pendingICloudTextCopies(in: verifying).isEmpty)
    let interrupted = try #require(remaining.first)
    #expect(interrupted.state == .interruptedPreparation)
    try await cold.clearICloudTextCopyRecord(interrupted)
    #expect(try await cold.pendingICloudTextCopies().isEmpty)
}

@Test func iCloudFolderCreationRetainsItsExactObjectAndPreservesAConcurrentFolder() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let parent = fixture.file.deletingLastPathComponent()
    let admitted: ICloudTextCopyFolder.NativeAdmission = { $0.path.utf8.elementsEqual(parent.path.utf8) }
    let engine = fixture.engine()
    let selected = try await engine.observeICloudTextCopyFolder(parent, admitting: admitted)
    let plan = try await engine.prepareICloudFolder(in: selected, name: "Generated Folder", admitting: admitted)
    guard case .createdLocally(let created, false) = try await engine.publishICloudTextCopy(plan, admitting: admitted) else {
        Issue.record("The generated folder was not locally verified"); return
    }
    #expect(created.isFolder && created.destination == plan.destination)
    #expect(try FileManager.default.contentsOfDirectory(atPath: created.destination.path).isEmpty)
    var listedFolder = FileEntry(url: created.destination, name: created.destination.lastPathComponent, kind: .directory)
    #expect(!created.matchesListedItem(listedFolder))
    var observed = stat()
    try #require(lstat(created.destination.path, &observed) == 0)
    listedFolder.recordListedIdentity(observed)
    #expect(created.matchesListedItem(listedFolder))
    #expect(try await engine.pendingICloudTextCopies().isEmpty)

    var occupiedHooks = RecoveryHooks()
    let occupiedBytes = Data("Generated occupied-folder marker".utf8)
    occupiedHooks.beforeExclusiveRename = { _, destination in
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try occupiedBytes.write(to: destination.appendingPathComponent("keep.txt"), options: .withoutOverwriting)
    }
    let occupied = RecoverableFileOperations(journalDirectory: fixture.history, hooks: occupiedHooks, protecting: [fixture.state])
    let occupiedFolder = try await occupied.observeICloudTextCopyFolder(parent, admitting: admitted)
    let colliding = try await occupied.prepareICloudFolder(in: occupiedFolder, name: "Occupied Folder", admitting: admitted)
    await #expect(throws: FileOperationFailure.conflict) { try await occupied.publishICloudTextCopy(colliding, admitting: admitted) }
    #expect(try Data(contentsOf: colliding.destination.appendingPathComponent("keep.txt")) == occupiedBytes)
    #expect(try await engine.pendingICloudTextCopies().isEmpty)

    var interruption = RecoveryHooks()
    interruption.textEditor.boundary = { step, _ in
        if step == "afterICloudCopyRename" { throw FileOperationFailure.ioFailure }
    }
    let interrupted = RecoverableFileOperations(journalDirectory: fixture.history, hooks: interruption, protecting: [fixture.state])
    let interruptedFolder = try await interrupted.observeICloudTextCopyFolder(parent, admitting: admitted)
    let planned = try await interrupted.prepareICloudFolder(in: interruptedFolder, name: "Needs Review", admitting: admitted)
    guard case .needsReview(let intended) = try await interrupted.publishICloudTextCopy(planned, admitting: admitted) else {
        Issue.record("An interrupted folder creation lost the review outcome"); return
    }
    let cold = fixture.engine()
    let records = try await cold.pendingICloudTextCopies()
    let pending = try #require(records.first)
    #expect(records.count == 1 && pending.intendedDestination == intended)
    let parked = fixture.root.appendingPathComponent("Parked folder", isDirectory: true)
    try FileManager.default.moveItem(at: intended, to: parked)
    try FileManager.default.createDirectory(at: intended, withIntermediateDirectories: false)
    let coldFolder = try await cold.observeICloudTextCopyFolder(parent, admitting: admitted)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await cold.verifyICloudTextCopy(pending.id, in: coldFolder, admitting: admitted)
    }
    try FileManager.default.moveItem(at: intended, to: fixture.root.appendingPathComponent("Kept replacement", isDirectory: true))
    try FileManager.default.moveItem(at: parked, to: intended)
    #expect(try await cold.verifyICloudTextCopy(pending.id, in: coldFolder, admitting: admitted) == intended)
    #expect(try await cold.pendingICloudTextCopies().isEmpty)
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
}

private func listedICloudFixtureFolder(_ url: URL) throws -> FileEntry {
    var facts = stat()
    try #require(lstat(url.path, &facts) == 0)
    var row = FileEntry(url: url, name: url.lastPathComponent, kind: .directory)
    row.recordListedIdentity(facts)
    return row
}

@Test func iCloudFlatFolderCopyBindsCreatedChildAndItsOriginalParentThroughTheLastPublishCheck() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let manager = FileManager.default
    let source = fixture.file.deletingLastPathComponent()
    let second = source.appendingPathComponent("Second.txt")
    let secondBytes = Data("Generated second file\n".utf8)
    try secondBytes.write(to: second, options: .withoutOverwriting)
    let top = fixture.root.appendingPathComponent("Chosen", isDirectory: true)
    let nested = top.appendingPathComponent("Nested", isDirectory: true)
    let parked = top.appendingPathComponent("Previous Nested", isDirectory: true)
    try manager.createDirectory(at: nested, withIntermediateDirectories: true)
    let admission: ICloudTextCopyFolder.NativeAdmission = { $0.path == top.path || $0.path.hasPrefix(top.path + "/") }
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, target in
        guard target.lastPathComponent == second.lastPathComponent else { return }
        let child = target.deletingLastPathComponent()
        try FileManager.default.moveItem(at: nested, to: parked)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: parked.appendingPathComponent(child.lastPathComponent, isDirectory: true), to: child)
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let parent = try await engine.observeICloudTextCopyFolder(top, admitting: admission)
    let row = try listedICloudFixtureFolder(nested)
    let chosen = try #require(try await engine.observeNeighboringICloudTextCopyFolder(nested, from: parent, matching: row, admitting: admission))
    let dragged = try await engine.observeSelection([source])
    let read = try await engine.observeICloudLocalFolderCopySource(source, excluding: [top], matching: dragged)
    #expect(read.files.map(\.name) == ["Editor.txt", "Second.txt"])
    #expect(read.byteCount == UInt64(fixture.original.count + secondBytes.count))
    try await engine.validateICloudLocalFolderCopySource(read, excluding: [top], checkingContents: true)
    let creation = try await engine.prepareICloudFolder(in: chosen, name: "Copied Folder", admitting: admission)
    guard case .createdLocally(let publication, false) = try await engine.publishICloudTextCopy(creation, admitting: admission) else {
        Issue.record("The generated receiving directory was not locally verified")
        return
    }
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.bindPublishedICloudFolder(publication, in: chosen, admitting: { $0.path != creation.destination.path })
    }
    let target = try await engine.bindPublishedICloudFolder(publication, in: chosen, admitting: admission)
    let plans = try await engine.prepareICloudLocalCopyGroup(read.files, in: target, excluding: [top], admitting: admission)
    try await engine.validateICloudFolderCopyProgress([], in: target, admitting: admission)
    guard case .createdLocally(let first, false) = try await engine.publishICloudTextCopy(plans[0], admitting: admission) else {
        Issue.record("The first checked local file was not copied")
        return
    }
    try await engine.validateICloudFolderCopyProgress([first], in: target, admitting: admission)
    await #expect(throws: FileOperationFailure.destinationChanged) {
        try await engine.publishICloudTextCopy(plans[1], admitting: admission)
    }
    #expect(try manager.contentsOfDirectory(atPath: creation.destination.path) == ["Editor.txt"])
    #expect(try Data(contentsOf: first.destination) == fixture.original && Data(contentsOf: second) == secondBytes)
    #expect(try await engine.pendingICloudTextCopies().isEmpty)
}

@Test func iCloudFlatFolderCopyRefusesAReplacedDraggedFolderBeforeInventory() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let source = fixture.file.deletingLastPathComponent()
    let parked = fixture.root.appendingPathComponent("Kept Source", isDirectory: true)
    let manager = FileManager.default
    let engine = fixture.engine()
    let selection = try await engine.observeSelection([source])
    try manager.moveItem(at: source, to: parked)
    try manager.createDirectory(at: source, withIntermediateDirectories: false)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await engine.observeICloudLocalFolderCopySource(source, excluding: [], matching: selection)
    }
    #expect(try Data(contentsOf: parked.appendingPathComponent(fixture.file.lastPathComponent)) == fixture.original)
    #expect(try await engine.pendingICloudTextCopies().isEmpty)
}

@Test func iCloudFlatFolderCopyFindsAndVerifiesAColdChildFromItsChosenParent() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let manager = FileManager.default
    let source = fixture.file.deletingLastPathComponent()
    let second = source.appendingPathComponent("Second.txt")
    let secondBytes = Data("Generated second file\n".utf8)
    try secondBytes.write(to: second, options: .withoutOverwriting)
    let last = source.appendingPathComponent("Third.txt")
    let lastBytes = Data("Generated third file\n".utf8)
    try lastBytes.write(to: last, options: .withoutOverwriting)
    let parent = fixture.root.appendingPathComponent("Chosen", isDirectory: true)
    try manager.createDirectory(at: parent, withIntermediateDirectories: false)
    let destination = parent.appendingPathComponent("Copied Folder", isDirectory: true)
    let actual = destination.appendingPathComponent(last.lastPathComponent)
    let admission: ICloudTextCopyFolder.NativeAdmission = { $0.path == parent.path || $0.path == destination.path }
    var hooks = RecoveryHooks()
    hooks.textEditor.boundary = { step, _ in
        if step == "afterICloudCopyRename", FileManager.default.fileExists(atPath: actual.path) { throw FileOperationFailure.ioFailure }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let original = try await engine.observeICloudTextCopyFolder(parent, admitting: admission)
    let mixed = source.appendingPathComponent("Nested", isDirectory: true)
    try manager.createDirectory(at: mixed, withIntermediateDirectories: false)
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.observeICloudLocalFolderCopySource(source, excluding: [parent])
    }
    try manager.removeItem(at: mixed)
    let read = try await engine.observeICloudLocalFolderCopySource(source, excluding: [parent])
    let creation = try await engine.prepareICloudFolder(in: original, name: "Copied Folder", admitting: admission)
    guard case .createdLocally(let receipt, false) = try await engine.publishICloudTextCopy(creation, admitting: admission) else {
        Issue.record("The generated parent folder was not locally verified")
        return
    }
    let child = try await engine.bindPublishedICloudFolder(receipt, in: original, admitting: admission)
    let pending = try await engine.prepareICloudLocalCopyGroup(read.files, in: child, excluding: [parent], admitting: admission)
    guard case .createdLocally(let first, false) = try await engine.publishICloudTextCopy(pending[0], admitting: admission) else {
        Issue.record("The generated group's first file was not locally verified")
        return
    }
    do {
        let recording = try await engine.beginICloudFolderCopyProgress(in: original, publication: receipt,
            names: read.files.map(\.name), first: first, admitting: admission)
        defer { withExtendedLifetime(recording) {} }
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await engine.checkpointICloudFolderCopyProgress(recording, publication: first)
        }
        guard case .createdLocally(let next, false) = try await engine.publishICloudTextCopy(pending[1], admitting: admission) else {
            Issue.record("The generated group's second file was not locally verified")
            return
        }
        try await engine.checkpointICloudFolderCopyProgress(recording, publication: next)
        let live = try #require(try await engine.pendingICloudFolderCopyProgress(in: original).first)
        #expect(live.recordedCount == 2 && live.plannedCount == 3)
        await #expect(throws: FileOperationFailure.unavailable) {
            try await engine.clearICloudFolderCopyProgress(live, in: original)
        }
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await engine.finishICloudFolderCopyProgress(recording)
        }
        guard case .needsReview(let intended) = try await engine.publishICloudTextCopy(pending[2], admitting: admission) else {
            Issue.record("The generated group's third file was not left for individual review")
            return
        }
        #expect(intended == actual)
    }
    #expect(try Data(contentsOf: first.destination) == fixture.original)
    #expect(try Data(contentsOf: actual) == lastBytes)
    let cold = fixture.engine()
    let coldParent = try await cold.observeICloudTextCopyFolder(parent, admitting: admission)
    let row = try listedICloudFixtureFolder(destination)
    let coldChild = try #require(try await cold.observeNeighboringICloudTextCopyFolder(destination, from: coldParent, matching: row, admitting: admission))
    let progress = try #require(try await cold.pendingICloudFolderCopyProgress(in: coldParent).first)
    #expect(progress.destination == destination && progress.recordedCount == 2 && progress.plannedCount == 3)
    #expect(try await cold.pendingICloudFolderCopyProgress(in: coldChild).isEmpty)
    #expect(try await cold.checkICloudFolderCopyProgress(progress, in: coldParent, admitting: admission) == 2)
    #expect(try await cold.pendingICloudTextCopies(in: coldParent).isEmpty)
    let review = try #require(try await cold.pendingICloudTextCopies(in: coldChild).first)
    #expect(review.intendedDestination == actual && review.state == .needsVerification)
    let visible = try await cold.pendingICloudTextCopies(in: coldParent, includingSubfolders: true)
    #expect(visible.map(\.id) == [review.id])
    let other = fixture.root.appendingPathComponent("Chosen Elsewhere", isDirectory: true)
    try manager.createDirectory(at: other, withIntermediateDirectories: false)
    let otherFolder = try await cold.observeICloudTextCopyFolder(other, admitting: { $0.path == other.path })
    #expect(try await cold.pendingICloudFolderCopyProgress(in: otherFolder).isEmpty)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await cold.checkICloudFolderCopyProgress(progress, in: otherFolder, admitting: admission)
    }
    #expect(try await cold.pendingICloudTextCopies(in: otherFolder, includingSubfolders: true).isEmpty)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await cold.verifyICloudTextCopy(review.id, in: otherFolder, includingSubfolders: true,
            expectingDestination: actual, admitting: { $0.path == other.path })
    }
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await cold.verifyICloudTextCopy(review.id, in: coldParent, includingSubfolders: true,
            expectingDestination: first.destination, admitting: admission)
    }
    let moved = parent.appendingPathComponent("Original Folder", isDirectory: true)
    try manager.moveItem(at: destination, to: moved)
    try manager.createDirectory(at: destination, withIntermediateDirectories: false)
    try lastBytes.write(to: actual, options: .withoutOverwriting)
    await #expect(throws: FileOperationFailure.destinationChanged) {
        try await cold.checkICloudFolderCopyProgress(progress, in: coldParent, admitting: admission)
    }
    await #expect(throws: FileOperationFailure.destinationChanged) {
        try await cold.verifyICloudTextCopy(review.id, in: coldParent, includingSubfolders: true,
            expectingDestination: actual, admitting: admission)
    }
    #expect(try await cold.pendingICloudTextCopies(in: coldParent, includingSubfolders: true).map(\.id) == [review.id])
    try manager.removeItem(at: actual)
    try manager.removeItem(at: destination)
    try manager.moveItem(at: moved, to: destination)
    let parkedFile = fixture.root.appendingPathComponent("Previous Editor.txt")
    try manager.moveItem(at: first.destination, to: parkedFile)
    try fixture.original.write(to: first.destination, options: .withoutOverwriting)
    #expect(try await cold.checkICloudFolderCopyProgress(progress, in: coldParent, admitting: admission) == 0)
    try await cold.clearICloudFolderCopyProgress(progress, in: coldParent)
    #expect(try await cold.pendingICloudFolderCopyProgress(in: coldParent).isEmpty)
    #expect(try Data(contentsOf: first.destination) == fixture.original && Data(contentsOf: parkedFile) == fixture.original)
    #expect(try await cold.pendingICloudTextCopies(in: coldParent, includingSubfolders: true).map(\.id) == [review.id])
    #expect(try await cold.verifyICloudTextCopy(review.id, in: coldParent, includingSubfolders: true,
        expectingDestination: actual, admitting: admission) == actual)
    #expect(try Data(contentsOf: actual) == lastBytes && Data(contentsOf: last) == lastBytes)
    #expect(try await cold.pendingICloudTextCopies().isEmpty)
}

@Test func iCloudFolderNavigationKeepsTheChosenRootThroughPublication() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let fs = FileManager.default
    let root = fixture.root.appendingPathComponent("Chosen cloud root", isDirectory: true)
    let child = root.appendingPathComponent("Child", isDirectory: true)
    let nested = child.appendingPathComponent("Generated child folder", isDirectory: true)
    let excluded = root.appendingPathComponent("Excluded", isDirectory: true)
    let outside = fixture.root.appendingPathComponent("Outside", isDirectory: true)
    let parked = fixture.root.appendingPathComponent("Parked cloud root", isDirectory: true)
    let parkedChild = fixture.root.appendingPathComponent("Parked child", isDirectory: true)
    try fs.createDirectory(at: child, withIntermediateDirectories: true)
    try fs.createDirectory(at: excluded, withIntermediateDirectories: false)
    try fs.createDirectory(at: outside, withIntermediateDirectories: false)
    let admitted: ICloudTextCopyFolder.NativeAdmission = { [root.path, child.path, nested.path].contains($0.path) }
    func listedDirectory(_ url: URL) throws -> FileEntry {
        var facts = stat()
        try #require(lstat(url.path, &facts) == 0)
        var row = FileEntry(url: url, name: url.lastPathComponent, kind: .directory)
        row.recordListedIdentity(facts)
        return row
    }
    let engine = fixture.engine()
    let initial = try await engine.observeICloudTextCopyFolder(root, admitting: admitted)
    #expect(initial.isAdjacent(child) && !initial.isAdjacent(outside) && !initial.isAdjacent(fixture.root))
    let excludedRow = try listedDirectory(excluded)
    #expect(try await engine.observeNeighboringICloudTextCopyFolder(excluded, from: initial,
        matching: excludedRow, admitting: admitted) == nil)
    let staleRow = try listedDirectory(child)
    try fs.moveItem(at: child, to: parkedChild)
    try fs.createDirectory(at: child, withIntermediateDirectories: false)
    await #expect(throws: FileOperationFailure.destinationChanged) {
        _ = try await engine.observeNeighboringICloudTextCopyFolder(child, from: initial, matching: staleRow, admitting: admitted)
    }
    let childRow = try listedDirectory(child)
    let related = try await engine.observeNeighboringICloudTextCopyFolder(child, from: initial, matching: childRow, admitting: admitted)
    let checked = try #require(related)
    #expect(checked.url == child && checked.rootURL == root && checked.isAdjacent(root))
    #expect(try await engine.observeNeighboringICloudTextCopyFolder(root, from: checked, admitting: admitted)?.url == root)
    try await engine.revalidateICloudTextCopyFolder(checked, admitting: admitted)
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.revalidateICloudTextCopyFolder(checked, admitting: { $0 == root })
    }
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await fixture.engine().revalidateICloudTextCopyFolder(checked, admitting: admitted)
    }
    let created = try await engine.prepareICloudFolder(in: checked, name: "Generated child folder", admitting: admitted)
    guard case .createdLocally(let result, false) = try await engine.publishICloudTextCopy(created, admitting: admitted) else {
        Issue.record("The bound child did not admit a new generated folder"); return
    }
    #expect(result.destination.deletingLastPathComponent() == child)

    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, _ in
        let fs = FileManager.default
        try fs.moveItem(at: root, to: parked)
        try fs.createDirectory(at: root, withIntermediateDirectories: false)
        try fs.moveItem(at: parked.appendingPathComponent("Child", isDirectory: true), to: child)
    }
    let guarded = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let guardedRoot = try await guarded.observeICloudTextCopyFolder(root, admitting: admitted)
    let rememberedChild = try await guarded.observeNeighboringICloudTextCopyFolder(child, from: guardedRoot,
                                                                                  matching: childRow, admitting: admitted)
    let stale = try await guarded.prepareICloudFolder(in: #require(rememberedChild), name: "Refused after root replacement", admitting: admitted)
    await #expect(throws: FileOperationFailure.destinationChanged) { try await guarded.publishICloudTextCopy(stale, admitting: admitted) }
    await #expect(throws: FileOperationFailure.destinationChanged) {
        try await engine.revalidateICloudTextCopyFolder(checked, admitting: admitted)
    }
    #expect(!fs.fileExists(atPath: stale.destination.path) && fs.fileExists(atPath: result.destination.path))
    #expect(try await guarded.pendingICloudTextCopies().isEmpty)

    let reopened = try await engine.observeICloudTextCopyFolder(root, admitting: admitted)
    let current = try #require(try await engine.observeNeighboringICloudTextCopyFolder(child, from: reopened,
        matching: listedDirectory(child), admitting: admitted))
    let receiver = try #require(try await engine.observeNeighboringICloudTextCopyFolder(nested, from: current,
        matching: listedDirectory(nested), admitting: admitted))
    let source = try await engine.observeICloudLocalCopySource(fixture.file, excluding: [root], input: .previewFiles)
    let first = try await engine.prepareICloudLocalCopy(source, in: receiver, name: "Copied.txt", excluding: [root], admitting: admitted)
    guard case .createdLocally(let copied, false) = try await engine.publishICloudTextCopy(first, admitting: admitted)
    else { Issue.record("The exact nested receiver did not publish the generated file"); return }
    #expect(copied.destination.deletingLastPathComponent() == nested)
    #expect(try Data(contentsOf: copied.destination) == Data(contentsOf: fixture.file))
    let next = try await engine.prepareICloudLocalCopy(source, in: receiver, name: "Next.txt", excluding: [root], admitting: admitted)
    let formerParent = root.appendingPathComponent("Former Child", isDirectory: true)
    try fs.moveItem(at: child, to: formerParent)
    try fs.createDirectory(at: child, withIntermediateDirectories: false)
    try fs.moveItem(at: formerParent.appendingPathComponent(nested.lastPathComponent, isDirectory: true), to: nested)
    await #expect(throws: FileOperationFailure.destinationChanged) { try await engine.publishICloudTextCopy(next, admitting: admitted) }
    #expect(!fs.fileExists(atPath: next.destination.path) && fs.fileExists(atPath: copied.destination.path))
    #expect(try await engine.pendingICloudTextCopies().isEmpty)
}

@Test func iCloudLocalTextCopyPreservesEncodingAndRefusesAReplacedSource() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let folder = fixture.root.appendingPathComponent("Generated cloud folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let original = Data([0xef, 0xbb, 0xbf]) + Data("Generated source 🧭\r\nOne more line.\r\n".utf8)
    try original.write(to: fixture.file)
    let sourceFolder = fixture.file.deletingLastPathComponent()
    let admitted: ICloudTextCopyFolder.NativeAdmission = { $0.path == folder.path }
    let engine = fixture.engine()
    let checked = try await engine.observeICloudTextCopyFolder(folder, admitting: admitted)
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.observeICloudLocalCopySource(fixture.file, excluding: [sourceFolder])
    }
    let dragged = try await engine.observeSelection([fixture.file])
    let listed = try iCloudRenameTestRow(fixture.file)
    let source = try await engine.observeICloudLocalCopySource(fixture.file, excluding: [], matching: dragged,
        listedRow: listed, input: .previewFiles)
    #expect(source.byteCount == original.count && source.name == fixture.file.lastPathComponent)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await engine.prepareICloudLocalCopy(source, in: checked, name: "Excluded.txt", excluding: [sourceFolder], admitting: admitted)
    }
    let plan = try await engine.prepareICloudLocalCopy(source, in: checked, name: "Checked.txt", excluding: [], admitting: admitted)
    guard case .createdLocally(let copy, false) = try await engine.publishICloudTextCopy(plan, admitting: admitted) else {
        Issue.record("The validated source did not publish a new copy"); return
    }
    #expect(try Data(contentsOf: copy.destination) == original)
    #expect(try Data(contentsOf: fixture.file) == original)

    let parked = fixture.root.appendingPathComponent("Retained original.txt")
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, _ in
        try FileManager.default.moveItem(at: fixture.file, to: parked)
        try original.write(to: fixture.file, options: .withoutOverwriting)
    }
    let rejected = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let admittedFolder = try await rejected.observeICloudTextCopyFolder(folder, admitting: admitted)
    let chosenSource = try await rejected.observeICloudLocalCopySource(fixture.file, excluding: [])
    let attempted = try await rejected.prepareICloudLocalCopy(chosenSource, in: admittedFolder, name: "Refused.txt",
        excluding: [], admitting: admitted)
    await #expect(throws: FileOperationFailure.sourceChanged) { try await rejected.publishICloudTextCopy(attempted, admitting: admitted) }
    #expect(!FileManager.default.fileExists(atPath: attempted.destination.path))
    #expect(try Data(contentsOf: parked) == original)
    #expect(try Data(contentsOf: fixture.file) == original)
    #expect(try await rejected.pendingICloudTextCopies().isEmpty)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await engine.observeICloudLocalCopySource(fixture.file, excluding: [], matching: dragged)
    }
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await engine.observeICloudLocalCopySource(fixture.file, excluding: [], listedRow: listed)
    }
    let relisted = try iCloudRenameTestRow(fixture.file)
    let replacement = try await engine.observeICloudLocalCopySource(fixture.file, excluding: [], listedRow: relisted)
    #expect(replacement.byteCount == original.count)
}

@Test(arguments: [false, true])
func iCloudLocalCopyGroupChecksEveryNameAndKeepsEarlierVerifiedOutputs(lateConflict: Bool) async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let folder = fixture.root.appendingPathComponent("Generated cloud folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let other = fixture.file.deletingLastPathComponent().appendingPathComponent("Other.png")
    let last = fixture.file.deletingLastPathComponent().appendingPathComponent("Last.txt")
    let otherBytes = try #require(Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII="))
    let lastBytes = Data("Last selected text.\n".utf8)
    try otherBytes.write(to: other, options: .withoutOverwriting)
    try lastBytes.write(to: last, options: .withoutOverwriting)
    let engine = fixture.engine()
    let admission: ICloudTextCopyFolder.NativeAdmission = { $0.path == folder.path }
    let chosen = try await engine.observeICloudTextCopyFolder(folder, admitting: admission)
    if !lateConflict {
        let tooLarge = other.deletingLastPathComponent().appendingPathComponent("Large.png")
        try otherBytes.write(to: tooLarge, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: tooLarge)
        try handle.truncate(atOffset: UInt64(TextDocumentValue.maximumBytes + 1))
        try handle.close()
        await #expect(throws: FileOperationFailure.unsupported) {
            try await engine.observeICloudLocalCopySource(tooLarge, excluding: [], asGroupMember: true, input: .previewFiles)
        }
    }
    let urls = [fixture.file, other, last]
    let captured = try await engine.observeSelection(urls)
    var sources: [ICloudLocalCopySource] = []
    for url in urls {
        let source = try await engine.observeICloudLocalCopySource(url, excluding: [], matching: captured,
            asGroupMember: true, input: .previewFiles)
        sources.append(source)
    }
    let reviewed = sources
    await #expect(throws: FileOperationFailure.conflict) {
        try await engine.prepareICloudLocalCopyGroup([reviewed[0], reviewed[0]], in: chosen, excluding: [], admitting: admission)
    }
    let outputs = urls.map { folder.appendingPathComponent($0.lastPathComponent) }
    let occupied = Data("Existing generated name.\n".utf8)
    try occupied.write(to: outputs[1], options: .withoutOverwriting)
    await #expect(throws: FileOperationFailure.conflict) {
        try await engine.prepareICloudLocalCopyGroup(reviewed, in: chosen, excluding: [], admitting: admission)
    }
    #expect(!FileManager.default.fileExists(atPath: outputs[0].path))
    #expect(try Data(contentsOf: outputs[1]) == occupied)
    try FileManager.default.removeItem(at: outputs[1])
    let plans = try await engine.prepareICloudLocalCopyGroup(reviewed, in: chosen, excluding: [], admitting: admission)
    #expect(plans.map(\.destination) == outputs)
    guard case .createdLocally(let first, false) = try await engine.publishICloudTextCopy(plans[0], admitting: admission) else {
        Issue.record("The first reviewed file was not verified"); return
    }
    #expect(first.destination == outputs[0])
    #expect(try Data(contentsOf: outputs[0]) == fixture.original)
    if lateConflict {
        try occupied.write(to: outputs[1], options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) { try await engine.publishICloudTextCopy(plans[1], admitting: admission) }
        #expect(try Data(contentsOf: outputs[1]) == occupied)
        #expect(!FileManager.default.fileExists(atPath: outputs[2].path))
    } else {
        for (plan, expected) in zip(plans.dropFirst(), [otherBytes, lastBytes]) {
            guard case .createdLocally(let copy, false) = try await engine.publishICloudTextCopy(plan, admitting: admission) else {
                Issue.record("Another reviewed copy was not verified"); return
            }
            #expect(try Data(contentsOf: copy.destination) == expected)
        }
    }
    #expect(try await engine.pendingICloudTextCopies().isEmpty)
    #expect(try urls.map { try Data(contentsOf: $0) } == [fixture.original, otherBytes, lastBytes])
}

@Test(arguments: [false, true], [false, true])
func iCloudDocumentCopyChecksExactDataAndColdPermissions(interrupted: Bool, larger: Bool) async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let fileExtension = larger ? "docx" : "png"
    let source = fixture.file.deletingLastPathComponent().appendingPathComponent("Generated." + fileExtension)
    var contents = try #require(Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII="))
    if larger {
        // Exercise distinct data on either side of the former cap and at the
        // final partial chunk. The copy treats this fixture as opaque bytes.
        contents.append(Data(repeating: 0x79, count: 16 << 20))
        contents.append(Data(0...127))
    }
    try contents.write(to: source, options: .withoutOverwriting)
    let destination = fixture.root.appendingPathComponent("Destination", isDirectory: true)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    let admitted: ICloudTextCopyFolder.NativeAdmission = { $0.path == destination.path }
    var hooks = RecoveryHooks()
    if interrupted {
        hooks.textEditor.boundary = { stage, _ in
            if stage == "afterICloudCopyRename" { throw FileOperationFailure.ioFailure }
        }
    }
    let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let target = try await engine.observeICloudTextCopyFolder(destination, admitting: admitted)
    if larger {
        await #expect(throws: FileOperationFailure.unsupported) {
            try await engine.observeICloudLocalCopySource(source, excluding: [], input: .previewFiles)
        }
    }
    let selection = try await engine.observeICloudLocalCopySource(source, excluding: [], input: larger ? .standard : .previewFiles)
    #expect(selection.byteCount == contents.count && selection.permitsFileExtension(in: "Copy." + fileExtension.uppercased()))
    if larger {
        await #expect(throws: FileOperationFailure.unsupported) {
            try await engine.observeICloudLocalCopySource(source, excluding: [], asGroupMember: true)
        }
        let text = try await engine.observeICloudLocalCopySource(fixture.file, excluding: [])
        await #expect(throws: FileOperationFailure.unsupported) {
            try await engine.prepareICloudLocalCopyGroup([selection, text], in: target, excluding: [], admitting: admitted)
        }
    }
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await engine.prepareICloudLocalCopy(selection, in: target, name: "Copy.jpg", excluding: [], admitting: admitted)
    }
    let plan = try await engine.prepareICloudLocalCopy(selection, in: target, name: "Copy." + fileExtension, excluding: [], admitting: admitted)
    let progress = Mutex([(Int, Int)]())
    let output = try await engine.publishICloudTextCopy(plan, admitting: admitted, reportingStagedBytes: { completed, total in
        progress.withLock { $0.append((completed, total)) }
    })
    let reports = progress.withLock { $0 }
    let quantum = 1 << 20
    #expect(reports.count == (contents.count + quantum - 1) / quantum)
    #expect(reports.last?.0 == contents.count && reports.allSatisfy { $0.1 == contents.count })
    #expect(zip(reports, reports.dropFirst()).allSatisfy { $0.0.0 < $0.1.0 })
    #expect(try Data(contentsOf: plan.destination) == contents && Data(contentsOf: source) == contents)
    if interrupted {
        guard case .needsReview(let intended) = output, intended == plan.destination else {
            Issue.record("The interrupted document copy lost the review result")
            return
        }
        let cold = fixture.engine()
        let folder = try await cold.observeICloudTextCopyFolder(destination, admitting: admitted)
        let pending = try #require(await cold.pendingICloudTextCopies().first)
        #expect(chmod(plan.destination.path, 0o700) == 0)
        await #expect(throws: FileOperationFailure.copyMetadataMismatch) {
            try await cold.verifyICloudTextCopy(pending.id, in: folder, admitting: admitted)
        }
        #expect(chmod(plan.destination.path, 0o600) == 0)
        if larger {
            let handle = try FileHandle(forWritingTo: plan.destination)
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(contents.count - 1))
            try handle.write(contentsOf: Data([0xA3]))
            await #expect(throws: FileOperationFailure.copyContentMismatch) {
                try await cold.verifyICloudTextCopy(pending.id, in: folder, admitting: admitted)
            }
            try handle.seek(toOffset: UInt64(contents.count - 1))
            try handle.write(contentsOf: contents.suffix(1))
        }
        #expect(try await cold.verifyICloudTextCopy(pending.id, in: folder, admitting: admitted) == plan.destination)
        #expect(try await cold.pendingICloudTextCopies().isEmpty)
    } else {
        guard case .createdLocally(let receipt, false) = output else {
            Issue.record("The exact document did not publish as a private new copy")
            return
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: receipt.destination.path)
        #expect(receipt.destination == plan.destination && attributes[.posixPermissions] as? Int == 0o600)
    }
}

@Test func iCloudLocalCopyKeepsDistinctTextAndDocumentSizeLimits() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let folder = fixture.file.deletingLastPathComponent()
    let zip = folder.appendingPathComponent("Generated.ZIP")
    let zipBytes = Data([0x50, 0x4b, 0x05, 0x06]) + Data(repeating: 0, count: 18)
    try zipBytes.write(to: zip, options: .withoutOverwriting)
    let engine = fixture.engine()
    let zipSelection = try await engine.observeICloudLocalCopySource(zip, excluding: [], asGroupMember: true)
    #expect(zipSelection.byteCount == zipBytes.count && zipSelection.permitsFileExtension(in: "Copy.zip"))
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.observeICloudLocalCopySource(zip, excluding: [], asGroupMember: true, input: .previewFiles)
    }
    #expect(try !ICloudResidentCopySelection.supports(iCloudRenameTestRow(zip)))
    let document = folder.appendingPathComponent("Generated.pdf")
    try Data().write(to: document, options: .withoutOverwriting)
    let file = try FileHandle(forWritingTo: document)
    defer { try? file.close() }
    try file.truncate(atOffset: UInt64(ICloudLocalCopySource.maximumDocumentBytes) + 1)
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.observeICloudLocalCopySource(document, excluding: [])
    }
    let text = try FileHandle(forWritingTo: fixture.file)
    defer { try? text.close() }
    try text.truncate(atOffset: UInt64(TextDocumentValue.maximumBytes) + 1)
    await #expect(throws: FileOperationFailure.unsupported) {
        try await engine.observeICloudLocalCopySource(fixture.file, excluding: [])
    }
}

@Test func iCloudDocumentCopyRefusesProtectedSourcesBeforePublication() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let parent = fixture.file.deletingLastPathComponent()
    let source = parent.appendingPathComponent("Generated.pdf")
    let output = "Refused.pdf"
    let contents = Data([0x25, 0x50, 0x44, 0x46, 0x2d, 0xff])
    try contents.write(to: source, options: .withoutOverwriting)
    let admitted: ICloudTextCopyFolder.NativeAdmission = { $0.path == parent.path }
    let engine = fixture.engine()
    #expect(chmod(source.path, 0o700) == 0)
    await #expect(throws: FileOperationFailure.unsupported) { try await engine.observeICloudLocalCopySource(source, excluding: []) }
    #expect(chmod(source.path, 0o600) == 0)
    var hooks = RecoveryHooks()
    hooks.beforeExclusiveRename = { _, _ in
        let data = Data("generated attribute".utf8)
        let added = data.withUnsafeBytes { setxattr(source.path, "com.traverse.generated", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
        guard added == 0 else { throw FileOperationFailure.ioFailure }
    }
    let writer = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let folder = try await writer.observeICloudTextCopyFolder(parent, admitting: admitted)
    let selection = try await writer.observeICloudLocalCopySource(source, excluding: [])
    let plan = try await writer.prepareICloudLocalCopy(selection, in: folder, name: output, excluding: [], admitting: admitted)
    await #expect(throws: FileOperationFailure.sourceChanged) { try await writer.publishICloudTextCopy(plan, admitting: admitted) }
    await #expect(throws: FileOperationFailure.unsupported) { try await engine.observeICloudLocalCopySource(source, excluding: []) }
    #expect(!FileManager.default.fileExists(atPath: plan.destination.path))
    #expect(try Data(contentsOf: source) == contents)
    #expect(try await writer.pendingICloudTextCopies().isEmpty)
}

@Test(arguments: [false, true])
func iCloudTextCopySeparatesPublicationFromPrivateRetirement(atomicRetirementCompleted: Bool) async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    let folder = fixture.file.deletingLastPathComponent()
    let draft = try TextDocumentValue.original(Data("Generated copy with a pending local record\n".utf8))
    let admitted: ICloudTextCopyFolder.NativeAdmission = { $0.path.utf8.elementsEqual(folder.path.utf8) }
    let boundary = atomicRetirementCompleted ? "afterICloudCopyRetirement" : "beforeICloudCopyRetirement"
    var hooks = RecoveryHooks()
    hooks.textEditor.boundary = { step, _ in
        if step == boundary { throw FileOperationFailure.ioFailure }
    }
    let writer = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
    let target = try await writer.observeICloudTextCopyFolder(folder, admitting: admitted)
    let plan = try await writer.prepareICloudTextCopy(draft, in: target, name: "Local Record.txt", admitting: admitted)
    guard case .createdLocally(let publication, true) = try await writer.publishICloudTextCopy(plan, admitting: admitted) else {
        Issue.record("A local file was verified before private cleanup failed")
        return
    }
    let cold = fixture.engine()
    let reviews = try await cold.pendingICloudTextCopies()
    let review = try #require(reviews.first)
    #expect(reviews.count == 1)
    #expect(review.state == (atomicRetirementCompleted ? .retired : .locallyVerified))
    try await cold.clearICloudTextCopyRecord(review)
    #expect(try await cold.pendingICloudTextCopies().isEmpty)
    #expect(try Data(contentsOf: publication.destination) == draft.encoded)
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
}

@Suite(.serialized) struct TextRetirementFingerprintDiagnosticsTests {
    private final class Observations: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [OperationDiagnosticStage] = []
        func append(_ value: OperationDiagnosticStage) { lock.withLock { values.append(value) } }
        var snapshot: [OperationDiagnosticStage] { lock.withLock { values } }
    }

    @Test func generatedDirectoryMetadataChangeStaysUnconfirmedAndNamesItsFamily() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        try await fixture.upgrade()
        let returned = fixture.root.appendingPathComponent("returned", isDirectory: true)
        try FileManager.default.createDirectory(at: returned, withIntermediateDirectories: false)
        let ordinary = fixture.engine()
        let opened = try await ordinary.readLocalTextDocument(at: fixture.file)
        let save = try await ordinary.prepareLocalTextSave(from: opened.token,
            bytes: Data("Generated retirement diagnostic edit\n".utf8), generation: UUID())
        guard case .saved(let receipt) = await ordinary.performLocalTextSave(save), let id = receipt.recordID else {
            Issue.record("Generated text Save did not commit"); return
        }
        let documentBefore = try Data(contentsOf: fixture.file)
        var hooks = RecoveryHooks()
        hooks.retentionTrash = { source in
            let from = try DirectoryAnchor(source.deletingLastPathComponent(), resolve: false)
            let to = try DirectoryAnchor(returned, resolve: false)
            try exclusiveRename(from: from.fd, name: source.lastPathComponent,
                to: to.fd, name: source.lastPathComponent)
            return returned.appendingPathComponent(source.lastPathComponent, isDirectory: true)
        }
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            provenance: Data("Generated directory provenance drift \(UUID().uuidString)".utf8))
        let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks, protecting: [fixture.state])
        let plan = try await engine.prepareLocalTextRetirement(recordID: id)
        let observed = Observations()
        FileOperationDiagnostics.install { if $0.jobID == id { observed.append($0) } }
        defer { FileOperationDiagnostics.install(nil) }
        let result = await engine.performLocalTextRetirement(plan)
        #expect(result.status == .failed(.recoveryUncertain))
        #expect(result.retention == .pending && result.undoEnded == true)
        #expect(try Data(contentsOf: fixture.file) == documentBefore)
        let target = returned.appendingPathComponent(plan.review.areas[0].url.lastPathComponent, isDirectory: true)
        #expect(FileManager.default.fileExists(atPath: target.path))
        let findings = observed.snapshot.filter { $0.checkpoint == .nativeTrashFingerprint && $0.recordID == id }
        #expect(findings.count == 1)
        if case .complete(let changed, _) = findings.first?.nativeTrashFinding {
            #expect(changed.contains(.provenance))
        } else { Issue.record("Native Trash mismatch lacked a complete family finding") }
    }
}

@Suite(.serialized) struct TextRetirementRootMetadataV4Tests {
    private enum PreviousReaderEvent: Codable {
        case retirementIntent(TextRetirementIntentV3)
        case retirementReturned(URL)
        case retirementConfirmed(VerifiedTree)
    }

    private func saved(_ fixture: TextIdentityFixture) async throws -> UUID {
        try await fixture.upgrade()
        let engine = fixture.engine()
        let opened = try await engine.readLocalTextDocument(at: fixture.file)
        let save = try await engine.prepareLocalTextSave(from: opened.token,
            bytes: Data("Generated V4 retirement edit\n".utf8), generation: UUID())
        guard case .saved(let receipt) = await engine.performLocalTextSave(save), let id = receipt.recordID else {
            throw FileOperationFailure.recoveryUncertain
        }
        return id
    }

    private func moveHook(_ destination: URL, mutate: (@Sendable (URL) throws -> Void)? = nil)
        -> @Sendable (URL) throws -> URL {
        { source in
            let from = try DirectoryAnchor(source.deletingLastPathComponent(), resolve: false)
            let to = try DirectoryAnchor(destination, resolve: false)
            try exclusiveRename(from: from.fd, name: source.lastPathComponent,
                                to: to.fd, name: source.lastPathComponent)
            let target = destination.appendingPathComponent(source.lastPathComponent, isDirectory: true)
            try mutate?(target)
            return target
        }
    }

    private func nativeDirectoryEngine(_ fixture: TextIdentityFixture, hooks: RecoveryHooks = RecoveryHooks())
        -> RecoverableFileOperations {
        RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks,
            protecting: [fixture.state], nativeTrashPolicy: .regularFilesAndDirectories,
            localTextRetirementPolicy: .nativeDirectoryV12)
    }

    private static func child(_ root: URL) throws -> URL {
        let contents = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let attempt = try #require(contents.first { $0.lastPathComponent != ".traverse-text-owner" })
        return attempt.appendingPathComponent("before")
    }

    @Test func rootOnlyNativeMetadataConfirmsDurablyAndOlderEventReaderRefusesIntent() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let beforeBody = try Data(contentsOf: fixture.file)
        let returned = fixture.root.appendingPathComponent("returned", isDirectory: true)
        try FileManager.default.createDirectory(at: returned, withIntermediateDirectories: false)
        var hooks = RecoveryHooks()
        hooks.retentionTrash = moveHook(returned)
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            quarantine: Data("0083;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
            osAccess: Data(repeating: 0x5A, count: 72))
        let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks,
                                               protecting: [fixture.state])
        let plan = try await engine.prepareLocalTextRetirement(recordID: id)
        let beforeFamilies = NativeTrashFamilyCollector()
        #expect(plan.tree.matches(try verifiedTree(plan.review.areas[0].url,
            cancellation: OperationCancellation(), nativeTrashFamilyCollector: beforeFamilies)))
        let result = await engine.performLocalTextRetirement(plan)
        #expect(result.status == .succeeded)
        #expect(result.retention == .retired && result.undoEnded == true)
        #expect(try Data(contentsOf: fixture.file) == beforeBody)
        let record = try OperationJournal(fixture.history).textRecordV2(id)
        #expect(try record.project().retirementConfirmed)
        guard let intent = record.events.first(where: { if case .retirementIntentRootMetadataV4 = $0 { return true }; return false }),
              let confirmation = record.events.last else { Issue.record("V4 retirement events missing"); return }
        #expect((try? JSONDecoder().decode(PreviousReaderEvent.self, from: textEncoded(intent))) == nil)
        if case .retirementConfirmedRootMetadataV4(let value) = confirmation {
            #expect(value.rootMetadata != nil)
            #expect(value.returned == result.knownLocations.last)
            if let proof = value.rootMetadata {
                var encoded = try #require(JSONSerialization.jsonObject(with: textEncoded(proof)) as? [String: Any])
                encoded["afterDescendantIdentity"] = Data(repeating: 0, count: 32).base64EncodedString()
                let forged = try JSONDecoder().decode(NativeTrashRootMetadataProofV4.self,
                    from: JSONSerialization.data(withJSONObject: encoded))
                let prefix = TextRevisionRecordV2(manifest: record.manifest, events: Array(record.events.dropLast()))
                #expect(throws: FileOperationFailure.recoveryUncertain) {
                    _ = try prefix.appending(.retirementConfirmedRootMetadataV4(.init(
                        returned: value.returned, after: value.after, rootMetadata: forged)))
                }
            }
            let families = try #require(beforeFamilies.snapshot())
            #expect(throws: FileOperationFailure.recoveryUncertain) {
                _ = try engine.verifyNativeTrashResult(value.returned, before: plan.tree,
                    cancellation: OperationCancellation(), beforeFamilies: families)
            }
            #expect(throws: FileOperationFailure.recoveryUncertain) {
                _ = try engine.verifyNativeTrashResult(value.returned, before: plan.tree,
                    cancellation: OperationCancellation(), beforeFamilies: families,
                    ordinaryMode: .ordinaryRegularFileNativeMetadata)
            }
        } else { Issue.record("V4 confirmation missing") }
    }

    @Test func nativeDirectoryV5NeedsItsOwnPolicyAtPrepareAndPerform() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let explicitlyHeld = RecoverableFileOperations(journalDirectory: fixture.history,
            protecting: [fixture.state], nativeTrashPolicy: .existingVerifiedPaths,
            localTextRetirementPolicy: .held)
        await #expect(throws: FileOperationFailure.unsupported) {
            try await explicitlyHeld.prepareLocalTextRetirement(recordID: id)
        }
        let narrowTrashOnly = RecoverableFileOperations(journalDirectory: fixture.history,
            protecting: [fixture.state], nativeTrashPolicy: .regularFilesAndDirectories)
        await #expect(throws: FileOperationFailure.unsupported) {
            try await narrowTrashOnly.prepareLocalTextRetirement(recordID: id)
        }
        let v5 = nativeDirectoryEngine(fixture)
        let plan = try await v5.prepareLocalTextRetirement(recordID: id)
        let refused = await narrowTrashOnly.performLocalTextRetirement(plan)
        #expect(refused.status == .failed(.unsupported))
        #expect(try OperationJournal(fixture.history).textRecordV2(id).project().retirement == nil)
    }

    @Test func nativeDirectoryV5DoesNotUpgradeAnOlderPendingIntent() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        final class NativeCallTrap: @unchecked Sendable {
            private let lock = NSLock()
            private var count = 0
            func record() { lock.withLock { count += 1 } }
            var calls: Int { lock.withLock { count } }
        }
        let trap = NativeCallTrap()
        var hooks = RecoveryHooks()
        hooks.textEditor.boundary = { stage, _ in
            if stage == "beforeRetirementNative" { throw FileOperationFailure.ioFailure }
        }
        hooks.retentionTrash = { _ in
            trap.record()
            throw FileOperationFailure.ioFailure
        }
        let legacy = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks,
            protecting: [fixture.state])
        let plan = try await legacy.prepareLocalTextRetirement(recordID: id)
        let documentBefore = try Data(contentsOf: fixture.file)
        let result = await legacy.performLocalTextRetirement(plan)
        #expect(result.status == .failed(.recoveryUncertain))
        #expect(result.retention == .pending && result.undoEnded == true)
        #expect(trap.calls == 0)
        let pending = try OperationJournal(fixture.history).textRecordV2(id)
        let state = try pending.project()
        #expect(state.retirementRootMetadataV4 && !state.retirementNativeDirectoryV5)
        #expect(state.retirement != nil && state.retirementTarget == nil && !state.retirementConfirmed)
        #expect(plan.tree.matches(try verifiedTree(plan.review.areas[0].url,
            cancellation: OperationCancellation())))
        #expect(try Data(contentsOf: fixture.file) == documentBefore)
        await #expect(throws: FileOperationFailure.recoveryUncertain) {
            try await nativeDirectoryEngine(fixture).prepareLocalTextRetirement(recordID: id)
        }
        let after = try OperationJournal(fixture.history).textRecordV2(id)
        #expect(after == pending)
        #expect(plan.tree.matches(try verifiedTree(plan.review.areas[0].url,
            cancellation: OperationCancellation())))
        #expect(try Data(contentsOf: fixture.file) == documentBefore)
    }

    @Test func nativeDirectoryV5ConfirmsRootMarkChangeWithoutOSAccessChange() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let documentBefore = try Data(contentsOf: fixture.file)
        let returned = fixture.root.appendingPathComponent("returned", isDirectory: true)
        try FileManager.default.createDirectory(at: returned, withIntermediateDirectories: false)
        var hooks = RecoveryHooks()
        hooks.retentionTrash = moveHook(returned)
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000002".utf8))
        let engine = nativeDirectoryEngine(fixture, hooks: hooks)
        let plan = try await engine.prepareLocalTextRetirement(recordID: id)
        let result = await engine.performLocalTextRetirement(plan)
        #expect(result.status == .succeeded)
        #expect(result.retention == .retired && result.undoEnded == true)
        #expect(try Data(contentsOf: fixture.file) == documentBefore)
        let record = try OperationJournal(fixture.history).textRecordV2(id)
        #expect(try record.project().retirementConfirmed)
        guard let intent = record.events.first(where: {
            if case .retirementIntentNativeDirectoryV5 = $0 { return true }; return false
        }), let event = record.events.last,
              case .retirementConfirmedNativeDirectoryV5(let confirmation) = event,
              let proof = confirmation.rootMetadata else {
            Issue.record("V5 retirement events or root proof missing"); return
        }
        #expect((try? JSONDecoder().decode(PreviousReaderEvent.self, from: textEncoded(intent))) == nil)
        #expect(proof.validatesNativeDirectoryV12(before: plan.tree, after: confirmation.after))
        #expect(!proof.validates(before: plan.tree, after: confirmation.after))
        #expect(proof.beforeOSAccess == proof.afterOSAccess)
        #expect(confirmation.descendantIdentity == .some(proof.afterDescendantIdentity))
        let prefix = TextRevisionRecordV2(manifest: record.manifest, events: Array(record.events.dropLast()))
        #expect(throws: FileOperationFailure.recoveryUncertain) {
            _ = try prefix.appending(.retirementConfirmedNativeDirectoryV5(.init(
                returned: confirmation.returned, after: confirmation.after, rootMetadata: proof,
                descendantIdentity: Data(repeating: 0, count: 32))))
        }
        #expect(throws: FileOperationFailure.recoveryUncertain) {
            _ = try prefix.appending(.retirementConfirmedNativeDirectoryV5(.init(
                returned: confirmation.returned, after: confirmation.after, rootMetadata: proof,
                descendantIdentity: nil)))
        }
    }

    @Test func nativeDirectoryV5ConfirmsExactGeneratedRenameWithoutRootProof() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let returned = fixture.root.appendingPathComponent("returned", isDirectory: true)
        try FileManager.default.createDirectory(at: returned, withIntermediateDirectories: false)
        var hooks = RecoveryHooks()
        hooks.retentionTrash = moveHook(returned)
        let engine = nativeDirectoryEngine(fixture, hooks: hooks)
        let plan = try await engine.prepareLocalTextRetirement(recordID: id)
        let result = await engine.performLocalTextRetirement(plan)
        #expect(result.status == .succeeded)
        let record = try OperationJournal(fixture.history).textRecordV2(id)
        #expect(try record.project().retirementConfirmed)
        guard let event = record.events.last,
              case .retirementConfirmedNativeDirectoryV5(let confirmation) = event else {
            Issue.record("V5 exact rename confirmation missing"); return
        }
        #expect(confirmation.rootMetadata == nil)
        #expect(confirmation.descendantIdentity == nil)
        #expect(plan.tree.matchesNativeTrashTransition(confirmation.after))
        let prefix = TextRevisionRecordV2(manifest: record.manifest, events: Array(record.events.dropLast()))
        #expect(throws: FileOperationFailure.recoveryUncertain) {
            _ = try prefix.appending(.retirementConfirmedNativeDirectoryV5(.init(
                returned: confirmation.returned, after: confirmation.after, rootMetadata: nil,
                descendantIdentity: Data(repeating: 0x5A, count: 32))))
        }
    }

    @Test func nativeDirectoryV5KeepsProjectedAndRawReturnedURLAliases() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let documentBefore = try Data(contentsOf: fixture.file)
        let returned = fixture.root.appendingPathComponent("returned", isDirectory: true)
        try FileManager.default.createDirectory(at: returned, withIntermediateDirectories: false)
        let move = moveHook(returned)
        var hooks = RecoveryHooks()
        hooks.retentionTrash = { source in
            let moved = try move(source)
            return URL(fileURLWithPath: moved.path, isDirectory: false)
        }
        let engine = nativeDirectoryEngine(fixture, hooks: hooks)
        let plan = try await engine.prepareLocalTextRetirement(recordID: id)
        let result = await engine.performLocalTextRetirement(plan)
        #expect(result.status == .succeeded && result.retention == .retired && result.undoEnded == true)
        #expect(result.knownLocations.count == 3)
        if result.knownLocations.count == 3 {
            #expect(result.knownLocations[0] == plan.review.areas[0].url)
            #expect(result.knownLocations[1].path == result.knownLocations[2].path)
            #expect(result.knownLocations[1] != result.knownLocations[2])
        }
        #expect(result.unconfirmedReportedLocations.isEmpty)
        #expect(try Data(contentsOf: fixture.file) == documentBefore)
        let inspection = try await engine.inspectLocalTextRevision(recordID: id)
        #expect(inspection.metadataIsDurable && !inspection.canUndo
            && inspection.undoDisposition == .endedByRetirement)
    }

    @Test func nativeDirectoryV5ChangedDescendantStaysPending() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let returned = fixture.root.appendingPathComponent("returned", isDirectory: true)
        try FileManager.default.createDirectory(at: returned, withIntermediateDirectories: false)
        var hooks = RecoveryHooks()
        hooks.retentionTrash = moveHook(returned, mutate: { target in
            let child = try Self.child(target)
            let descriptor = open(child.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { throw FileOperationFailure.ioFailure }
            defer { close(descriptor) }
            let byte: [UInt8] = [0x58]
            guard write(descriptor, byte, 1) == 1, fsync(descriptor) == 0 else {
                throw FileOperationFailure.ioFailure
            }
        })
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000002".utf8))
        let engine = nativeDirectoryEngine(fixture, hooks: hooks)
        let plan = try await engine.prepareLocalTextRetirement(recordID: id)
        let result = await engine.performLocalTextRetirement(plan)
        #expect(result.status == .failed(.recoveryUncertain))
        #expect(result.retention == .pending && result.undoEnded == true)
        #expect(try !OperationJournal(fixture.history).textRecordV2(id).project().retirementConfirmed)
    }

    @Test func nativeDirectoryV5InterruptionAfterNativeStaysPending() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let returned = fixture.root.appendingPathComponent("returned", isDirectory: true)
        try FileManager.default.createDirectory(at: returned, withIntermediateDirectories: false)
        var hooks = RecoveryHooks()
        hooks.retentionTrash = moveHook(returned)
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            quarantine: Data("0082;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000002".utf8))
        hooks.textEditor.boundary = { stage, _ in
            if stage == "beforeRetirementSecondVerification" { throw CancellationError() }
        }
        let engine = nativeDirectoryEngine(fixture, hooks: hooks)
        let plan = try await engine.prepareLocalTextRetirement(recordID: id)
        let result = await engine.performLocalTextRetirement(plan)
        #expect(result.status == .failed(.recoveryUncertain))
        #expect(result.retention == .pending && result.undoEnded == true)
        #expect(try !OperationJournal(fixture.history).textRecordV2(id).project().retirementConfirmed)
    }

    @Test(arguments: ["descendant-quarantine", "descendant-access", "content", "identity"])
    func changedDescendantOrObjectCannotConfirm(_ variant: String) async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let returned = fixture.root.appendingPathComponent("returned", isDirectory: true)
        try FileManager.default.createDirectory(at: returned, withIntermediateDirectories: false)
        let mutation: @Sendable (URL) throws -> Void = { target in
            if variant == "identity" {
                try FileManager.default.moveItem(at: target, to: target.appendingPathExtension("original"))
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
                return
            }
            let child = try Self.child(target)
            if variant == "content" {
                let descriptor = open(child.path, O_WRONLY | O_APPEND | O_NOFOLLOW | O_CLOEXEC)
                guard descriptor >= 0 else { throw FileOperationFailure.ioFailure }
                defer { close(descriptor) }
                let byte: [UInt8] = [0x58]
                guard write(descriptor, byte, 1) == 1, fsync(descriptor) == 0 else {
                    throw FileOperationFailure.ioFailure
                }
                return
            }
            let name = variant == "descendant-access" ? "com.apple.macl" : CopySecurity.quarantineName
            let data = Data("Generated changed descendant attribute".utf8)
            let status = data.withUnsafeBytes { setxattr(child.path, name, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW) }
            guard status == 0 else { throw FileOperationFailure.ioFailure }
        }
        var hooks = RecoveryHooks()
        hooks.retentionTrash = moveHook(returned, mutate: mutation)
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            quarantine: Data("0083;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
            osAccess: Data(repeating: 0x5A, count: 72))
        let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks,
                                               protecting: [fixture.state])
        let plan = try await engine.prepareLocalTextRetirement(recordID: id)
        let result = await engine.performLocalTextRetirement(plan)
        let target = returned.appendingPathComponent(plan.review.areas[0].url.lastPathComponent, isDirectory: true)
        if variant == "identity" {
            #expect(FileManager.default.fileExists(atPath: target.appendingPathExtension("original").path))
            #expect(FileManager.default.fileExists(atPath: target.path))
        } else if variant == "content" {
            #expect(try Data(contentsOf: Self.child(target)).last == 0x58)
        } else {
            let attribute = variant == "descendant-access" ? "com.apple.macl" : CopySecurity.quarantineName
            #expect(getxattr(try Self.child(target).path, attribute,
                             nil, 0, 0, XATTR_NOFOLLOW) > 0)
        }
        #expect(result.status == .failed(.recoveryUncertain))
        #expect(result.retention == .pending && result.undoEnded == true)
        #expect(try !OperationJournal(fixture.history).textRecordV2(id).project().retirementConfirmed)
    }

    @Test func confirmationTagsCannotCrossTheIntentFence() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let plan = try await fixture.engine().prepareLocalTextRetirement(recordID: id)
        let record = try OperationJournal(fixture.history).textRecordV2(id)
        let intent = TextRetirementIntentV3(before: plan.tree, head: plan.head,
                                             headEpoch: plan.epochStamp?.epoch)
        let returned = fixture.root.appendingPathComponent("not-moved", isDirectory: true)
        let previous = try record.appending(.retirementIntent(intent)).appending(.retirementReturned(returned))
        let current = try record.appending(.retirementIntentRootMetadataV4(intent)).appending(.retirementReturned(returned))
        let nativeDirectory = try record.appending(.retirementIntentNativeDirectoryV5(intent))
            .appending(.retirementReturned(returned))
        let confirmation = TextRetirementConfirmationV4(returned: returned, after: plan.tree, rootMetadata: nil)
        let nativeConfirmation = TextRetirementConfirmationV5(returned: returned, after: plan.tree,
            rootMetadata: nil, descendantIdentity: nil)
        #expect(throws: FileOperationFailure.recoveryUncertain) {
            _ = try previous.appending(.retirementConfirmedRootMetadataV4(confirmation))
        }
        #expect(throws: FileOperationFailure.recoveryUncertain) {
            _ = try current.appending(.retirementConfirmed(plan.tree))
        }
        #expect(throws: FileOperationFailure.recoveryUncertain) {
            _ = try previous.appending(.retirementConfirmedNativeDirectoryV5(nativeConfirmation))
        }
        #expect(throws: FileOperationFailure.recoveryUncertain) {
            _ = try current.appending(.retirementConfirmedNativeDirectoryV5(nativeConfirmation))
        }
        #expect(throws: FileOperationFailure.recoveryUncertain) {
            _ = try nativeDirectory.appending(.retirementConfirmedRootMetadataV4(confirmation))
        }
        #expect(throws: FileOperationFailure.recoveryUncertain) {
            _ = try nativeDirectory.appending(.retirementConfirmed(plan.tree))
        }
    }

    @Test func changedBetweenFullWalksRemainsPending() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let returned = fixture.root.appendingPathComponent("returned", isDirectory: true)
        try FileManager.default.createDirectory(at: returned, withIntermediateDirectories: false)
        var hooks = RecoveryHooks()
        hooks.retentionTrash = moveHook(returned)
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            quarantine: Data("0083;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
            osAccess: Data(repeating: 0x5A, count: 72))
        hooks.textEditor.boundary = { stage, recordID in
            guard stage == "beforeRetirementSecondVerification" else { return }
            let target = returned.appendingPathComponent(".traverse-text-" + recordID.uuidString,
                                                        isDirectory: true)
            let data = Data("Generated second-walk change".utf8)
            let path = try Self.child(target)
            let status = data.withUnsafeBytes {
                setxattr(path.path, "com.traverse.generated-second-walk", $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
            }
            guard status == 0 else { throw FileOperationFailure.ioFailure }
        }
        let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks,
                                               protecting: [fixture.state])
        let plan = try await engine.prepareLocalTextRetirement(recordID: id)
        let result = await engine.performLocalTextRetirement(plan)
        #expect(result.status == .failed(.recoveryUncertain))
        #expect(result.retention == .pending && result.undoEnded == true)
        #expect(try !OperationJournal(fixture.history).textRecordV2(id).project().retirementConfirmed)
    }

    @Test func lostConfirmationAcknowledgementReadsBackTheCommittedReceipt() async throws {
        let fixture = try TextIdentityFixture(); defer { fixture.remove() }
        let id = try await saved(fixture)
        let returned = fixture.root.appendingPathComponent("returned", isDirectory: true)
        try FileManager.default.createDirectory(at: returned, withIntermediateDirectories: false)
        final class Counter: @unchecked Sendable {
            let lock = NSLock(); var commits = 0
            func failThird() throws { try lock.withLock {
                commits += 1
                if commits == 3 { throw FileOperationFailure.ioFailure }
            } }
        }
        let counter = Counter()
        var hooks = RecoveryHooks()
        hooks.retentionTrash = moveHook(returned)
        hooks.nativeTrashSyntheticRootMetadata = try NativeTrashSyntheticRootMetadata(
            quarantine: Data("0083;67000001;TraverseGenerated;00000000-0000-0000-0000-000000000001".utf8),
            osAccess: Data(repeating: 0x5A, count: 72))
        hooks.journalHooks.afterSaveCommit = { try counter.failThird() }
        let engine = RecoverableFileOperations(journalDirectory: fixture.history, hooks: hooks,
                                               protecting: [fixture.state])
        let plan = try await engine.prepareLocalTextRetirement(recordID: id)
        let result = await engine.performLocalTextRetirement(plan)
        #expect(result.status == .failed(.recoveryUncertain))
        #expect(result.retention == .retired && result.undoEnded == true)
        #expect(try OperationJournal(fixture.history).textRecordV2(id).project().retirementConfirmed)
    }
}

#endif

@Test func newTextHistoryUsesDescriptorVolumeAndCanSaveThenUndo() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine()
    let opened = try await engine.readLocalTextDocument(at: fixture.file)
    let edited = Data("Generated edit after save\n".utf8)
    let plan = try await engine.prepareLocalTextSave(from: opened.token, bytes: edited, generation: UUID())
    #expect(plan.manifestVersion == 4)
    let result = await engine.performLocalTextSave(plan)
    guard case .saved(let receipt) = result else { Issue.record("New text Save did not commit"); return }
    let id = try #require(receipt.recordID)
    let record = try OperationJournal(fixture.history).textRecordV2(id)
    let pinned = try TextPinnedFileV2(fixture.file)
    #expect(record.manifest.version == 4)
    #expect(record.manifest.persistentVolume == pinned.volumeBinding.uuid)
    #expect(record.manifest.slot == (try textRevisionSlotV4(target: fixture.file,
        parent: pinned.parent.identity, volume: pinned.volume)))
    #expect(try Data(contentsOf: fixture.file) == edited)
    #expect(await engine.undo(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
}

@Test func generatedTextRecoveryCopiesPublishBothVersionsAndRefuseChangedRetainedSource() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine()
    let opened = try await engine.readLocalTextDocument(at: fixture.file)
    let edited = Data("Generated recovery copy edit\n".utf8)
    let save = try await engine.prepareLocalTextSave(from: opened.token, bytes: edited, generation: UUID())
    guard case .saved(let receipt) = await engine.performLocalTextSave(save) else {
        Issue.record("Generated text Save did not commit"); return
    }
    let id = try #require(receipt.recordID)
    let provider = fixture.root.appendingPathComponent("CloudStorage", isDirectory: true)
    try FileManager.default.createDirectory(at: provider, withIntermediateDirectories: false)
    await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
        try await engine.prepareLocalTextRecoveryCopies(recordID: id, destinationDirectory: provider,
            beforeName: "before.txt", submittedName: "submitted.txt")
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: provider.path).isEmpty)
    let destination = fixture.root.appendingPathComponent("export", isDirectory: true)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
    let plan = try await engine.prepareLocalTextRecoveryCopies(recordID: id, destinationDirectory: destination,
        beforeName: "before.txt", submittedName: "submitted.txt")
    let cold = fixture.engine()
    let pair = try await cold.readLocalTextRevisionComparison(recordID: id, attemptID: plan.attemptID)
    #expect(pair.left.encoded == fixture.original && pair.right.encoded == edited)
    #expect(try await cold.inspectLocalTextRecoveryExports(recordID: id).isEmpty)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await cold.readLocalTextRevisionComparison(recordID: id, attemptID: UUID())
    }
    let result = await engine.performLocalTextRecoveryCopies(plan)
    #expect(result.status == .succeeded)
    #expect(result.outcomes.map(\.state) == [.verified, .verified])
    #expect(try Data(contentsOf: destination.appendingPathComponent("before.txt")) == fixture.original)
    #expect(try Data(contentsOf: destination.appendingPathComponent("submitted.txt")) == edited)
    let inspected = try await engine.inspectLocalTextRecoveryExports(recordID: id)
    #expect(inspected.count == 1)
    #expect(inspected.first?.outcomes.map(\.currentlyAvailable) == [true, true])

    let later = try await engine.prepareLocalTextRecoveryCopies(recordID: id, destinationDirectory: destination,
        beforeName: "later-before.txt", submittedName: "later-submitted.txt")
    try Data("Changed generated retained source\n".utf8).write(to: later.sources[0], options: .atomic)
    await #expect(throws: FileOperationFailure.recoveryUncertain) {
        try await cold.readLocalTextRevisionComparison(recordID: id, attemptID: later.attemptID)
    }
    #expect(try await cold.readLocalTextRevisionVersion(recordID: id, attemptID: later.attemptID, version: .submitted).encoded == edited)
    #expect(try Data(contentsOf: fixture.file) == edited)
    let refused = await engine.performLocalTextRecoveryCopies(later)
    #expect(refused.status != .succeeded)
    #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("later-before.txt").path))
    #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("later-submitted.txt").path))
}

@Test(arguments: [TextDocumentFormat.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian, .utf32BigEndian])
func unmarkedTextRefusesLeadingUFEFF(_ encoding: TextDocumentFormat.Encoding) throws {
    let text = "\u{FEFF}Generated text\n"
    let format = TextDocumentFormat(bom: false, lineEnding: .lf, encoding: encoding)
    #expect(try TextDocumentValue.edited(text, format: format).text.utf8.elementsEqual(text.utf8))
    #expect(throws: TextDocumentFailure.ambiguousLeadingByteOrderMark) {
        try TextDocumentValue.editedForSave(text, format: format)
    }
}

@Test func unmarkedUTF8PreservesInteriorUFEFF() throws {
    let text = "Generated \u{FEFF}text\n"
    let value = try TextDocumentValue.editedForSave(text, format: .init(bom: false, lineEnding: .lf))
    #expect(value.encoded == Data(text.utf8))
    #expect(try TextDocumentValue.original(value.encoded) == value)
}

@Test(arguments: [TextDocumentFormat.Encoding.utf8, .utf16LittleEndian, .utf16BigEndian, .utf32LittleEndian, .utf32BigEndian])
func localBOMTextSavesAndRecoversExactBytes(_ encoding: TextDocumentFormat.Encoding) async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    let (marker, foundation): (Data, String.Encoding)
    switch encoding {
    case .utf8: (marker, foundation) = (Data([0xef, 0xbb, 0xbf]), .utf8)
    case .utf16LittleEndian: (marker, foundation) = (Data([0xff, 0xfe]), .utf16LittleEndian)
    case .utf16BigEndian: (marker, foundation) = (Data([0xfe, 0xff]), .utf16BigEndian)
    case .utf32LittleEndian: (marker, foundation) = (Data([0xff, 0xfe, 0, 0]), .utf32LittleEndian)
    case .utf32BigEndian: (marker, foundation) = (Data([0, 0, 0xfe, 0xff]), .utf32BigEndian)
    }
    let source = "\u{FEFF}Generated e\u{301} 🧭\r\n第二行\r\n"
    let raw = marker + (try #require(source.data(using: foundation)))
    try raw.write(to: fixture.file)
    try await fixture.upgrade()
    let engine = fixture.engine()
    let opened = try await engine.readLocalTextDocument(at: fixture.file)
    #expect(opened.contents.encoded == raw && opened.contents.text.utf8.elementsEqual("\u{FEFF}Generated e\u{301} 🧭\n第二行\n".utf8))
    #expect(opened.contents.format == .init(bom: true, lineEnding: .crlf, encoding: encoding))
    if encoding == .utf8 {
        #expect(try TextDocumentValue.original(raw) == opened.contents)
    } else {
        #expect(throws: TextDocumentFailure.invalidUTF8) { try TextDocumentValue.original(raw) }
    }
    let edited = try TextDocumentValue.editedForSave(opened.contents.text + "Third line\n", format: opened.contents.format)
    let expected = marker + (try #require((source + "Third line\r\n").data(using: foundation)))
    #expect(edited.encoded == expected)

    let save = try await engine.prepareLocalTextSave(from: opened.token, bytes: edited.encoded, generation: UUID())
    guard case .saved(let receipt) = await engine.performLocalTextSave(save) else { Issue.record("BOM text Save did not commit"); return }
    let id = try #require(receipt.recordID)
    #expect(try Data(contentsOf: fixture.file) == expected)
    let attempt = try {
        let journal = try OperationJournal(fixture.history)
        return try #require(try journal.textRecordV2(id).project().attempts.last?.preparation.id)
    }()
    let cold = fixture.engine()
    #expect(try await cold.readLocalTextDocument(at: fixture.file).contents == edited)
    #expect(try await cold.readLocalTextRevisionVersion(recordID: id, attemptID: attempt, version: .before) == opened.contents)
    #expect(try await cold.readLocalTextRevisionVersion(recordID: id, attemptID: attempt, version: .submitted) == edited)

    let copy = try await engine.prepareLocalTextSaveAs(contents: edited, generation: UUID(),
        destinationDirectory: fixture.file.deletingLastPathComponent(), name: "Copied.txt")
    guard case .saved(let newFile) = await engine.performLocalTextSaveAs(copy) else { Issue.record("BOM text Save As did not commit"); return }
    #expect(try await engine.readLocalTextDocument(at: newFile.openingSelection.url, matching: newFile.openingSelection).contents == edited)
    #expect(await cold.undo(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: fixture.file) == raw && Data(contentsOf: copy.destination) == expected)
}

@Test func localUTF16RejectsDamagedOrOversizeText() throws {
    #expect(throws: TextDocumentFailure.invalidUTF16) { try TextDocumentValue.originalLocal(Data([0xff, 0xfe, 0x61])) }
    #expect(throws: TextDocumentFailure.invalidUTF16) { try TextDocumentValue.originalLocal(Data([0xfe, 0xff, 0xd8, 0x00])) }
    #expect(throws: TextDocumentFailure.invalidUTF16) { try TextDocumentValue.originalLocal(Data([0xff, 0xfe, 0x00, 0xdc])) }
    #expect(throws: TextDocumentFailure.embeddedNUL) { try TextDocumentValue.originalLocal(Data([0xff, 0xfe, 0x41, 0, 0, 0])) }
    let mixed = Data([0xfe, 0xff, 0, 0x61, 0, 13, 0, 10, 0, 0x62, 0, 10])
    #expect(throws: TextDocumentFailure.mixedLineEndings) { try TextDocumentValue.originalLocal(mixed) }
    let format = TextDocumentFormat(bom: true, lineEnding: .lf, encoding: .utf16LittleEndian)
    let maximum = String(repeating: "a", count: TextDocumentValue.maximumLineBytes / 2)
    #expect(try TextDocumentValue.edited(maximum, format: format).encoded.count == TextDocumentValue.maximumLineBytes + 2)
    #expect(throws: TextDocumentFailure.lineTooLong) { try TextDocumentValue.edited(maximum + "a", format: format) }
    let oversized = String(repeating: maximum + "\n", count: (TextDocumentValue.maximumBytes / TextDocumentValue.maximumLineBytes) + 1)
    #expect(throws: TextDocumentFailure.tooLarge) { try TextDocumentValue.edited(oversized, format: format) }
}

@Test func localUTF32RequiresACompleteMarkedScalarStream() throws {
    let little = Data([0xff, 0xfe, 0, 0]), big = Data([0, 0, 0xfe, 0xff])
    #expect(try TextDocumentValue.originalLocal(little).format.encoding == .utf32LittleEndian)
    #expect(throws: TextDocumentFailure.invalidUTF32) { try TextDocumentValue.originalLocal(little + Data([0x41, 0])) }
    #expect(throws: TextDocumentFailure.invalidUTF32) { try TextDocumentValue.originalLocal(little + Data([0, 0xd8, 0, 0])) }
    #expect(throws: TextDocumentFailure.invalidUTF32) { try TextDocumentValue.originalLocal(big + Data([0, 0x11, 0, 0])) }
    #expect(throws: TextDocumentFailure.embeddedNUL) { try TextDocumentValue.originalLocal(big + Data(count: 4)) }
    #expect(throws: TextDocumentFailure.embeddedNUL) { try TextDocumentValue.originalLocal(Data([0x41, 0, 0, 0])) }
    let format = TextDocumentFormat(bom: true, lineEnding: .lf, encoding: .utf32BigEndian)
    let maximum = String(repeating: "🧭", count: TextDocumentValue.maximumLineBytes / 4)
    #expect(try TextDocumentValue.edited(maximum, format: format).encoded.count == TextDocumentValue.maximumLineBytes + 4)
    #expect(throws: TextDocumentFailure.lineTooLong) { try TextDocumentValue.edited(maximum + "a", format: format) }
}

@Test func newTextFileReceiptKeepsTheCreatedFileSelected() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine()
    let parent = fixture.file.deletingLastPathComponent()
    let contents = try TextDocumentValue.original(Data())
    let generation = UUID()
    let plan = try await engine.prepareLocalTextSaveAs(contents: contents, generation: generation,
        destinationDirectory: parent, name: "New Note.txt")
    guard case .saved(let receipt) = await engine.performLocalTextSaveAs(plan) else {
        Issue.record("Creating the generated text file did not commit")
        return
    }
    let selection = receipt.openingSelection
    #expect(receipt.generation == generation)
    #expect(selection.url == plan.destination)
    #expect(try await engine.readLocalTextDocument(at: selection.url, matching: selection).contents == contents)
    let updated = Data("Generated text edited in another application\n".utf8)
    try updated.write(to: selection.url)
    await #expect(throws: FileOperationFailure.sourceChanged) {
        try await engine.readLocalTextDocument(at: selection.url, matching: selection)
    }
    #expect(try Data(contentsOf: selection.url) == updated)
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
}

@Test func privateTextCreationLeavesTheDestinationCleanAndSupportsColdUndo() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine(prefersPrivateTransferStorage: true)
    let parent = fixture.file.deletingLastPathComponent()
    let contents = try TextDocumentValue.original(Data("Generated draft\n".utf8))
    let plan = try await engine.prepareLocalTextSaveAs(contents: contents, generation: UUID(),
        destinationDirectory: parent, name: "New Note.txt")
    guard case .saved(let receipt) = await engine.performLocalTextSaveAs(plan) else {
        Issue.record("Creating the generated text file did not commit")
        return
    }
    #expect(try Set(FileManager.default.contentsOfDirectory(atPath: parent.path)) == ["Editor.txt", "New Note.txt"])
    #expect(try await engine.readLocalTextDocument(at: plan.destination, matching: receipt.openingSelection).contents == contents)

    let custody = PrivateTransferStorage.url(for: fixture.history)
    let retainedAreas = try FileManager.default.contentsOfDirectory(atPath: custody.path)
    #expect(retainedAreas.filter { recoveryAreaID(for: $0) != nil }.count == 1)
    let cold = fixture.engine()
    #expect(await cold.undo(recordID: receipt.recordID).result.disposition == .succeeded)
    #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path) == ["Editor.txt"])
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
}

@Test func ordinaryTextEditingAndPublicationRequireAnEligibleLocalLocation() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine()
    let provider = fixture.root.appendingPathComponent("CloudStorage", isDirectory: true)
    try FileManager.default.createDirectory(at: provider, withIntermediateDirectories: false)
    let resident = provider.appendingPathComponent("Resident.txt")
    try fixture.original.write(to: resident, options: .withoutOverwriting)
    await #expect(throws: FileOperationFailure.cloudTextSourceUnsupported) {
        try await engine.readLocalTextDocument(at: resident)
    }
    let retainedObservation = try TextPinnedFileV2(resident)
    #expect(retainedObservation.bytes == fixture.original)
    let earlierToken = engine.textToken(retainedObservation)
    await #expect(throws: FileOperationFailure.cloudTextSourceUnsupported) {
        try await engine.prepareLocalTextSave(from: earlierToken, bytes: Data("Generated edit\n".utf8), generation: UUID())
    }
    await #expect(throws: LocalTextCapacityReason.requiresLocalFile) {
        try await engine.prepareLocalTextCheckpoint(from: earlierToken)
    }
    let text = try TextDocumentValue.original(fixture.original)
    await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
        try await engine.prepareLocalTextSaveAs(contents: text, generation: UUID(), destinationDirectory: provider, name: "New.txt")
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: provider.path) == [resident.lastPathComponent])
    #expect(try Data(contentsOf: resident) == fixture.original)
    #expect(try await engine.inspectExistingHistory().records.isEmpty)
}

@Test func previewTextCopyRechecksItsFolderAndSourceBeforePublication() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine()
    let sourceParent = try DirectoryAnchor(fixture.file.deletingLastPathComponent(), resolve: false)
    let source = LocalTextPreviewCopySource(url: fixture.file, parent: sourceParent.identity,
        file: try EntrySnapshot(parent: sourceParent.fd, name: fixture.file.lastPathComponent))
    let contents = try TextDocumentValue.original(fixture.original)
    let folder = fixture.root.appendingPathComponent("Destination", isDirectory: true)
    let manager = FileManager()
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    let captured = try await engine.observeLocalTextCopyDestination(folder)
    try manager.moveItem(at: folder, to: fixture.root.appendingPathComponent("Previous Destination", isDirectory: true))
    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
    await #expect(throws: FileOperationFailure.destinationChanged) {
        try await engine.prepareLocalTextSaveAs(contents: contents, generation: UUID(), destinationDirectory: folder,
            name: "Local Copy.txt", observing: captured, previewCopy: source)
    }
    let current = try await engine.observeLocalTextCopyDestination(folder)
    let plan = try await engine.prepareLocalTextSaveAs(contents: contents, generation: UUID(), destinationDirectory: folder,
        name: "Local Copy.txt", observing: current, previewCopy: source)

    var markedSource = fixture.file
    var protection = URLResourceValues()
    protection.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Generated preview fixture",
        kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
    try markedSource.setResourceValues(protection)
    guard case .refused(let result) = await engine.performLocalTextSaveAs(plan) else {
        Issue.record("The copied preview admitted a changed source after preparation")
        return
    }
    #expect(result.status == .failed(.sourceChanged) || result.status == .failed(.copyMetadataMismatch))
    #expect(result.recordID == nil)
    #expect(try manager.contentsOfDirectory(atPath: folder.path).isEmpty)
    #expect(try Data(contentsOf: fixture.file) == contents.encoded)
}

@Test func convertedPropertyListPublishesOnlyAnExactPrivateXMLCopy() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine(), parentURL = fixture.file.deletingLastPathComponent()
    let source = parentURL.appendingPathComponent("Original.plist")
    let binary = try PropertyListSerialization.data(fromPropertyList: ["fixture": ["Enabled": true, "Count": 3]],
                                                     format: .binary, options: 0)
    try binary.write(to: source, options: .withoutOverwriting)
    guard case .converted(let conversion) = try BinaryPropertyListText.prepare(binary, check: {}),
          conversion.canMakeEditableCopy else {
        Issue.record("Generated binary property list could not round trip"); return
    }
    let parent = try DirectoryAnchor(parentURL, resolve: false)
    let row = try EntrySnapshot(parent: parent.fd, name: source.lastPathComponent)
    let original = LocalTextPreviewCopySource(url: source, parent: parent.identity, file: row, binaryPropertyList: conversion)
    let selected = try await engine.observeLocalTextCopyDestination(fixture.root)
    let xml = conversion.document
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await engine.prepareLocalTextSaveAs(contents: xml, generation: UUID(), destinationDirectory: fixture.root,
            name: "Copy.txt", observing: selected, previewCopy: original)
    }
    await #expect(throws: FileOperationFailure.cloudTextSourceUnsupported) {
        try await engine.prepareLocalTextSaveAs(contents: xml, generation: UUID(), destinationDirectory: fixture.root,
            name: "Copy.plist", observing: selected, previewCopy: original, chosenCloudRoots: [parentURL])
    }
    let copyPlan = try await engine.prepareLocalTextSaveAs(contents: xml, generation: UUID(), destinationDirectory: fixture.root,
        name: "XML Copy.plist", observing: selected, previewCopy: original)
    guard case .saved(let receipt) = await engine.performLocalTextSaveAs(copyPlan) else {
        Issue.record("Checked XML copy did not open from its publication receipt"); return
    }
    let attributes = try FileManager.default.attributesOfItem(atPath: copyPlan.destination.path)
    #expect(attributes[.posixPermissions] as? Int == 0o600)
    #expect(receipt.document.contents == xml)
    #expect(try Data(contentsOf: copyPlan.destination) == xml.encoded)
    #expect(await fixture.engine().undo(recordID: receipt.recordID).result.disposition == .succeeded)
    #expect(!FileManager.default.fileExists(atPath: copyPlan.destination.path))
    #expect(try Data(contentsOf: source) == binary)

    let changed = try await engine.prepareLocalTextSaveAs(contents: xml, generation: UUID(), destinationDirectory: fixture.root,
        name: "Late Copy.plist", observing: selected, previewCopy: original)
    let additionalLink = parentURL.appendingPathComponent("Late Link.plist")
    try FileManager.default.linkItem(at: source, to: additionalLink)
    guard case .refused(let refused) = await engine.performLocalTextSaveAs(changed) else {
        Issue.record("An XML copy was published after the source gained another link"); return
    }
    #expect(refused.recordID == nil)
    #expect(!FileManager.default.fileExists(atPath: changed.destination.path))
    #expect(try Data(contentsOf: additionalLink) == binary)
}

@Test func chosenCloudRootRefusesFreshTextThroughNestedPathsAndAliases() async throws {
    let fixture = try TextIdentityFixture()
    defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine()
    let declared = fixture.root.appendingPathComponent("Travel Notes", isDirectory: true)
    let child = declared.appendingPathComponent("Trips", isDirectory: true)
    let near = fixture.root.appendingPathComponent("Travel Notes Local", isDirectory: true)
    let alias = fixture.root.appendingPathComponent("Alias for Trips", isDirectory: true)
    let manager = FileManager()
    try manager.createDirectory(at: child, withIntermediateDirectories: true)
    try manager.createDirectory(at: near, withIntermediateDirectories: false)
    try manager.createSymbolicLink(at: alias, withDestinationURL: child)

    await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
        try await engine.observeLocalTextCopyDestination(child, chosenCloudRoots: [declared])
    }
    let alternateCase = fixture.root.appendingPathComponent("TRAVEL NOTES/Trips", isDirectory: true)
    await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
        try await engine.observeLocalTextCopyDestination(alternateCase, chosenCloudRoots: [declared])
    }
    let contents = try TextDocumentValue.original(fixture.original)
    await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
        try await engine.prepareLocalTextSaveAs(contents: contents, generation: UUID(),
            destinationDirectory: alias, name: "Generated copy.txt", chosenCloudRoots: [declared])
    }
    let local = try await engine.observeLocalTextCopyDestination(near, chosenCloudRoots: [declared])
    #expect(local.urls == [near])
    #expect(try manager.contentsOfDirectory(atPath: child.path).isEmpty)
    #expect(try await engine.inspectExistingHistory().records.isEmpty)
}

@Test func newTextHistoryKeepsOneStableHeadAcrossConsecutiveSaves() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine()
    let firstRead = try await engine.readLocalTextDocument(at: fixture.file)
    #expect(try await !engine.localTextMetadataDiffers(from: firstRead.token))
    await #expect(throws: FileOperationFailure.invalidRequest) {
        try await fixture.engine().localTextMetadataDiffers(from: firstRead.token)
    }
    let firstBytes = Data("Generated first save\n".utf8)
    let firstPlan = try await engine.prepareLocalTextSave(from: firstRead.token, bytes: firstBytes, generation: UUID())
    guard case .saved(let firstReceipt) = await engine.performLocalTextSave(firstPlan) else {
        Issue.record("First stable Save did not commit"); return
    }
    #expect(try await engine.localTextMetadataDiffers(from: firstRead.token))
    #expect(try await !engine.localTextMetadataDiffers(from: firstReceipt.token))
    let firstID = try #require(firstReceipt.recordID)
    let secondRead = try await engine.readLocalTextDocument(at: fixture.file)
    let secondBytes = Data("Generated second save\n".utf8)
    let secondPlan = try await engine.prepareLocalTextSave(from: secondRead.token, bytes: secondBytes, generation: UUID())
    #expect(secondPlan.manifestVersion == 4)
    guard case .saved(let secondReceipt) = await engine.performLocalTextSave(secondPlan) else {
        Issue.record("Second stable Save did not commit"); return
    }
    let secondID = try #require(secondReceipt.recordID)
    let predecessor: UUID? = try {
        let journal = try OperationJournal(fixture.history)
        return try journal.textRecordV2(secondID).manifest.predecessor
    }()
    #expect(predecessor == firstID)
    #expect(await engine.undo(recordID: secondID).result.disposition == .succeeded)
    #expect(try Data(contentsOf: fixture.file) == firstBytes)
    #expect(await engine.undo(recordID: firstID).result.disposition == .succeeded)
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
}

@Test func newTextHistoryPersistentProofAcceptsOnlySyntheticDeviceDrift() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine()
    let opened = try await engine.readLocalTextDocument(at: fixture.file)
    let edited = Data("Generated persistent text edit\n".utf8)
    let plan = try await engine.prepareLocalTextSave(from: opened.token, bytes: edited, generation: UUID())
    guard case .saved(let receipt) = await engine.performLocalTextSave(plan) else {
        Issue.record("New text Save did not commit"); return
    }
    let id = try #require(receipt.recordID)
    let stored = try OperationJournal(fixture.history).textRecordV2(id)
    let devices = try fixture.priorDevice()
    let prior: TextRevisionRecordV2 = try fixture.rebased(stored, current: devices.current, old: devices.old)
    let projected = try prior.project()
    let pinned = try TextPinnedFileV2(fixture.file)
    let area = try DirectoryAnchor(prior.manifest.area, resolve: false)
    #expect(prior.manifest.slot == stored.manifest.slot)
    #expect(try prior.manifest.matchesPersisted(prior.manifest.areaIdentity, current: area.identity, in: area))
    #expect(prior.manifest.matchesPersisted(try #require(projected.forward).output, file: pinned))
    let custody = try #require(projected.attempts.first?.custody)
    let retained = try TextPinnedFileV2(prior.manifest.area.appendingPathComponent("forward-" + projected.attempts[0].preparation.id.uuidString)
        .appendingPathComponent("before"))
    #expect(prior.manifest.matchesPersisted(custody.before.copy, file: retained))
    let oldHead = TextRevisionHeadV2(slot: prior.manifest.slot, lineage: prior.manifest.base.lineage,
        sequence: 1, job: id, witness: try #require(projected.forward).output)
    let cut = TextCheckpoint10(id: UUID(), owner: prior.manifest.owner, nextEpoch: UUID(),
        slot: prior.manifest.slot, old: .init(epoch: UUID(), head: oldHead), oldGeneration: 0,
        maintenanceGeneration: 0, oldEpochDigest: .bytes(Data()), observed: pinned.witness,
        root: .init(slot: prior.manifest.slot, lineage: UUID(), sequence: 0, job: nil, witness: pinned.witness),
        members: [], edgesDigest: .bytes(Data()), endedUndoCount: 0, baselineAdopted: false,
        createdAt: Date(), persistentVolume: pinned.volume)
    try cut.validate()
    let unboundCut = TextCheckpoint10(id: cut.id, owner: cut.owner, nextEpoch: cut.nextEpoch,
        slot: cut.slot, old: cut.old, oldGeneration: cut.oldGeneration,
        maintenanceGeneration: cut.maintenanceGeneration, oldEpochDigest: cut.oldEpochDigest,
        observed: cut.observed, root: cut.root, members: cut.members, edgesDigest: cut.edgesDigest,
        endedUndoCount: cut.endedUndoCount, baselineAdopted: cut.baselineAdopted,
        createdAt: cut.createdAt, persistentVolume: nil)
    #expect(throws: FileOperationFailure.recoveryUncertain) { try unboundCut.validate() }
    let unrelated = TextRevisionManifestV2(version: 4, owner: prior.manifest.owner, id: prior.id,
        generation: prior.manifest.generation, createdAt: prior.manifest.createdAt, target: prior.manifest.target,
        parent: prior.manifest.parent, area: prior.manifest.area, areaIdentity: prior.manifest.areaIdentity,
        slot: prior.manifest.slot, base: prior.manifest.base, read: prior.manifest.read,
        baseline: prior.manifest.baseline, persistentVolume: Data(repeating: 0xA5, count: 16))
    #expect(!unrelated.matchesPersisted(try #require(projected.forward).output, file: pinned))
    try Data("Changed generated after-image\n".utf8).write(to: fixture.file, options: .atomic)
    let changedPin = try TextPinnedFileV2(fixture.file)
    let forward = try #require(projected.forward)
    #expect(!prior.manifest.matchesPersisted(forward.output, file: changedPin))
}

@Test func newTextUndoModelKeepsCrossEpochBoundaryAndExactNativeAfterImage() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine()
    let opened = try await engine.readLocalTextDocument(at: fixture.file)
    let edited = Data("Generated model boundary edit\n".utf8)
    let plan = try await engine.prepareLocalTextSave(from: opened.token, bytes: edited, generation: UUID())
    guard case .saved(let receipt) = await engine.performLocalTextSave(plan) else {
        Issue.record("New text Save did not commit"); return
    }
    let id = try #require(receipt.recordID)
    #expect(await engine.undo(recordID: id).result.disposition == .succeeded)
    let actual = try OperationJournal(fixture.history).textRecordV2(id)
    let previousForward = try fixture.rebasedForwardEpoch(actual)
    let projected = try previousForward.project()
    let output = try #require(projected.forward).output
    let restored = try #require(projected.inverse).output
    let before = TextRevisionHeadV2(slot: previousForward.manifest.slot,
        lineage: previousForward.manifest.base.lineage, sequence: 1, job: id, witness: output)
    let after = TextRevisionHeadV2(slot: previousForward.manifest.slot,
        lineage: before.lineage, sequence: 2, job: previousForward.manifest.predecessor, witness: restored)
    let inverse = TextRevisionTransitionV2(slot: before.slot, ordinal: 1, job: id,
        recordRevision: previousForward.revision, prefix: try previousForward.prefix,
        direction: .inverse, before: before, after: after)
    try inverse.validate(record: previousForward)
    #expect(output.device != restored.device)
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
}

@Test func newTextCheckpointPreservesPersistentVolumeWithoutFalseBaseline() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let engine = fixture.engine()
    let opened = try await engine.readLocalTextDocument(at: fixture.file)
    let edited = Data("Generated checkpoint text edit\n".utf8)
    let save = try await engine.prepareLocalTextSave(from: opened.token, bytes: edited, generation: UUID())
    guard case .saved = await engine.performLocalTextSave(save) else {
        Issue.record("New text Save did not commit"); return
    }
    let current = try await engine.readLocalTextDocument(at: fixture.file)
    let checkpoint = try await engine.prepareLocalTextCheckpoint(from: current.token)
    #expect(!checkpoint.review.adoptsExternalBaseline)
    guard case .completed(let receipt) = await engine.performLocalTextCheckpoint(checkpoint) else {
        Issue.record("New stable text checkpoint did not commit"); return
    }
    let stored = try #require(OperationHistoryInspector.textRead10(fixture.history,
        cancellation: OperationCancellation()) { try $0.checkpoint10(receipt.checkpointID) } ?? nil)
    #expect(stored.persistentVolume == (try TextPinnedFileV2(fixture.file)).volume)
    #expect(!stored.baselineAdopted)
    #expect(try Data(contentsOf: fixture.file) == edited)
}

@Test func sameMountLegacyTextHistoryKeepsItsExactSlot() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    _ = try fixture.insertLegacyRecord()
    let engine = fixture.engine()
    let opened = try await engine.readLocalTextDocument(at: fixture.file)
    let edited = Data("Generated same mount legacy edit\n".utf8)
    let plan = try await engine.prepareLocalTextSave(from: opened.token, bytes: edited, generation: UUID())
    #expect(plan.manifestVersion == 3)
    guard case .saved(let receipt) = await engine.performLocalTextSave(plan) else {
        Issue.record("Same mount legacy Save did not commit"); return
    }
    let id = try #require(receipt.recordID)
    #expect(try OperationJournal(fixture.history).textRecordV2(id).manifest.version == 3)
    #expect(try Data(contentsOf: fixture.file) == edited)
    #expect(await engine.undo(recordID: id).result.disposition == .succeeded)
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
}

@Test func ambiguousOlderTextSlotRefusesSaveWithoutChangingFixture() async throws {
    let fixture = try TextIdentityFixture(); defer { fixture.remove() }
    try await fixture.upgrade()
    let oldID = try fixture.insertLegacyRecord(syntheticOldDevice: true)
    let engine = fixture.engine()
    let opened = try await engine.readLocalTextDocument(at: fixture.file)
    do {
        _ = try await engine.prepareLocalTextSave(from: opened.token,
            bytes: Data("Refused generated edit\n".utf8), generation: UUID())
        Issue.record("Ambiguous old slot was accepted")
    } catch FileOperationFailure.legacyTextHistoryRequiresReview { }
    #expect(try Data(contentsOf: fixture.file) == fixture.original)
    #expect(try OperationJournal(fixture.history).textRecordV2(oldID).manifest.version == 3)
}
