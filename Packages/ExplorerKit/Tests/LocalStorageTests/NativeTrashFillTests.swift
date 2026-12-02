import Darwin
@_spi(ApplicationOwnership) @testable import FileOperations
import Foundation
@_spi(ApplicationOwnership) @testable import LocalStorage
import Testing

@Test func trashFillCountsItemsFilesAndSizesWithoutFollowingLinks() throws {
    let fixture = try LocalStorageTestFixtures.directory()
    defer { try? FileManager.default.removeItem(at: fixture) }
    let trash = fixture.appendingPathComponent("Trash", isDirectory: true)
    let folder = trash.appendingPathComponent("Folder", isDirectory: true)
    let nested = folder.appendingPathComponent("Nested", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let first = trash.appendingPathComponent("A")
    try Data(repeating: 0, count: 10).write(to: first, options: .withoutOverwriting)
    try Data(repeating: 0, count: 100).write(to: folder.appendingPathComponent("B"), options: .withoutOverwriting)
    try FileManager.default.linkItem(at: first, to: folder.appendingPathComponent("Same file"))
    try Data().write(to: nested.appendingPathComponent("Empty"), options: .withoutOverwriting)
    let other = fixture.appendingPathComponent("Outside")
    try Data(repeating: 0, count: 4_096).write(to: other, options: .withoutOverwriting)
    try FileManager.default.createSymbolicLink(at: trash.appendingPathComponent("Link"), withDestinationURL: other)
    try Data(repeating: 0, count: 2_048).write(to: trash.appendingPathComponent(".DS_Store"), options: .withoutOverwriting)

    let items = try NativeTrashFill.observe(trash, measure: .items, stopAt: 10, check: {})
    #expect(items.amount == 3 && items.isComplete)
    let files = try NativeTrashFill.observe(trash, measure: .files, stopAt: 10, check: {})
    #expect(files.amount == 4 && files.isComplete)
    let bytes = try NativeTrashFill.observe(trash, measure: .bytes, stopAt: 10_000, check: {})
    #expect(bytes.amount == 110 && bytes.isComplete)
    let early = try NativeTrashFill.observe(trash, measure: .items, stopAt: 2, check: {})
    #expect(early.amount == 2 && !early.isComplete)
    let earlyFiles = try NativeTrashFill.observe(trash, measure: .files, stopAt: 2, check: {})
    #expect(earlyFiles.amount == 2 && !earlyFiles.isComplete)

    let alias = fixture.appendingPathComponent("Other Trash", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: trash)
    #expect(throws: (any Error).self) { try NativeTrashFill.observe(alias, measure: .items, stopAt: 2, check: {}) }
    #expect(throws: CancellationError.self) {
        try NativeTrashFill.observe(trash, measure: .items, stopAt: 2, check: { throw CancellationError() })
    }

    let contents = try NativeTrashContents.observe(trash, check: {})
    #expect(contents.isComplete && contents.items.map(\.name) == ["A", "Folder", "Link"])
    #expect(contents.items.map(\.kind) == [.file, .directory, .symbolicLink])
    #expect(contents.items.map(\.byteCount) == [10, nil, nil])
    #expect(contents.items.first?.addedAt == nil)
    let bounded = try NativeTrashContents.observe(trash, limit: 2, check: {})
    #expect(!bounded.isComplete && bounded.items.count == 2)
    #expect(throws: (any Error).self) { try NativeTrashContents.observe(alias, check: {}) }
    #expect(throws: CancellationError.self) { try NativeTrashContents.observe(trash, check: { throw CancellationError() }) }
}

@Test func nativeTrashDateAddedUsesDirectoryPlacementTime() throws {
    let fixture = try LocalStorageTestFixtures.directory()
    defer { try? FileManager.default.removeItem(at: fixture) }
    let trash = fixture.appendingPathComponent("Trash", isDirectory: true)
    try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
    let staged = fixture.appendingPathComponent("Generated.txt")
    try Data("generated".utf8).write(to: staged, options: .withoutOverwriting)
    let oldModification = Date(timeIntervalSince1970: 1_200_000_000)
    try FileManager.default.setAttributes([.modificationDate: oldModification], ofItemAtPath: staged.path)
    let start = Date().addingTimeInterval(-1)
    try FileManager.default.moveItem(at: staged, to: trash.appendingPathComponent(staged.lastPathComponent))
    let contents = try NativeTrashContents.observe(trash, check: {})
    let file = try #require(contents.items.first)
    #expect(file.modifiedAt == oldModification)
    let added = try #require(file.addedAt)
    #expect(added >= start && added <= Date())
}

@Test func homeTrashFinderHandoffRequiresTheListedItemAndParent() throws {
    let root = try LocalStorageTestFixtures.directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let trash = root.appendingPathComponent("Generated Trash", isDirectory: true)
    let folder = trash.appendingPathComponent("Folder", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = trash.appendingPathComponent("A # report.txt")
    let linked = trash.appendingPathComponent("Link")
    let data = Data("generated".utf8)
    try data.write(to: file, options: .withoutOverwriting)
    try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: file)
    let report = try NativeTrashContents.observe(trash, check: {})
    let fileItem = try #require(report.items.first { $0.name == file.lastPathComponent })
    let folderItem = try #require(report.items.first { $0.name == folder.lastPathComponent })
    let linkItem = try #require(report.items.first { $0.name == linked.lastPathComponent })
    #expect(try NativeTrashContents.checkedLocation(for: fileItem, at: trash, check: {}).url == file)
    #expect(try NativeTrashContents.checkedLocation(for: folderItem, at: trash, check: {}).url == folder)
    #expect(!linkItem.canRevealInFinder)
    #expect(throws: LocalStorageError.self) { try NativeTrashContents.checkedLocation(for: linkItem, at: trash, check: {}) }
    #expect(throws: CancellationError.self) {
        try NativeTrashContents.checkedLocation(for: fileItem, at: trash, check: { throw CancellationError() })
    }

    let previous = root.appendingPathComponent("Earlier item.txt")
    try FileManager.default.moveItem(at: file, to: previous)
    try data.write(to: file, options: .withoutOverwriting)
    try FileManager.default.setAttributes([.modificationDate: fileItem.modifiedAt], ofItemAtPath: file.path)
    #expect(throws: LocalStorageError.self) { try NativeTrashContents.checkedLocation(for: fileItem, at: trash, check: {}) }
    let displaced = root.appendingPathComponent("Earlier directory", isDirectory: true)
    try FileManager.default.moveItem(at: trash, to: displaced)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    #expect(throws: LocalStorageError.self) { try NativeTrashContents.checkedLocation(for: folderItem, at: trash, check: {}) }
    #expect(try Data(contentsOf: previous) == data)
    #expect(try Data(contentsOf: displaced.appendingPathComponent(file.lastPathComponent)) == data)
}

@Test func findsTheRecordedHomeTrashItemByIdentityAndLeavesBothLocationsAlone() async throws {
    let root = try LocalStorageTestFixtures.directory()
    defer { try? FileManager.default.removeItem(at: root) }
    let trash = root.appendingPathComponent("Generated Trash", isDirectory: true)
    try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
    let original = root.appendingPathComponent("Recorded.txt")
    let other = root.appendingPathComponent("Also recorded.txt")
    let unrecorded = trash.appendingPathComponent("From another app.txt")
    let bytes = Data("Generated Trash fixture".utf8)
    for file in [original, other, unrecorded] { try bytes.write(to: file, options: .withoutOverwriting) }
    let journal = root.appendingPathComponent("History", isDirectory: true)
    let engine = RecoverableFileOperations(journalDirectory: journal, hooks: .init(),
        legacy: LocalFileOperations(trash: { item in
            let destination = trash.appendingPathComponent(item.lastPathComponent)
            try FileManager.default.moveItem(at: item, to: destination)
            return destination
        }), nativeTrashPolicy: .regularFilesOnly)
    let moved = await engine.perform(.trash(sources: [original, other]))
    try #require(moved.result.disposition == .succeeded)
    let id = try #require(moved.recordID)
    func selected(_ name: String) throws -> HomeTrashLookupSelection {
        let contents = try NativeTrashContents.observe(trash, check: {})
        let item = try #require(contents.items.first { $0.name == name })
        return try NativeTrashContents.checkedLocation(for: item, at: trash, check: {})
    }
    let selection = try selected(original.lastPathComponent)
    let match = try #require(try await engine.findRecentOwnedTrashItem(matching: selection))
    let group = try #require(match.groups.first { $0.id == match.groupID })
    #expect(match.groupID == id && group.canRestoreSelectedEntry)
    #expect(group.entries.first { $0.id == match.entryID }?.originalURL == original)
    #expect(try await engine.findRecentOwnedTrashItem(matching: selected(unrecorded.lastPathComponent)) == nil)

    let current = trash.appendingPathComponent(original.lastPathComponent)
    let held = trash.appendingPathComponent("Held")
    let modified = try #require(FileManager.default.attributesOfItem(atPath: current.path)[.modificationDate] as? Date)
    try FileManager.default.moveItem(at: current, to: held)
    try bytes.write(to: current, options: .withoutOverwriting)
    try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: current.path)
    await #expect(throws: FileOperationFailure.sourceChanged) { try await engine.findRecentOwnedTrashItem(matching: selection) }
    #expect(try await engine.findRecentOwnedTrashItem(matching: selected(original.lastPathComponent)) == nil)
    #expect(try Data(contentsOf: held) == bytes && Data(contentsOf: current) == bytes)
    #expect(!FileManager.default.fileExists(atPath: original.path))
    #expect(try await engine.inspectOwnedTrash().groups.first?.id == id)
}

@Test func trashItemAndFileIndicatorsCanReachThresholdBeyondTheFileSizeWalkLimit() throws {
    let fixture = try LocalStorageTestFixtures.directory()
    defer { try? FileManager.default.removeItem(at: fixture) }
    let parent = open(fixture.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
    _ = try #require(parent >= 0 ? parent : nil)
    defer { close(parent) }
    let threshold = 8_200
    for index in 0...threshold {
        let fd = openat(parent, "Item-\(index)", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        close(fd)
    }
    let count = try NativeTrashFill.observe(fixture, measure: .items, stopAt: Int64(threshold), check: {})
    #expect(count.amount == Int64(threshold) && !count.isComplete)
    let files = try NativeTrashFill.observe(fixture, measure: .files, stopAt: Int64(threshold), check: {})
    #expect(files.amount == Int64(threshold) && !files.isComplete)
    let bytes = try NativeTrashFill.observe(fixture, measure: .bytes, stopAt: .max, check: {})
    #expect(bytes.amount == 0 && !bytes.isComplete)
}
