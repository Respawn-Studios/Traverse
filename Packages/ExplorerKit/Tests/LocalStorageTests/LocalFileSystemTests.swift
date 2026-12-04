import Compression
@_spi(ArchiveProduction) @_spi(ApplicationOwnership) @testable import ArchiveStorage
import CoreGraphics
import CoreServices
import CryptoKit
import Darwin
import ExplorerCore
import FileOperations
import Foundation
import ImageIO
@_spi(ApplicationOwnership) @testable import LocalStorage
import Testing

private struct Fixture {
    let root: URL
    private let manager = FileManager()

    init() throws {
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let repository = package.deletingLastPathComponent().deletingLastPathComponent()
        let configured = ProcessInfo.processInfo.environment["MAC_EXPLORER_TEST_ROOT"]
        let base = configured.map { URL(fileURLWithPath: $0).standardizedFileURL }
            ?? package.appendingPathComponent(".build/test-fixtures", isDirectory: true)
        // Every destructive cleanup is confined to one generated child under repo .build.
        guard base.path.hasPrefix(repository.path + "/"), base.pathComponents.contains(".build"),
              base.resolvingSymlinksInPath().path == base.path else {
            throw FixtureError.unsafeRoot
        }
        root = base.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func file(_ name: String, text: String = "fixture") throws -> URL {
        let url = root.appendingPathComponent(name)
        try Data(text.utf8).write(to: url, options: .withoutOverwriting)
        return url
    }

    func directory(_ name: String) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try manager.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    func remove() throws { try manager.removeItem(at: root) }
    enum FixtureError: Error { case unsafeRoot }
}

private func listing(_ service: LocalFileSystem, _ url: URL, hidden: Bool = false) async throws -> ([FileEntry], [ListingIssue]) {
    var entries: [FileEntry] = []
    var issues: [ListingIssue] = []
    var completed = false
    for try await event in service.entries(in: url, showHidden: hidden) {
        switch event {
        case .batch(let batch): entries += batch
        case .finished(let received): issues = received; completed = true
        }
    }
    #expect(completed)
    return (entries, issues)
}

private struct MetadataSnapshot: Equatable {
    let mode: mode_t
    let size: off_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let createdSeconds: Int
    let createdNanoseconds: Int

    init(_ url: URL) throws {
        var value = stat()
        let status = url.withUnsafeFileSystemRepresentation { pointer in
            pointer.map { lstat($0, &value) } ?? -1
        }
        guard status == 0 else { throw LocalStorageError.unavailable }
        mode = value.st_mode
        size = value.st_size
        modifiedSeconds = value.st_mtimespec.tv_sec
        modifiedNanoseconds = value.st_mtimespec.tv_nsec
        createdSeconds = value.st_birthtimespec.tv_sec
        createdNanoseconds = value.st_birthtimespec.tv_nsec
    }
}

@Test func ordinaryBrowserKeepsPrivateExternalCopyStorageOutOfHiddenListings() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let staged = try fixture.directory(".traverse-copy-storage-" + UUID().uuidString)
    _ = try fixture.directory(".TRAVERSE-COPY-SETUP-" + UUID().uuidString)
    let ordinaryHidden = try fixture.directory(".traverse-copy-storage-not-a-uuid")
    let recordedRecovery = try fixture.directory(".mac-explorer-recovery-" + UUID().uuidString)
    let visible = try fixture.file("Notes.txt")
    let fs = LocalFileSystem()
    let (rows, issues) = try await listing(fs, fixture.root, hidden: true)
    #expect(Set(rows.map(\.url)) == [ordinaryHidden, recordedRecovery, visible] && issues.isEmpty)
    do {
        _ = try await listing(fs, staged, hidden: true)
        Issue.record("Reserved private storage unexpectedly opened as an ordinary folder")
    } catch LocalStorageError.accessDenied {}
    #expect(FileManager.default.fileExists(atPath: staged.path))
}

@Test func selectedTextComparisonRejectsAnIdenticalReplacementBeforeReading() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let file = try fixture.file("Notes.txt", text: "Selected text 🧭\n")
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let attributes: [FileAttributeKey: Any] = [.creationDate: date, .modificationDate: date]
    try FileManager().setAttributes(attributes, ofItemAtPath: file.path)
    let service = LocalFileSystem()
    let original = try #require(try await listing(service, fixture.root).0.first { $0.url == file })

    // Keep the original alive so the filesystem cannot reuse its inode.
    let originalURL = file.appendingPathExtension("retained")
    try FileManager().moveItem(at: file, to: originalURL)
    let bytes = try Data(contentsOf: originalURL)
    try bytes.write(to: file, options: .withoutOverwriting)
    try FileManager().setAttributes(attributes, ofItemAtPath: file.path)
    let current = try #require(try await listing(service, fixture.root).0.first { $0.url == file })
    #expect(original.byteCount == current.byteCount && original.createdAt == current.createdAt
            && original.modifiedAt == current.modifiedAt)

    await #expect(throws: TextComparisonReadFailure.changed) {
        _ = try await service.observeSelectedTextComparison(original, expecting: nil)
    }
    let selected = try await service.observeSelectedTextComparison(current, expecting: nil)
    #expect(try await service.readSelectedTextComparison(current, expecting: selected).encoded == bytes)
    #expect(try Data(contentsOf: originalURL) == bytes)
}

@Test func listedTextComparisonRefreshKeepsTheSelectedFileIdentities() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let leftURL = try fixture.file("Left.txt", text: "Left baseline\n")
    let rightURL = try fixture.file("Right.txt", text: "Right baseline\n")
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let attributes: [FileAttributeKey: Any] = [.creationDate: date, .modificationDate: date]
    try FileManager().setAttributes(attributes, ofItemAtPath: rightURL.path)
    let service = LocalFileSystem()
    let listed = try await listing(service, fixture.root).0
    let left = try #require(listed.first { $0.url == leftURL })
    let right = try #require(listed.first { $0.url == rightURL })
    let first = try await service.readListedTextComparison(left: left, right: right)
    #expect(first.documents.left.encoded == Data("Left baseline\n".utf8))
    let rightBytes = Data("Right baseline\n".utf8)
    #expect(first.documents.right.encoded == rightBytes)

    let updated = Data("In-place edit to left\n".utf8)
    let writer = try FileHandle(forWritingTo: leftURL)
    try writer.truncate(atOffset: 0)
    try writer.write(contentsOf: updated)
    try writer.close()
    let refresh = try await service.readListedTextComparison(left: left, right: right, refreshing: first.selection)
    #expect(refresh.documents.left.encoded == updated && refresh.documents.right.encoded == rightBytes)
    let retained = rightURL.appendingPathExtension("retained")
    try FileManager().moveItem(at: rightURL, to: retained)
    try rightBytes.write(to: rightURL, options: .withoutOverwriting)
    try FileManager().setAttributes(attributes, ofItemAtPath: rightURL.path)
    let relisted = try await listing(service, fixture.root).0
    let updatedLeft = try #require(relisted.first { $0.url == leftURL })
    let updatedRight = try #require(relisted.first { $0.url == rightURL })
    await #expect(throws: TextComparisonReadFailure.changed) {
        _ = try await service.readListedTextComparison(left: updatedLeft, right: right)
    }
    await #expect(throws: TextComparisonReadFailure.changed) {
        _ = try await service.readListedTextComparison(left: left, right: right, refreshing: refresh.selection)
    }
    let reopened = try await service.readListedTextComparison(left: updatedLeft, right: updatedRight)
    #expect(reopened.documents.left.encoded == updated && reopened.documents.right.encoded == rightBytes)
    #expect(try Data(contentsOf: retained) == rightBytes)
}

@Test func inlinePreviewRejectsAReplacementWithTheSameListedSizeAndDates() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let provider = try fixture.directory("CloudStorage")
    let file = try fixture.file("CloudStorage/Project.txt", text: "Old draft\n")
    let service = LocalFileSystem()
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let attributes: [FileAttributeKey: Any] = [.creationDate: date, .modificationDate: date]
    try FileManager().setAttributes(attributes, ofItemAtPath: file.path)
    let earlier = try #require(try await listing(service, provider).0.first)
    try FileManager().moveItem(at: file, to: file.appendingPathExtension("previous"))
    try Data("New draft\n".utf8).write(to: file, options: .withoutOverwriting)
    try FileManager().setAttributes(attributes, ofItemAtPath: file.path)
    let current = try #require(try await listing(service, provider).0.first { $0.url == file })
    #expect(earlier.byteCount == current.byteCount && earlier.createdAt == current.createdAt
            && earlier.modifiedAt == current.modifiedAt)

    guard case .metadataOnly = try await service.prepareInlinePreview(earlier, asSourceText: true) else {
        Issue.record("A stale listing reached the source preview"); return
    }
    var consultedStatus = false
    let substitution = try LocalFileSystem.withoutMaterializingDatalessFiles {
        try InlineOnlineFile.prepare(earlier, check: {}) { _ in
            consultedStatus = true
            return .requestable(.download)
        }
    }
    #expect(substitution == nil && !consultedStatus)
    guard case .sourceText(let value, let original, let copy) = try await service.prepareInlinePreview(current, asSourceText: true) else {
        Issue.record("The refreshed listing did not preview its current text"); return
    }
    #expect(value.text == "New draft\n" && original == nil && copy != nil)
}

@Test func projectTextReadKeepsItsRootPrivacyAndByteBounds() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let root = try fixture.directory("Project")
    let text = try fixture.file("Project/Ready.txt", text: "fixture\r\n")
    let outside = try fixture.file("Other.txt", text: "fixture\r\n")
    let environment = try fixture.file("Project/.env.generated", text: "fixture\r\n")
    let git = try fixture.directory("Project/.git")
    let internalFile = try fixture.file("Project/.git/HEAD", text: "fixture\r\n")
    let link = root.appendingPathComponent("Link.txt")
    try FileManager().createSymbolicLink(at: link, withDestinationURL: outside)
    let invalid = root.appendingPathComponent("Binary.txt")
    try Data([0xff, 0x00]).write(to: invalid, options: .withoutOverwriting)
    func candidate(_ url: URL, bytes: Int64 = 9) -> FileEntry {
        var status = stat()
        guard lstat(url.path, &status) == 0 else {
            return .init(url: url, name: url.lastPathComponent, kind: .file, byteCount: bytes)
        }
        let modified = Date(timeIntervalSince1970: Double(status.st_mtimespec.tv_sec)
            + Double(status.st_mtimespec.tv_nsec) / 1_000_000_000)
        var entry = FileEntry(url: url, name: url.lastPathComponent, kind: .file, byteCount: bytes, modifiedAt: modified)
        entry.recordListedIdentity(status)
        return entry
    }
    let service = LocalFileSystem()
    let scope = try await service.prepareProjectText(in: root)
    let observation = try await service.readProjectText([candidate(text), candidate(outside), candidate(environment),
        candidate(internalFile), candidate(link), candidate(invalid, bytes: 2), candidate(text, bytes: 10)], within: scope)
    #expect(observation.files.map(\.entry.url) == [text])
    #expect(observation.files.first?.contents.text == "fixture\n")
    #expect(observation.skipped == 6 && observation.consumed == 7)
    let before = candidate(text)
    let earlier = root.appendingPathComponent("Original.txt")
    try FileManager().moveItem(at: text, to: earlier)
    try FileManager().copyItem(at: earlier, to: text)
    if let date = before.modifiedAt { try FileManager().setAttributes([.modificationDate: date], ofItemAtPath: text.path) }
    let current = candidate(text)
    let unobserved = FileEntry(url: text, name: text.lastPathComponent, kind: .file, byteCount: current.byteCount,
        modifiedAt: current.modifiedAt)
    let replacements = try await service.readProjectText([before, unobserved, current], within: scope)
    #expect(replacements.files.map(\.entry) == [current])
    #expect(replacements.skipped == 2 && replacements.consumed == 3)
    await #expect(throws: LocalStorageError.self) {
        try await service.prepareProjectText(in: git)
    }

    let size = 1 << 20
    let large = Data(String(repeating: String(repeating: "a", count: 1_023) + "\n", count: 1_024).utf8)
    let candidates = try (0..<5).map { index in
        let url = root.appendingPathComponent("Large-\(index).txt")
        try large.write(to: url, options: .withoutOverwriting)
        return candidate(url, bytes: Int64(size))
    }
    let firstPage = try await service.readProjectText(candidates[...], within: scope)
    #expect(firstPage.files.map(\.entry.url) == candidates.prefix(4).map(\.url))
    #expect(firstPage.skipped == 0 && firstPage.consumed == 4)
    let lastPage = try await service.readProjectText(candidates.dropFirst(firstPage.consumed), within: scope)
    #expect(lastPage.files.map(\.entry.url) == candidates.suffix(1).map(\.url))
    #expect(lastPage.skipped == 0 && lastPage.consumed == 1)

    try FileManager().moveItem(at: root, to: fixture.root.appendingPathComponent("Earlier Project", isDirectory: true))
    _ = try fixture.directory("Project")
    _ = try fixture.file("Project/Ready.txt", text: "same size")
    await #expect(throws: TextComparisonReadFailure.changed) {
        try await service.readProjectText([candidate(text)], within: scope)
    }
    await #expect(throws: TextComparisonReadFailure.changed) {
        try await service.validateProjectTextScope(scope)
    }
}

@Test func localThumbnailUsesPinnedMetadataAndKeepsTheOriginal() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let folder = try fixture.directory("Folder")
    let document = folder.appendingPathComponent("Preview.pdf")
    var paper = CGRect(x: 0, y: 0, width: 400, height: 200)
    let consumer = try #require(CGDataConsumer(url: document as CFURL))
    let writer = try #require(CGContext(consumer: consumer, mediaBox: &paper, nil))
    writer.beginPDFPage(nil)
    writer.setFillColor(CGColor(gray: 0.25, alpha: 1))
    writer.fill(paper)
    writer.endPDFPage()
    writer.closePDF()
    let date = Date(timeIntervalSince1970: 1_700_000_000)
    let dates: [FileAttributeKey: Any] = [.creationDate: date, .modificationDate: date]
    try FileManager().setAttributes(dates, ofItemAtPath: document.path)
    let original = try Data(contentsOf: document)
    let largePreview = try ArchiveImagePreview.decode(original, filename: document.lastPathComponent, check: {})
    #expect(largePreview.pdfPageCount == 1 && largePreview.image.width == 2048 && largePreview.image.height == 1024)
    let sample = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    sample.draw(largePreview.image, in: CGRect(x: -100, y: -100, width: largePreview.image.width, height: largePreview.image.height))
    let rgba = try #require(sample.data).assumingMemoryBound(to: UInt8.self)
    #expect(rgba[0] < 175 && rgba[1] < 175 && rgba[2] < 175)
    let service = LocalFileSystem()
    let entries = try await listing(service, folder).0
    let row = try #require(entries.first { $0.name == "Preview.pdf" })
    let onlinePDF = FileEntry(url: row.url, name: row.name, kind: .file, byteCount: row.byteCount,
                              modifiedAt: row.modifiedAt, isDataless: true)
    guard case .onlineOnly(let pdfToCheck?) = try await service.prepareInlinePreview(onlinePDF),
          case .raster(let firstPage)? = try await service.prepareAvailableInlinePreview(onlinePDF,
            onlineFile: pdfToCheck, asSourceText: false)?.preview else {
        Issue.record("The provider PDF should use its bounded first-page renderer"); return
    }
    #expect(firstPage.pdfPageCount == 1 && firstPage.width == largePreview.width && firstPage.height == largePreview.height)
    let rendered = try #require(try await service.thumbnail(for: row, in: folder))
    #expect(rendered.width == 192 && rendered.height == 96)
    #expect(try Data(contentsOf: document) == original)
    #expect(try await service.thumbnail(for: row, in: fixture.root) == nil)
    #expect(try await service.thumbnail(for: row, in: folder, excludingCloudRoots: [folder]) == nil)
    let unrelated = folder.deletingLastPathComponent().appendingPathComponent(folder.lastPathComponent + " Sync", isDirectory: true)
    #expect(try await service.thumbnail(for: row, in: folder, excludingCloudRoots: [unrelated]) != nil)
    let cloud = fixture.root.appendingPathComponent("CloudStorage", isDirectory: true)
    try FileManager().createDirectory(at: cloud, withIntermediateDirectories: false)
    try original.write(to: cloud.appendingPathComponent("Already Resident.pdf"), options: .withoutOverwriting)
    let cloudRow = try #require(try await listing(service, cloud).0.first)
    #expect(cloudRow.listedIdentity != nil && !cloudRow.isDataless)
    #expect(try await service.thumbnail(for: cloudRow, in: cloud) == nil)
    let online = FileEntry(url: row.url, name: row.name, kind: row.kind, byteCount: row.byteCount,
        modifiedAt: row.modifiedAt, isDataless: true)
    #expect(try await service.thumbnail(for: online, in: folder) == nil)

    try FileManager().moveItem(at: document, to: folder.appendingPathComponent("Previous.pdf"))
    try original.write(to: document, options: .withoutOverwriting)
    try FileManager().setAttributes(dates, ofItemAtPath: document.path)
    let renewed = try #require(try await listing(service, folder).0.first { $0.url == document })
    #expect(row.byteCount == renewed.byteCount && row.modifiedAt == renewed.modifiedAt && row.createdAt == renewed.createdAt)
    let quickLook = try await service.prepareQuickLookSelection([row])
    #expect(quickLook.panelURLs.isEmpty && quickLook.inlineURLs.isEmpty && quickLook.changedItemCount == 1)
    #expect(try await service.prepareQuickLookSelection([renewed]).panelURLs == [document])
    #expect(try await service.thumbnail(for: renewed, in: folder) != nil)
    await #expect(throws: TextComparisonReadFailure.changed) {
        try await service.thumbnail(for: row, in: folder)
    }

    let later = try #require(renewed.modifiedAt).addingTimeInterval(5)
    try FileManager.default.setAttributes([.modificationDate: later], ofItemAtPath: document.path)
    await #expect(throws: TextComparisonReadFailure.changed) {
        try await service.thumbnail(for: renewed, in: folder)
    }

    let link = folder.appendingPathComponent("Alias.pdf")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: document)
    let stale = FileEntry(url: link, name: link.lastPathComponent, kind: .file, byteCount: row.byteCount, modifiedAt: later)
    #expect(try await service.thumbnail(for: stale, in: folder) == nil)
}

@Test func iconAndAVIFThumbnailsUseSupportedRasterRepresentations() throws {
    let icons = [
        ("ico", """
        AAABAAIAEBAAAAEAIABSAAAAJgAAAEBAAAABACAA0QAAAHgAAACJUE5HDQoaCgAAAA1JSERSAAAAEAAAABAIBgAA
        AB/z/2EAAAAZSURBVHicY7ifIvqfEswwasCoAaMGDBcDAPrQVx9351rsAAAAAElFTkSuQmCCiVBORw0KGgoAAAAN
        SUhEUgAAAEAAAABACAYAAACqaXHeAAAAmElEQVR4nO3QMREAIBDAsNeAStwgGWRkoEP2XmedfX82OkBrgA7QGqAD
        tAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0B
        OkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAK0BOkBrgA7QGqADtAboAO0Bb4iB4Y5bZmEAAAAASUVORK5CYII=
        """),
        ("icns", """
        aWNucwAAATtpY3A0AAAAWolQTkcNChoKAAAADUlIRFIAAAAQAAAAEAgGAAAAH/P/YQAAABlJREFUeJxjuJ8i+p8S
        zDBqwKgBowYMFwMA+tBXH3fnWuwAAAAASUVORK5CYIJpY3A2AAAA2YlQTkcNChoKAAAADUlIRFIAAABAAAAAQAgG
        AAAAqmlx3gAAAJhJREFUeJzt0DERACAQwLDXgErcIBlkZKBD9l5nnX1/NjpAa4AO0BqgA7QG6ACtATpAa4AO0Bqg
        A7QG6ACtATpAa4AO0BqgA7QG6ACtATpAa4AO0BqgA7QG6ACtATpAa4AO0BqgA7QG6ACtATpAa4AO0BqgA7QG6ACt
        ATpAa4AO0BqgA7QG6ACtATpAa4AO0BqgA7QG6ADtAW+IgeGOW2ZhAAAAAElFTkSuQmCC
        """),
    ]
    for (kind, encoded) in icons {
        let bytes = try #require(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
        let filename = "Generated." + kind
        let normal = try ArchiveImagePreview.decode(bytes, filename: filename, check: {})
        let compact = try ArchiveImagePreview.decode(bytes, filename: filename, maximumSide: 16, check: {})
        #expect(normal.width == 64 && normal.height == 64 && !normal.showsFirstFrame)
        #expect(compact.width == 16 && compact.image.width == 16)
        #expect(try LocalFileThumbnail.render(bytes, filename: filename, check: {})?.width == 64)
        #expect(throws: ArchiveImagePreviewFailure.self) {
            _ = try LocalFileThumbnail.render(bytes, filename: "Generated.avif", check: {})
        }
    }
    let avif = try #require(Data(base64Encoded: """
        AAAAIGZ0eXBhdmlmAAAAAE1pUHJhdmlmbWlhZm1pZjEAAAEhbWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAcGljdAAA
        AAAAAAAAAAAAAAAAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAAOcGl0bQAAAAAAAQAAACNp
        aW5mAAAAAAABAAAAFWluZmUCAAAAAAEAAGF2MDEAAAAAgWlwcnAAAABgaXBjbwAAABNjb2xybmNseAACAAIABoAA
        AAAMY2xsaQDLAEAAAAAUaXNwZQAAAAAAAAAgAAAAEAAAAAlpcm90AAAAABBwaXhpAAAAAAMICAgAAAAMYXYxQ4EA
        DAAAAAAZaXBtYQAAAAAAAAABAAEGgQIDBYaEAAAAHmlsb2MAAAAARAAAAQABAAAAAQAAAVEAAAApAAAAAW1kYXQA
        AAAAAAAAORIACg0AAAACH/z/+BAgIGhAMhYQAZIACCCCILUTJ0GMM9kuLsICVG1g
        """, options: .ignoreUnknownCharacters))
    let decoded = try #require(try LocalFileThumbnail.render(avif, filename: "Generated.avif", check: {}))
    #expect(decoded.width == 32 && decoded.height == 16)
}

@Test func officeThumbnailUsesOnlyItsBoundedEmbeddedRasterPreview() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let canvas = try #require(CGContext(data: nil, width: 48, height: 24, bitsPerComponent: 8,
        bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    canvas.setFillColor(CGColor(red: 0.25, green: 0.5, blue: 0.75, alpha: 1))
    canvas.fill(CGRect(x: 0, y: 0, width: 48, height: 24))
    let image = try #require(canvas.makeImage())
    let miniature = NSMutableData()
    let encoder = try #require(CGImageDestinationCreateWithData(miniature as CFMutableData, "public.png" as CFString, 1, nil))
    CGImageDestinationAddImage(encoder, image, nil)
    #expect(CGImageDestinationFinalize(encoder))
    let thumbnailPath = "media/front-page.PNG"
    let relationship = "http://schemas.openxmlformats.org/package/2006/relationships"
    func relations(_ entries: String) -> GeneratedZIP.Member {
        .init("_rels/.rels", bytes: Data("<?xml version='1.0' encoding='UTF-8'?><Relationships xmlns='\(relationship)'>\(entries)</Relationships>".utf8))
    }
    let reference = "<Relationship Id='thumb' Type='\(relationship)/metadata/thumbnail' Target='/\(thumbnailPath)'/>"
    let base: [GeneratedZIP.Member] = [.init("[Content_Types].xml"), .init("word/document.xml")]
    let package = base + [relations(reference)]
    let preview = GeneratedZIP.Member(thumbnailPath, bytes: miniature as Data)
    let accepted = GeneratedZIP.bytes(package + [preview])
    let expected = fixture.root.appendingPathComponent("Generated.docx")
    try accepted.write(to: expected, options: .withoutOverwriting)
    try GeneratedZIP.bytes(package).write(to: fixture.root.appendingPathComponent("Without.docx"), options: .withoutOverwriting)
    try accepted.write(to: fixture.root.appendingPathComponent("WrongType.pptx"), options: .withoutOverwriting)
    try GeneratedZIP.bytes(package + [.init(thumbnailPath, mode: 0xa000, bytes: miniature as Data)])
        .write(to: fixture.root.appendingPathComponent("Link.docx"), options: .withoutOverwriting)
    let mismatch = reference.replacingOccurrences(of: thumbnailPath, with: "media/front-page.jpeg")
    try GeneratedZIP.bytes(base + [relations(mismatch), .init("media/front-page.jpeg", bytes: miniature as Data)])
        .write(to: fixture.root.appendingPathComponent("WrongImage.docx"), options: .withoutOverwriting)
    for (name, markup) in [
        ("Unlinked", ""),
        ("Duplicate", reference + reference),
        ("External", reference.replacingOccurrences(of: "Target=", with: "TargetMode='External' Target=")),
        ("Traversal", reference.replacingOccurrences(of: "/" + thumbnailPath, with: "media/../" + thumbnailPath)),
        ("DTD", "<!DOCTYPE Relationships>" + reference)
    ] {
        try GeneratedZIP.bytes(base + [relations(markup), preview])
            .write(to: fixture.root.appendingPathComponent(name + ".docx"), options: .withoutOverwriting)
    }
    let misplacedImage = GeneratedZIP.Member("docProps/thumbnail.png", bytes: miniature as Data)
    try GeneratedZIP.bytes(base + [relations(""), misplacedImage])
        .write(to: fixture.root.appendingPathComponent("GuessOnly.docx"), options: .withoutOverwriting)
    let openParts: [GeneratedZIP.Member] = [.init("content.xml"), .init("META-INF/manifest.xml"),
        .init("Thumbnails/thumbnail.png", bytes: miniature as Data)]
    var validPackages = [expected: accepted]
    for (ext, subtype) in [("odt", "text"), ("ods", "spreadsheet"), ("odp", "presentation")] {
        let mime = GeneratedZIP.Member("mimetype", bytes: Data("application/vnd.oasis.opendocument.\(subtype)".utf8))
        let content = GeneratedZIP.bytes([mime] + openParts)
        let document = fixture.root.appendingPathComponent("Generated.\(ext)")
        try content.write(to: document, options: .withoutOverwriting)
        validPackages[document] = content
    }
    let differentMime = GeneratedZIP.Member("mimetype", bytes: Data("application/vnd.oasis.opendocument.fake".utf8))
    try GeneratedZIP.bytes([differentMime] + openParts)
        .write(to: fixture.root.appendingPathComponent("WrongType.odt"), options: .withoutOverwriting)
    try GeneratedZIP.bytes(openParts)
        .write(to: fixture.root.appendingPathComponent("NoType.odt"), options: .withoutOverwriting)
    let reader = LocalFileSystem()
    let entries = try await listing(reader, fixture.root).0
    for entry in entries {
        if let bytes = validPackages[entry.url] {
            let rendered = try #require(try await reader.thumbnail(for: entry, in: fixture.root))
            #expect(rendered.width == rendered.height * 2 && rendered.width <= 192)
            if entry.url.pathExtension == "docx" {
                guard case .nativeQuickLook = try await reader.prepareInlinePreview(entry) else {
                    Issue.record("Expected to retain the native Office renderer"); continue
                }
            } else {
                guard case .embeddedDocumentThumbnail(let embedded) = try await reader.prepareInlinePreview(entry) else {
                    Issue.record("Expected exact OpenDocument embedded preview"); continue
                }
                #expect(embedded.width == 48 && embedded.height == 24)
            }
            let onlineDocument = FileEntry(url: entry.url, name: entry.name, kind: .file, byteCount: entry.byteCount,
                                           modifiedAt: entry.modifiedAt, isDataless: true)
            guard case .onlineOnly(let documentToCheck?) = try await reader.prepareInlinePreview(onlineDocument),
                  case .embeddedDocumentThumbnail(let embedded)? = try await reader.prepareAvailableInlinePreview(onlineDocument,
                    onlineFile: documentToCheck, asSourceText: false)?.preview else {
                Issue.record("The provider document should use its embedded thumbnail"); continue
            }
            #expect(embedded.width == 48 && embedded.height == 24)
            #expect(try Data(contentsOf: entry.url) == bytes)
        } else {
            #expect((try? await reader.thumbnail(for: entry, in: fixture.root)) == nil)
            if entry.url.pathExtension == "odt" {
                guard case .metadataOnly = try await reader.prepareInlinePreview(entry) else {
                    Issue.record("Missing or mismatched OpenDocument media type reached the preview"); continue
                }
            }
        }
    }
    #expect(Set(entries.map(\.url)).isSuperset(of: validPackages.keys))
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path).count == 16)

    let provider = try fixture.directory("CloudStorage")
    for (original, bytes) in validPackages {
        let source = provider.appendingPathComponent(original.lastPathComponent)
        try bytes.write(to: source, options: .withoutOverwriting)
        let resident = FileEntry(url: source, name: source.lastPathComponent, kind: .file, byteCount: Int64(bytes.count))
        if case .embeddedDocumentThumbnail(let thumbnail) = try await reader.prepareInlinePreview(resident) {
            #expect(thumbnail.width == 48 && thumbnail.height == 24)
        } else { Issue.record("A resident provider package should use its embedded thumbnail") }
        let placeholder = FileEntry(url: source, name: source.lastPathComponent, kind: .file,
                                    byteCount: Int64(bytes.count), isDataless: true)
        #expect(try await reader.thumbnail(for: placeholder, in: provider) == nil)
        guard case .onlineOnly(let selected?) = try await reader.prepareInlinePreview(placeholder),
              case .embeddedDocumentThumbnail(let thumbnail)? = try await reader.prepareAvailableInlinePreview(placeholder,
                onlineFile: selected, asSourceText: false)?.preview else {
            Issue.record("The selected provider package did not show its embedded thumbnail"); continue
        }
        #expect(thumbnail.width == 48 && thumbnail.height == 24)
        #expect(try Data(contentsOf: source) == bytes)
    }
}

@Test func inlineSourcePreviewKeepsCheckedIdentityAndTextBounds() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let source = fixture.root.appendingPathComponent("Source.json")
    let bytes = Data([0xEF, 0xBB, 0xBF]) + Data("{\r\n  \"name\": \"🧭\"\r\n}\r\n".utf8)
    try bytes.write(to: source, options: .withoutOverwriting)
    try Data([0x66, 0x00, 0x67]).write(to: fixture.root.appendingPathComponent("Binary.json"), options: .withoutOverwriting)
    try Data(repeating: 0x61, count: (64 << 10) + 1)
        .write(to: fixture.root.appendingPathComponent("Long.json"), options: .withoutOverwriting)
    try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("Link.json"), withDestinationURL: source)
    let fileSystem = LocalFileSystem()
    let items = try await listing(fileSystem, fixture.root).0
    let selected = try #require(items.first(where: { $0.name == "Source.json" }))
    guard case .metadataOnly = try await fileSystem.prepareInlinePreview(selected),
          case .sourceText(let document, let edit, nil) = try await fileSystem.prepareInlinePreview(selected, asSourceText: true) else {
        Issue.record("Only an explicit source preview should read this type"); return
    }
    #expect(document.text == "{\n  \"name\": \"🧭\"\n}\n" && document.encoded == bytes)
    #expect(try Data(contentsOf: source) == bytes)
    for entry in items where entry.name != "Source.json" {
        guard case .metadataOnly = try await fileSystem.prepareInlinePreview(entry, asSourceText: true) else {
            Issue.record("An unsupported source item reached the preview"); continue
        }
    }
    let cloud = FileEntry(url: source, name: selected.name, kind: .file, isDataless: true)
    guard case .onlineOnly = try await fileSystem.prepareInlinePreview(cloud, asSourceText: true) else {
        Issue.record("Known online-only source acquired a body renderer"); return
    }
    let resources = try source.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeTypeNameKey])
    let localAPFS = resources.volumeIsLocal == true && resources.volumeIsReadOnly == false
        && resources.volumeTypeName?.lowercased() == "apfs"
    let history = fixture.root.appendingPathComponent("History", isDirectory: true)
    try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)
    let operations = RecoverableFileOperations(journalDirectory: history)
    if localAPFS {
        let selection = try #require(edit)
        let matched = try await operations.readLocalTextDocument(at: source, matching: selection)
        #expect(matched.bytes == bytes)
    } else { #expect(edit == nil) }
    try Data("[]\n".utf8).write(to: source, options: .atomic)
    if let edit {
        do {
            _ = try await operations.readLocalTextDocument(at: source, matching: edit)
            Issue.record("A replacement read as the item already shown in Preview")
        } catch FileOperationFailure.sourceChanged { }
    }
    guard case .metadataOnly = try await fileSystem.prepareInlinePreview(selected, asSourceText: true) else {
        Issue.record("A stale source entry reached the body renderer"); return
    }
}

@Test func extensionlessPreviewIdentifiesSelectedBinaryAndText() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let pdf = fixture.root.appendingPathComponent("Report")
    let source = fixture.root.appendingPathComponent("Program")
    let original = Data("pub fn answer() -> u32 { 42 }\n".utf8)
    try Data("%PDF-1.7\n".utf8).write(to: pdf, options: .withoutOverwriting)
    try original.write(to: source, options: .withoutOverwriting)
    let fileSystem = LocalFileSystem()
    let rows = try await listing(fileSystem, fixture.root).0
    let report = try #require(rows.first(where: { $0.url == pdf }))
    let program = try #require(rows.first(where: { $0.url == source }))
    guard case .metadataOnly(let explanation) = try await fileSystem.prepareInlinePreview(report),
          case .sourceText(let text, _, nil) = try await fileSystem.prepareInlinePreview(program) else {
        Issue.record("Expected an identified binary and a bounded text preview"); return
    }
    #expect(explanation.contains(".pdf"))
    #expect(text.encoded == original)
    try original.write(to: source, options: .atomic)
    guard case .metadataOnly = try await fileSystem.prepareInlinePreview(program) else {
        Issue.record("A stale selected row reached the extensionless renderer"); return
    }
}

@Test func inlineBinaryPropertyListPreviewUsesReadOnlyBoundedXML() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let source = fixture.root.appendingPathComponent("Example.plist")
    let original = try PropertyListSerialization.data(fromPropertyList: ["Name": "Compass 🧭", "Enabled": true,
        "Options": ["Count": 4], "Bytes": Data([0, 1, 2])], format: .binary, options: 0)
    try original.write(to: source, options: .withoutOverwriting)
    let invalid = fixture.root.appendingPathComponent("Invalid.plist")
    try Data("bplist00 invalid".utf8).write(to: invalid, options: .withoutOverwriting)
    let tooDeep = fixture.root.appendingPathComponent("TooDeep.plist")
    let nested = (0..<35).reduce("leaf" as Any) { child, _ in [child] }
    try PropertyListSerialization.data(fromPropertyList: nested, format: .binary, options: 0)
        .write(to: tooDeep, options: .withoutOverwriting)
    let tooExpanded = fixture.root.appendingPathComponent("Expanded.plist")
    let sharedValue = String(repeating: "Generated shared value. ", count: 32)
    let repeated = Array(repeating: sharedValue, count: 40)
    let compact = try PropertyListSerialization.data(fromPropertyList: repeated, format: .binary, options: 0)
    #expect(compact.count < 64 << 10)
    try compact.write(to: tooExpanded, options: .withoutOverwriting)
    let tooMany = fixture.root.appendingPathComponent("ManyObjects.plist")
    let many = try PropertyListSerialization.data(fromPropertyList: (0..<2_048).map { "Item \($0)" }, format: .binary, options: 0)
    #expect(many.count < 64 << 10)
    try many.write(to: tooMany, options: .withoutOverwriting)
    let plain = fixture.root.appendingPathComponent("Plain.plist")
    let plainBytes = try PropertyListSerialization.data(fromPropertyList: ["Enabled": true], format: .xml, options: 0)
    try plainBytes.write(to: plain, options: .withoutOverwriting)
    let system = LocalFileSystem()
    let rows = try await listing(system, fixture.root).0
    let selected = try #require(rows.first(where: { $0.url == source }))
    guard case .binaryPropertyList(let xml, let copy?) = try await system.prepareInlinePreview(selected),
          let document = copy.convertedPropertyList else {
        Issue.record("The selected binary property list should have a bounded read-only form"); return
    }
    #expect(xml.hasPrefix("<plist ") && xml.contains("Compass 🧭") && xml.contains("<true/>") && xml.contains("<integer>4</integer>"))
    #expect(document.text.hasPrefix("<?xml ") && !document.text.contains("<!DOCTYPE"))
    let parsed = try #require(PropertyListSerialization.propertyList(from: document.encoded, format: nil) as? NSDictionary)
    #expect(parsed["Name"] as? String == "Compass 🧭")
    #expect(parsed["Bytes"] as? Data == Data([0, 1, 2]))
    let otherLink = fixture.root.appendingPathComponent("Linked.plist")
    try FileManager.default.linkItem(at: source, to: otherLink)
    guard case .binaryPropertyList(_, nil) = try await system.prepareInlinePreview(selected) else {
        Issue.record("A multiply linked binary property list should only render"); return
    }
    try FileManager.default.removeItem(at: otherLink)
    #expect(try Data(contentsOf: source) == original)
    let selectedPlain = try #require(rows.first(where: { $0.url == plain }))
    guard case .sourceText(let value, _, _) = try await system.prepareInlinePreview(selectedPlain, asSourceText: true) else {
        Issue.record("An XML property list should keep its ordinary source preview"); return
    }
    #expect(value.encoded == plainBytes)
    for refused in rows where [invalid, tooDeep, tooExpanded].contains(refused.url) {
        guard case .metadataOnly = try await system.prepareInlinePreview(refused) else {
            Issue.record("Invalid or over-budget property list reached the renderer"); continue
        }
    }
    let table = try #require(rows.first(where: { $0.url == tooMany }))
    guard case .metadataOnly(let caption) = try await system.prepareInlinePreview(table) else {
        Issue.record("The oversized declared object table reached decoding")
        return
    }
    #expect(caption == "This binary property list has too many objects to preview.")
    let dataless = FileEntry(url: source, name: selected.name, kind: .file, isDataless: true)
    guard case .onlineOnly = try await system.prepareInlinePreview(dataless) else {
        Issue.record("An online-only property list reached the renderer"); return
    }
}

@Test(arguments: ["gz", "bz2", "xz", "br"])
func inlineStandaloneCompressedPreviewReadsCompleteBoundedTextWithoutEditAuthority(_ suffix: String) async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let codec: TARCompressedCodec? = switch suffix {
    case "gz": .gzip
    case "bz2": .bzip2
    case "xz": .xz
    default: nil
    }
    func encode(_ raw: Data) throws -> Data {
        guard let codec else {
            var buffer = Data(count: raw.count + 128)
            let size = raw.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                buffer.withUnsafeMutableBytes { output in
                    compression_encode_buffer(output.bindMemory(to: UInt8.self).baseAddress!, output.count,
                        input.bindMemory(to: UInt8.self).baseAddress!, input.count, nil, COMPRESSION_BROTLI)
                }
            }
            try #require(size > 0)
            return buffer.prefix(size)
        }
        var encoded = Data()
        let writer = try CompressedArchiveEncoder(maximumRaw: UInt64(raw.count), maximumEncoded: 128 << 10,
            level: 6, codec: codec, check: {}) { encoded.append(contentsOf: $0) }
        try writer.write(raw)
        try writer.finish(rawBytes: UInt64(raw.count), encodedBytes: { UInt64(encoded.count) })
        return encoded
    }
    let text = Data("Generated compressed text 🧭\r\n".utf8)
    let member = try encode(text)
    var damaged = member
    if codec == nil { damaged[0] = 0x11 } // Reserved standard stream prefix.
    else { damaged[suffix == "gz" ? damaged.count - 8 : 0] ^= 1 }
    let packed = if codec == .xz { member + Data(repeating: 0, count: 4) }
        else { codec == nil ? member : member + member }
    let accepted = fixture.root.appendingPathComponent("Journal.txt." + suffix.uppercased())
    try packed.write(to: accepted, options: .withoutOverwriting)
    let tooMany = (0..<(codec == .xz || codec == nil ? 2 : 17)).reduce(into: Data()) { bytes, _ in bytes.append(member) }
    for (name, data) in [("Damaged.txt", damaged), ("Truncated.txt", Data(member.dropLast())),
                         ("Binary", try encode(Data([0xFF, 0x00]))),
                         ("Expanded.txt", try encode(Data(repeating: 65, count: (64 << 10) + 1))),
                         ("Packed.txt", Data(repeating: 0, count: (128 << 10) + 1)),
                         ("Too many streams.txt", tooMany), ("Bundle.tar", member)] {
        try data.write(to: fixture.root.appendingPathComponent(name + "." + suffix), options: .withoutOverwriting)
    }
    if codec == nil {
        try (member + Data([0])).write(to: fixture.root.appendingPathComponent("Trailing.txt.br"), options: .withoutOverwriting)
    }
    let fs = LocalFileSystem()
    let rows = try await listing(fs, fixture.root).0
    let selected = try #require(rows.first(where: { $0.url == accepted }))
    guard case .sourceText(let document, editingSelection: nil, copySelection: nil) = try await fs.prepareInlinePreview(selected) else {
        Issue.record("The selected compressed file did not produce checked read-only text"); return
    }
    #expect(document.encoded == (codec == .xz || codec == nil ? text : text + text))
    #expect(try Data(contentsOf: accepted) == packed)
    for row in rows where row.url != accepted && row.url.pathExtension == suffix {
        guard case .metadataOnly = try await fs.prepareInlinePreview(row) else {
            Issue.record("A damaged, unsupported or oversized stream reached the renderer"); continue
        }
    }
    if codec == nil {
        let boundary = fixture.root.appendingPathComponent("At preview limit.txt.br")
        let raw = Data(repeating: 65, count: 64 << 10)
        try encode(raw).write(to: boundary, options: .withoutOverwriting)
        let fresh = try await listing(fs, fixture.root).0
        guard let row = fresh.first(where: { $0.url == boundary }),
              case .sourceText(let edge, editingSelection: nil, copySelection: nil) = try await fs.prepareInlinePreview(row) else {
            Issue.record("An exact 64 KiB Brotli stream should fit the preview"); return
        }
        #expect(edge.encoded == raw)
    }
    let unobserved = FileEntry(url: accepted, name: accepted.lastPathComponent, kind: .file)
    guard case .metadataOnly = try await fs.prepareInlinePreview(unobserved) else {
        Issue.record("An unobserved compressed file reached the renderer"); return
    }
    let retained = fixture.root.appendingPathComponent("Retained original")
    try FileManager().moveItem(at: accepted, to: retained)
    try packed.write(to: accepted, options: .withoutOverwriting)
    guard case .metadataOnly = try await fs.prepareInlinePreview(selected) else {
        Issue.record("A replaced compressed file reached the renderer from an old listing"); return
    }
}

@Test func fileChecksumStreamsOnlyItsExactSelectedFile() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let folder = try fixture.directory("Selected"), replacement = try fixture.directory("Replacement")
    let file = folder.appendingPathComponent("Fixture.bin")
    let data = Data((0..<(600 << 10)).map { UInt8($0 % 233) })
    try data.write(to: file, options: .withoutOverwriting)
    let linked = replacement.appendingPathComponent(file.lastPathComponent)
    try FileManager().linkItem(at: file, to: linked)
    var metadata = stat()
    try #require(lstat(file.path, &metadata) == 0)
    let selection = try #require(LocalFileChecksumSelection(matching: file, observed: metadata))
    let expected = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    #expect(try await LocalFileSystem().sha256(for: selection) == expected)
    var passes = 0
    #expect(throws: CancellationError.self) {
        try selection.compute {
            passes += 1
            if passes == 3 { throw CancellationError() }
        }
    }
    var onlineOnly = metadata
    onlineOnly.st_flags |= UInt32(SF_DATALESS)
    #expect(LocalFileChecksumSelection(matching: file, observed: onlineOnly) == nil)
    let manager = FileManager()
    try manager.moveItem(at: folder, to: fixture.root.appendingPathComponent("Retained"))
    try manager.moveItem(at: replacement, to: folder)
    await #expect(throws: LocalStorageError.self) { try await LocalFileSystem().sha256(for: selection) }
    #expect(try Data(contentsOf: file) == data)
}

@Test func localUTF16SourcePreviewPreservesBytesAndExistingCloudAdmission() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let provider = fixture.root.appendingPathComponent("CloudStorage", isDirectory: true)
    try FileManager.default.createDirectory(at: provider, withIntermediateDirectories: false)
    let name = "Local.strings", source = fixture.root.appendingPathComponent(name)
    let bytes = Data([0xff, 0xfe]) + (try #require("\"title\" = \"旅\";\r\n".data(using: .utf16LittleEndian)))
    try bytes.write(to: source, options: .withoutOverwriting)
    try bytes.write(to: provider.appendingPathComponent(name), options: .withoutOverwriting)
    let system = LocalFileSystem()
    let rows = try await listing(system, fixture.root).0
    let local = try #require(rows.first { $0.url == source })
    guard case .sourceText(let document, let selected?, nil) = try await system.prepareInlinePreview(local, asSourceText: true) else {
        Issue.record("Local UTF-16 source Preview did not offer its checked local editor selection")
        return
    }
    #expect(document.encoded == bytes && document.format.encoding == .utf16LittleEndian && selected.url == source)
    let remoteRows = try await listing(system, provider).0
    let cloud = try #require(remoteRows.first { $0.name == name })
    guard case .metadataOnly = try await system.prepareInlinePreview(cloud, asSourceText: true) else {
        Issue.record("The local file encoding change broadened the cloud Preview reader")
        return
    }
}

@Test func inlineICloudDownloadRechecksTheSelectedItemBeforeStarting() throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let source = try fixture.file("Online.txt")
    let entry = FileEntry(url: source, name: source.lastPathComponent, kind: .file,
                          byteCount: 7, isDataless: true)
    #expect(try InlineOnlineFile.prepare(entry, check: {}, availability: { _ in nil }) == nil)
    let prepared = try InlineOnlineFile.prepare(entry, check: {}, availability: { _ in .requestable(.download) })
    let selection = try #require(prepared)
    let observing = try #require(try InlineOnlineFile.prepare(entry, check: {}, availability: { _ in .observe }))
    let stale = try #require(try InlineOnlineFile.prepare(entry, check: {}, availability: { _ in .requestable(.latestVersion) }))
    #expect(selection.downloadAction == .download && !observing.canRequest && stale.downloadAction == .latestVersion)
    #expect(stale.canPreviewOlderText && !selection.canPreviewOlderText && !observing.canPreviewOlderText)
    var olderChecks = 0
    let oldCopy = try stale.readOlderText(for: entry, check: {}, readStatus: { url, native, dataless in
        #expect(url == source && native && !dataless)
        #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        olderChecks += 1
        return (.olderCopy, .latestVersion)
    })
    let sourceBytes = try Data(contentsOf: source)
    #expect(olderChecks == 2 && oldCopy.encoded == sourceBytes)
    olderChecks = 0
    #expect(throws: LocalStorageError.self) {
        try stale.readOlderText(for: entry, check: {}, readStatus: { _, _, _ in
            olderChecks += 1
            return olderChecks == 1 ? (.olderCopy, .latestVersion) : (.current, nil)
        })
    }
    #expect(olderChecks == 2)
    var submitted: [String] = []
    try selection.request(check: {}, availability: { _ in .requestable(.download) }, start: { submitted.append($0.path) })
    #expect(submitted == [source.path])

    try selection.request(check: {}, availability: { _ in .observe }, start: { submitted.append($0.path) })
    #expect(submitted == [source.path])
    try stale.request(check: {}, availability: { _ in .requestable(.latestVersion) }, start: { submitted.append($0.path) })
    try stale.request(check: {}, availability: { _ in .observe }, start: { submitted.append($0.path) })
    #expect(try !stale.request(check: {}, availability: { _ in .requestable(.download) }, start: { submitted.append($0.path) }))
    #expect(try !selection.request(check: {}, availability: { _ in .requestable(.latestVersion) }, start: { submitted.append($0.path) }))
    #expect(submitted == [source.path, source.path])
    #expect(throws: InlineOnlineFile.ICloudDownloadFailure.requestRejected) {
        try selection.request(check: {}, availability: { _ in .requestable(.download) }, start: { _ in throw CocoaError(.fileReadNoPermission) })
    }
    #expect(throws: LocalStorageError.self) {
        try observing.request(check: {}, availability: { _ in .requestable(.download) }, start: { submitted.append($0.path) })
    }
    for state: LocalCloudAvailability.Download in [.requested, .downloading, .olderCopy, .onlineOnly, .unknown] {
        let observation = try selection.observeAvailability(for: entry, check: {}, readStatus: { _, iCloud, _ in
            #expect(iCloud)
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD) == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            return (state, nil)
        })
        #expect(observation.download == state && observation.file == nil && observation.request == nil)
    }
    let eligibility = try observing.observeAvailability(for: entry, check: {}, readStatus: { _, _, _ in (.olderCopy, .latestVersion) })
    #expect(eligibility.download == .olderCopy && eligibility.file == nil && eligibility.request == stale)
    let unavailableMetadata = try selection.observeAvailability(for: entry, check: {}, readStatus: { _, _, _ in
        throw CocoaError(.fileReadUnknown)
    })
    #expect(unavailableMetadata.download == .unknown && unavailableMetadata.file == nil && unavailableMetadata.request == nil)
    #expect(throws: CancellationError.self) {
        try selection.observeAvailability(for: entry, check: {}, readStatus: { _, _, _ in throw CancellationError() })
    }
    #expect(throws: InlineOnlineFile.ICloudDownloadFailure.downloadFailed) {
        try selection.observeAvailability(for: entry, check: {}, readStatus: { _, _, _ in (.failed, nil) })
    }
    let writer = try FileHandle(forWritingTo: source)
    try writer.write(contentsOf: Data("Received".utf8))
    try writer.close()
    let current: (URL, Bool, Bool) -> InlineOnlineFile.ObservedStatus = { url, iCloud, _ in
        (url == source && iCloud ? .current : .unknown, nil)
    }
    let ready = try selection.observeAvailability(for: entry, check: {}, readStatus: current)
    let available = try #require(ready.file)
    let otherView = try observing.observeAvailability(for: entry, check: {}, readStatus: current)
    #expect(ready.download == .current)
    #expect(otherView.file?.identity == available.identity && otherView.file?.parent.identity == available.parent.identity)
    guard case .sourceText(let received, nil, let copy?) = try InlineFilePreview.prepare(entry, asSourceText: true,
        expecting: available, check: {}) else {
        Issue.record("The checked download did not replace its earlier online-only Preview"); return
    }
    #expect(received.encoded == (try Data(contentsOf: source)) && copy.url == source)
    let other = try fixture.file("Other.txt")
    let otherEntry = FileEntry(url: other, name: other.lastPathComponent, kind: .file, isDataless: true)
    #expect(throws: LocalStorageError.self) {
        try selection.observeAvailability(for: otherEntry, check: {}, readStatus: current)
    }
    #expect(throws: LocalStorageError.self) {
        try selection.observeAvailability(for: entry, check: {}, readStatus: { url, _, _ in
            try Data("Replacement".utf8).write(to: url, options: .atomic)
            throw InlineOnlineFile.ICloudDownloadFailure.downloadFailed
        })
    }
    #expect(throws: LocalStorageError.self) {
        try selection.request(check: {}, availability: { _ in .requestable(.download) }, start: { submitted.append($0.path) })
    }
    #expect(throws: LocalStorageError.self) {
        try selection.observeAvailability(for: entry, check: {}, readStatus: current)
    }
    #expect(throws: LocalStorageError.self) {
        try InlineFilePreview.prepare(entry, asSourceText: true, expecting: available, check: {})
    }
    #expect(submitted == [source.path, source.path])
}

@Test func inlineProviderAvailabilityChecksOnlyTheSelectedResidentFile() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let file = fixture.root.appendingPathComponent("Provider.txt")
    let bytes = Data("Available now\n".utf8)
    try bytes.write(to: file, options: .withoutOverwriting)
    let system = LocalFileSystem()
    let entry = FileEntry(url: file, name: file.lastPathComponent, kind: .file, isDataless: true)
    guard case .onlineOnly(let fileToCheck?) = try await system.prepareInlinePreview(entry) else {
        Issue.record("An earlier online-only observation must remain a manual check"); return
    }
    #expect(!fileToCheck.isICloud && !fileToCheck.canRequest)
    #expect(throws: LocalStorageError.self) {
        try fileToCheck.request(check: {}, start: { _ in Issue.record("Provider check requested an iCloud download") })
    }
    guard let available = try await system.prepareAvailableInlinePreview(entry, onlineFile: fileToCheck, asSourceText: false),
          case .sourceText(let preview, nil, let copy?) = available.preview else {
        Issue.record("The checked resident file did not produce bounded source text"); return
    }
    #expect(preview.encoded == bytes && available.entry.byteCount == Int64(bytes.count))
    #expect(available.entry.url == file && !available.entry.isDataless && available.entry.modifiedAt != nil)
    #expect(try copy.reread(check: {}).encoded == bytes)
    let provider = try fixture.directory("CloudStorage")
    let operations = RecoverableFileOperations(journalDirectory: fixture.root.appendingPathComponent("Unused History"))
    #expect(try await operations.observeLocalTextCopyDestination(fixture.root).urls == [fixture.root])
    await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) { try await operations.observeLocalTextCopyDestination(provider) }
    let residentURL = provider.appendingPathComponent("Resident.txt")
    try bytes.write(to: residentURL, options: .withoutOverwriting)
    let resident = FileEntry(url: residentURL, name: residentURL.lastPathComponent, kind: .file)
    if case .sourceText(let current, nil, let selected?) = try await system.prepareInlinePreview(resident) {
        #expect(current.encoded == bytes && selected.url == residentURL)
    } else { Issue.record("A resident provider text file should use the bounded source reader") }
    var markedURL = provider.appendingPathComponent("Marked.txt")
    try bytes.write(to: markedURL, options: .withoutOverwriting)
    var protection = URLResourceValues()
    protection.quarantineProperties = [kLSQuarantineAgentNameKey as String: "Generated preview fixture",
        kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
    try markedURL.setResourceValues(protection)
    let marked = FileEntry(url: markedURL, name: markedURL.lastPathComponent, kind: .file)
    guard case .sourceText(let markedText, nil, nil) = try await system.prepareInlinePreview(marked) else {
        Issue.record("Marked text should stay readable in the bounded preview"); return
    }
    #expect(markedText.encoded == bytes)
    try bytes.write(to: file, options: .atomic)
    #expect(throws: FileOperationFailure.sourceChanged) { try copy.reread(check: {}) }
    await #expect(throws: LocalStorageError.self) {
        try await system.prepareAvailableInlinePreview(entry, onlineFile: fileToCheck, asSourceText: false)
    }
}

@Test func inlineProviderPreviewRejectsAChangedParentEvenWithTheSameFile() throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let parent = try fixture.directory("Provider"), replacement = try fixture.directory("Replacement")
    let source = try fixture.file("Provider/Available.txt", text: "Available\n")
    let manager = FileManager()
    try manager.linkItem(at: source, to: replacement.appendingPathComponent(source.lastPathComponent))
    let entry = FileEntry(url: source, name: source.lastPathComponent, kind: .file, isDataless: true)
    let candidate = try InlineOnlineFile.prepare(entry, check: {}, availability: { _ in .finder })
    let online = try #require(candidate)
    let readiness = try online.observeAvailability(for: entry, check: {}, readStatus: { _, _, _ in (.localData, nil) })
    let available = try #require(readiness.file)
    try manager.moveItem(at: parent, to: fixture.root.appendingPathComponent("Retained"))
    try manager.moveItem(at: replacement, to: parent)
    #expect(throws: LocalStorageError.self) {
        try InlineFilePreview.prepare(entry, asSourceText: true, expecting: available, check: {})
    }
}

@Test func linkedFolderNavigationConfinesAndRechecksBothRoots() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let left = try fixture.directory("Left"), right = try fixture.directory("Right")
    let source = try fixture.directory("Left/Sources"), destination = try fixture.directory("Right/Sources")
    let missing = try fixture.directory("Left/Missing")
    let secret = try fixture.directory("Left/.git")
    let outside = try fixture.directory("Outside")
    let linkSource = try fixture.directory("Left/Linked")
    try FileManager().createSymbolicLink(at: right.appendingPathComponent("Linked"), withDestinationURL: outside)
    let system = LocalFileSystem()
    let link = try await system.linkFolderNavigation(left, right)
    #expect(try await system.correspondingFolder(in: link, from: left, visited: source) == destination)
    #expect(try await system.correspondingFolder(in: link, from: right, visited: destination) == source)
    #expect(try await system.correspondingFolder(in: link, from: left, visited: left) == right)
    for invalid in [missing, secret, outside, linkSource] {
        await #expect(throws: LinkedFolderFailure.unavailable) {
            try await system.correspondingFolder(in: link, from: left, visited: invalid)
        }
    }
    try FileManager().moveItem(at: right, to: fixture.root.appendingPathComponent("Earlier Right", isDirectory: true))
    _ = try fixture.directory("Right")
    _ = try fixture.directory("Right/Sources")
    await #expect(throws: LinkedFolderFailure.rootsChanged) {
        try await system.correspondingFolder(in: link, from: left, visited: source)
    }
}

@Test func shallowListingPreservesFixtureAndReportsKinds() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let unicode = try fixture.file("文件 Café 🧭.txt")
    let hidden = try fixture.file(".hidden")
    let folder = try fixture.directory("Folder")
    try Data("nested".utf8).write(to: folder.appendingPathComponent("nested.txt"))
    let package = try fixture.directory("Example.app")
    let link = fixture.root.appendingPathComponent("broken-link")
    try FileManager().createSymbolicLink(at: link, withDestinationURL: fixture.root.appendingPathComponent("absent"))
    let observed = [fixture.root, unicode, hidden, folder, package, link, folder.appendingPathComponent("nested.txt")]
    let before = try observed.map(MetadataSnapshot.init)
    let service = LocalFileSystem(batchSize: 2)
    let (entries, issues) = try await listing(service, fixture.root)
    #expect(entries.count == 4)
    #expect(issues.isEmpty)
    #expect(entries.first { $0.url == unicode }?.kind == .file)
    #expect(entries.first { $0.name == "Folder" }?.kind == .directory)
    #expect(entries.first { $0.name == "Example.app" }?.kind == .package)
    #expect(entries.first { $0.name == "broken-link" }?.kind == .symbolicLink)
    #expect(!entries.contains { $0.name == "nested.txt" })
    let (all, _) = try await listing(service, fixture.root, hidden: true)
    #expect(all.count == 5)
    #expect(all.contains { $0.name == ".hidden" })
    let after = try observed.map(MetadataSnapshot.init)
    #expect(before == after)
}

@Test func boundedOutlineListingKeepsItsRootAndShallowLimit() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let project = try fixture.directory("Project")
    let outside = try fixture.directory("Outside")
    try Data("outside".utf8).write(to: outside.appendingPathComponent("Outside.txt"))
    let nested = try fixture.directory("Project/Nested")
    try Data("inside".utf8).write(to: nested.appendingPathComponent("Inside.txt"))
    _ = try fixture.file("Project/One.txt")
    _ = try fixture.file("Project/Two.txt")
    _ = try fixture.file("Project/.gitignore")
    _ = try fixture.directory("Project/.ssh")
    let link = project.appendingPathComponent("Unresolved link", isDirectory: true)
    try FileManager().createSymbolicLink(at: link, withDestinationURL: outside)
    let fs = LocalFileSystem(batchSize: 1)
    let bounded = try await fs.boundedEntries(in: project, within: project, maximum: 2)
    #expect(!bounded.isComplete && bounded.entries.count == 2)
    let listed = try await fs.boundedEntries(in: project, within: project, showHidden: true)
    #expect(listed.isComplete && listed.hasUnavailableItems)
    #expect(listed.entries.first?.name == "Nested")
    #expect(listed.entries.first { $0.name == "Unresolved link" }?.kind == .symbolicLink)
    #expect(Set(listed.entries.map(\.name)) == ["Nested", "One.txt", "Two.txt", ".gitignore", "Unresolved link"])
    #expect(try await fs.boundedEntries(in: nested, within: project).entries.map(\.name) == ["Inside.txt"])
    await #expect(throws: (any Error).self) { try await fs.boundedEntries(in: link, within: project) }
    await #expect(throws: (any Error).self) { try await fs.boundedEntries(in: outside, within: project) }
}

@Test func batchesAreBoundedAndEmptyIsSuccessful() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let service = LocalFileSystem(batchSize: 3)
    let (empty, issues) = try await listing(service, fixture.root)
    #expect(empty.isEmpty && issues.isEmpty)
    for index in 0..<11 { _ = try fixture.file("item-\(index)") }
    var sizes: [Int] = []
    for try await event in service.entries(in: fixture.root) {
        if case .batch(let entries) = event { sizes.append(entries.count) }
    }
    #expect(sizes == [3, 3, 3, 2])
}

@Test func interruptedListingKeepsItsLastBatchAndReportsTheReadFailure() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let item = try fixture.file("Loaded.txt")
    let service = LocalFileSystem(batchSize: 256)
    var loaded: [URL] = []
    do {
        for try await event in service.entries(in: fixture.root, readNext: { directory in
            if let entry = readdir(directory) { return entry }
            errno = EDEADLK
            return nil
        }) {
            switch event {
            case .batch(let entries): loaded += entries.map(\.url)
            case .finished: Issue.record("The interrupted directory read was reported as complete.")
            }
        }
        Issue.record("The interrupted directory read did not throw.")
    } catch LocalStorageError.onlineOnly {}
    #expect(loaded == [item])
    let (retried, issues) = try await listing(service, fixture.root)
    #expect(retried.map(\.url) == loaded && issues.isEmpty)
}

@Test func missingAndNotDirectoryAreFailures() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let service = LocalFileSystem()
    let file = try fixture.file("regular-file")
    do {
        _ = try await listing(service, fixture.root.appendingPathComponent("missing"))
        Issue.record("Missing location incorrectly succeeded.")
    } catch LocalStorageError.notFound {} catch { Issue.record("Unexpected missing-location error type.") }
    do {
        _ = try await listing(service, file)
        Issue.record("Regular file incorrectly listed as a folder.")
    } catch LocalStorageError.notDirectory {} catch { Issue.record("Unexpected not-directory error type.") }
}

@Test(.enabled(if: geteuid() != 0, "Root bypasses mode-bit access denial; denied behavior is unexercised under root."))
func controlledPermissionDenial() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let restricted = try fixture.directory("restricted")
    try FileManager().setAttributes([.posixPermissions: 0], ofItemAtPath: restricted.path)
    defer { try? FileManager().setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path) }
    do {
        _ = try await listing(LocalFileSystem(), restricted)
        Issue.record("Mode-bit restricted directory incorrectly succeeded.")
    } catch LocalStorageError.accessDenied {} catch { Issue.record("Unexpected permission error type.") }
}

@Test func cancellationStopsConsumerAndAllowsNextListing() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    for index in 0..<1_000 { _ = try fixture.file("item-\(index)") }
    let service = LocalFileSystem(batchSize: 1, maximumConcurrentReads: 1)
    let listingRoot = fixture.root
    let task = Task {
        var received = 0
        for try await event in service.entries(in: listingRoot) {
            try Task.checkCancellation()
            if case .batch = event {
                received += 1
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        return received
    }
    do {
        let received = try await task.value
        #expect(received <= 1)
    } catch is CancellationError {} catch { Issue.record("Unexpected cancellation error type.") }
    #expect(task.isCancelled)
    let empty = try fixture.directory("next-read")
    let (entries, issues) = try await listing(service, empty)
    #expect(entries.isEmpty && issues.isEmpty)
}

@Test func safeErrorMessagesNeverIncludeAssociatedDetails() {
    let error = LocalStorageError.other("sensitive fixture location")
    #expect(!error.userMessage.contains("sensitive"))
}

@Test func unknownVolumeFactsNeverClaimWritableOrCapacity() {
    let volume = VolumeInfo(url: URL(fileURLWithPath: "/fixture/volume"), name: "Unavailable", kind: .unknown)
    #expect(volume.isReadOnly == nil)
    #expect(volume.totalBytes == nil)
    #expect(volume.availableBytes == nil)
}

@Test func listingReportsNativeBirthAndAccessTimesWithoutFollowingLinks() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let target = try fixture.file("target.txt")
    let link = fixture.root.appendingPathComponent("opaque-link.txt")
    try FileManager().createSymbolicLink(at: link, withDestinationURL: target)
    for (url, seconds, nanos) in [(target, 1_700_000_111, 123_456_789), (link, 1_700_000_222, 444_555_666)] {
        let times = [timespec(tv_sec: seconds, tv_nsec: nanos), timespec(tv_sec: seconds + 1, tv_nsec: nanos)]
        let status = times.withUnsafeBufferPointer { values in
            url.withUnsafeFileSystemRepresentation { utimensat(AT_FDCWD, $0!, values.baseAddress!, AT_SYMLINK_NOFOLLOW) }
        }
        try #require(status == 0)
    }
    func metadata(_ url: URL) throws -> stat {
        var value = stat()
        try #require(url.withUnsafeFileSystemRepresentation { lstat($0!, &value) } == 0)
        return value
    }
    func date(_ time: timespec) -> Date {
        Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000)
    }
    let beforeTarget = try metadata(target)
    let beforeLink = try metadata(link)
    let (entries, issues) = try await listing(LocalFileSystem(), fixture.root)
    #expect(issues.isEmpty)
    let fileEntry = try #require(entries.first { $0.name == "target.txt" })
    let linkEntry = try #require(entries.first { $0.name == "opaque-link.txt" })
    let targetBirthIsUnknown = beforeTarget.st_birthtimespec.tv_sec == 0 && beforeTarget.st_birthtimespec.tv_nsec == 0
    #expect(fileEntry.createdAt == (targetBirthIsUnknown ? nil : date(beforeTarget.st_birthtimespec)))
    #expect(fileEntry.accessedAt == date(beforeTarget.st_atimespec))
    #expect(linkEntry.kind == .symbolicLink)
    let linkBirthIsUnknown = beforeLink.st_birthtimespec.tv_sec == 0 && beforeLink.st_birthtimespec.tv_nsec == 0
    #expect(linkEntry.createdAt == (linkBirthIsUnknown ? nil : date(beforeLink.st_birthtimespec)))
    #expect(linkEntry.accessedAt == date(beforeLink.st_atimespec))
    #expect(linkEntry.accessedAt != fileEntry.accessedAt)
    for (url, before) in [(target, beforeTarget), (link, beforeLink)] {
        let after = try metadata(url)
        #expect(after.st_ino == before.st_ino)
        #expect(after.st_atimespec.tv_sec == before.st_atimespec.tv_sec)
        #expect(after.st_atimespec.tv_nsec == before.st_atimespec.tv_nsec)
        #expect(after.st_birthtimespec.tv_sec == before.st_birthtimespec.tv_sec)
        #expect(after.st_birthtimespec.tv_nsec == before.st_birthtimespec.tv_nsec)
        #expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec)
        #expect(after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
    }
}

@Test func creationDateDistinguishesUnknownFromValidEpochAndPreEpochFractions() throws {
    #expect(observedCreationDate(timespec(tv_sec: 0, tv_nsec: 0)) == nil)
    #expect(observedCreationDate(timespec(tv_sec: 1, tv_nsec: -1)) == nil)
    #expect(observedCreationDate(timespec(tv_sec: 1, tv_nsec: 1_000_000_000)) == nil)
    for (seconds, nanos, expected) in [
        (0, 1, 0.000_000_001),
        (0, 999_999_999, 0.999_999_999),
        (-1, 0, -1.0),
        (-1, 500_000_000, -0.5),
        (-1, 999_999_999, -0.000_000_001),
        (1_700_000_123, 123_456_789, 1_700_000_123.123_456_789),
    ] {
        let known = try #require(observedCreationDate(timespec(tv_sec: seconds, tv_nsec: nanos)))
        // Date uses floating-point reference seconds, so exact nanosecond precision is not promised.
        #expect(abs(known.timeIntervalSince1970 - expected) < 0.000_001)
    }
}

@Test func nearestExistingLocationUsesOnlyBoundedEntryMetadata() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let file = try fixture.file("reported.txt")
    let link = fixture.root.appendingPathComponent("dangling-reported-link")
    try FileManager().createSymbolicLink(at: link, withDestinationURL: fixture.root.appendingPathComponent("absent-target"))
    let before = try [fixture.root, file, link].map(MetadataSnapshot.init)
    let service = LocalFileSystem(maximumConcurrentReads: 1)
    #expect(try await service.nearestExistingLocation(to: file) == file)
    #expect(try await service.nearestExistingLocation(to: link) == link)
    #expect(try await service.nearestExistingLocation(to: fixture.root.appendingPathComponent("missing/child")) == fixture.root)
    let nonDirectoryChild = file.appendingPathComponent("not-a-directory-child")
    #expect(try await service.nearestExistingLocation(to: nonDirectoryChild) == file)
    var distant = fixture.root
    for _ in 0..<80 { distant.appendPathComponent("m") }
    let probes = NearestReadGate()
    let absent = try await service.nearestExistingLocation(to: distant, retaining: nil,
        afterProbe: { _ in
            #expect(getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
                    == IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            probes.observed("bound")
        }, didEnqueue: nil)
    #expect(absent == nil && probes.probes("bound") == 64)
    #expect(try [fixture.root, file, link].map(MetadataSnapshot.init) == before)
    do {
        _ = try await service.nearestExistingLocation(to: URL(string: "https://invalid.example/metadata")!)
        Issue.record("Non-file location reached local metadata inspection.")
    } catch LocalStorageError.unavailable {} catch { Issue.record("Unexpected non-file lookup error type.") }
}

@Test func nearestExistingLocationCancellationRetainsBoundedWorkerAndAccessUntilDrain() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let file = try fixture.file("reported.txt")
    let before = try MetadataSnapshot(file)
    let service = LocalFileSystem(maximumConcurrentReads: 1)
    let gate = NearestReadGate()
    var activeLease: NearestReadLease? = NearestReadLease()
    var waitingLease: NearestReadLease? = NearestReadLease()
    let activeProbe = NearestReadLeaseProbe(activeLease)
    let waitingProbe = NearestReadLeaseProbe(waitingLease)
    let active = Task { [retained = activeLease!] in
        defer { gate.finished("active") }
        return try await service.nearestExistingLocation(to: file, retaining: retained,
            afterProbe: { _ in gate.observed("active", block: true) }, didEnqueue: { gate.enqueued("active") })
    }
    activeLease = nil
    defer { active.cancel(); gate.release() }
    try await waitForNearestReadGate { gate.probes("active") == 1 }
    let waiting = Task { [retained = waitingLease!] in
        defer { gate.finished("waiting") }
        return try await service.nearestExistingLocation(to: file, retaining: retained,
            afterProbe: { _ in gate.observed("waiting") }, didEnqueue: { gate.enqueued("waiting") })
    }
    waitingLease = nil
    defer { waiting.cancel() }
    try await waitForNearestReadGate { gate.isEnqueued("waiting") }
    active.cancel(); waiting.cancel()
    let later = Task {
        try await service.nearestExistingLocation(to: file, retaining: nil,
            afterProbe: { _ in gate.observed("later") }, didEnqueue: { gate.enqueued("later") })
    }
    defer { later.cancel() }
    try await waitForNearestReadGate { gate.isEnqueued("later") }
    #expect(gate.probes("waiting") == 0 && gate.probes("later") == 0)
    #expect(!gate.isFinished("active") && !gate.isFinished("waiting"))
    #expect(activeProbe.value != nil && waitingProbe.value != nil)
    gate.release()
    do { _ = try await active.value; Issue.record("Canceled blocked metadata read delivered a stale result.") }
    catch is CancellationError {} catch { Issue.record("Unexpected active metadata cancellation error.") }
    do { _ = try await waiting.value; Issue.record("Canceled queued metadata read delivered a result.") }
    catch is CancellationError {} catch { Issue.record("Unexpected queued metadata cancellation error.") }
    #expect(try await later.value == file)
    #expect(gate.probes("waiting") == 0 && gate.probes("later") == 1)
    try await waitForNearestReadGate { activeProbe.value == nil && waitingProbe.value == nil }
    #expect(try MetadataSnapshot(file) == before)
}

@Test(.enabled(if: geteuid() != 0, "Root bypasses mode-bit access denial; denied behavior is unexercised under root."))
func nearestExistingLocationDoesNotMislabelDeniedAsMissing() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let restricted = try fixture.directory("restricted-nearest-location")
    let file = restricted.appendingPathComponent("reported.txt")
    try Data("owned fixture".utf8).write(to: file, options: .withoutOverwriting)
    try FileManager().setAttributes([.posixPermissions: 0], ofItemAtPath: restricted.path)
    defer { try? FileManager().setAttributes([.posixPermissions: 0o700], ofItemAtPath: restricted.path) }
    do {
        _ = try await LocalFileSystem().nearestExistingLocation(to: file)
        Issue.record("Denied metadata was silently substituted with an ancestor.")
    } catch LocalStorageError.accessDenied {} catch { Issue.record("Unexpected denied metadata error type.") }
}

@Test func nearestExistingLocationAdmissionIsBoundedUntilActualWorkerDrain() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let file = try fixture.file("reported.txt")
    let service = LocalFileSystem(maximumConcurrentReads: 1)
    let gate = NearestReadGate()
    let active = Task {
        try await service.nearestExistingLocation(to: file, retaining: nil,
            afterProbe: { _ in gate.observed("active-cap", block: true) }, didEnqueue: nil)
    }
    var waiting: [Task<URL?, Error>] = []
    defer { active.cancel(); waiting.forEach { $0.cancel() }; gate.release() }
    try await waitForNearestReadGate { gate.probes("active-cap") == 1 }
    for index in 1..<LocalFileSystem.maximumLocationReads {
        let label = "waiting-cap-\(index)"
        waiting.append(Task {
            try await service.nearestExistingLocation(to: file, retaining: nil,
                afterProbe: { _ in gate.observed(label) }, didEnqueue: { gate.enqueued(label) })
        })
    }
    try await waitForNearestReadGate {
        (1..<LocalFileSystem.maximumLocationReads).allSatisfy { gate.isEnqueued("waiting-cap-\($0)") }
    }
    active.cancel(); waiting.forEach { $0.cancel() }
    #expect(service.outstandingLocationReads == LocalFileSystem.maximumLocationReads)
    do {
        _ = try await service.nearestExistingLocation(to: file, acquiring: {
            gate.observed("overflow-acquisition")
            return NearestReadLease()
        })
        Issue.record("Full metadata admission silently accepted overflow.")
    } catch LocalStorageError.busy {} catch { Issue.record("Unexpected metadata admission overflow error.") }
    #expect(gate.probes("overflow-acquisition") == 0)
    var overflowLease: NearestReadLease? = NearestReadLease()
    let overflowProbe = NearestReadLeaseProbe(overflowLease)
    do {
        _ = try await service.nearestExistingLocation(to: file, retaining: overflowLease,
            afterProbe: { _ in gate.observed("overflow") }, didEnqueue: { gate.enqueued("overflow") })
        Issue.record("Full metadata admission retained and enqueued overflow.")
    } catch LocalStorageError.busy {} catch { Issue.record("Unexpected retained metadata admission overflow error.") }
    overflowLease = nil
    #expect(overflowProbe.value == nil && !gate.isEnqueued("overflow") && gate.probes("overflow") == 0)
    gate.release()
    do { _ = try await active.value; Issue.record("Canceled active admission delivered a result.") }
    catch is CancellationError {} catch { Issue.record("Unexpected canceled active admission error.") }
    for request in waiting {
        do { _ = try await request.value; Issue.record("Canceled queued admission delivered a result.") }
        catch is CancellationError {} catch { Issue.record("Unexpected canceled waiting admission error.") }
    }
    #expect((1..<LocalFileSystem.maximumLocationReads).allSatisfy { gate.probes("waiting-cap-\($0)") == 0 })
    try await waitForNearestReadGate { service.outstandingLocationReads == 0 }
    #expect(try await service.nearestExistingLocation(to: file, acquiring: {
        gate.observed("later-acquisition")
        return NearestReadLease()
    }) == file)
    #expect(gate.probes("later-acquisition") == 1)
    let (entries, issues) = try await listing(service, fixture.root)
    #expect(entries.count == 1 && issues.isEmpty)
}

@Test func nearestExistingLocationReleasesAdmissionWhenAccessAcquisitionFailsOrCancels() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let file = try fixture.file("reported.txt")
    let service = LocalFileSystem(maximumConcurrentReads: 1)
    do {
        _ = try await service.nearestExistingLocation(to: file, acquiring: { throw LocalStorageError.accessDenied })
        Issue.record("Failed access acquisition unexpectedly reached lookup.")
    } catch LocalStorageError.accessDenied {} catch { Issue.record("Unexpected acquisition failure type.") }
    #expect(service.outstandingLocationReads == 0)
    let canceled = Task {
        try await service.nearestExistingLocation(to: file, acquiring: {
            withUnsafeCurrentTask { $0?.cancel() }
            return NearestReadLease()
        })
    }
    do { _ = try await canceled.value; Issue.record("Canceled access acquisition reached lookup.") }
    catch is CancellationError {} catch { Issue.record("Unexpected acquisition cancellation type.") }
    #expect(service.outstandingLocationReads == 0)
    #expect(try await service.nearestExistingLocation(to: file) == file)
    #expect(LocalStorageError.busy.userMessage.contains("busy"))
}

@Test func sharedActivityAdmissionWaitsForCancelledFilesystemWorker() async throws {
    let fixture = try Fixture()
    defer { try? fixture.remove() }
    let file = try fixture.file("activity.txt")
    let activity = FileActivityGate()
    let service = LocalFileSystem(maximumConcurrentReads: 1, activityGate: activity)
    let blocked = NearestReadGate()
    let read = Task {
        try await service.nearestExistingLocation(to: file, retaining: nil,
            afterProbe: { _ in blocked.observed("activity", block: true) }, didEnqueue: nil)
    }
    defer { read.cancel(); blocked.release() }
    try await waitForNearestReadGate { blocked.probes("activity") == 1 }
    let token = try #require(activity.closeAdmission())
    read.cancel()
    #expect(activity.activeCount == 1 && !activity.ownsDrainedAdmission(token))
    blocked.release()
    do { _ = try await read.value; Issue.record("Cancelled metadata read returned a result") } catch is CancellationError {}
    #expect(await activity.waitUntilDrained(token))
    #expect(activity.ownsDrainedAdmission(token))
    do { _ = try await service.volumes(); Issue.record("Closed gate admitted volume metadata") }
    catch FileActivityError.admissionClosed {}
    do { _ = try await listing(service, fixture.root); Issue.record("Closed gate admitted listing") }
    catch FileActivityError.admissionClosed {}
    #expect(activity.reopen(token))
    #expect(try await service.nearestExistingLocation(to: file) == file)
}

private final class NearestReadLease: @unchecked Sendable {}
private final class NearestReadLeaseProbe: @unchecked Sendable {
    weak var value: NearestReadLease?
    init(_ value: NearestReadLease?) { self.value = value }
}
private final class NearestReadGate: @unchecked Sendable {
    private let condition = NSCondition()
    private var released = false
    private var probeCounts: [String: Int] = [:]
    private var enqueuedLabels: Set<String> = []
    private var finishedLabels: Set<String> = []
    func observed(_ label: String, block: Bool = false) {
        condition.lock()
        probeCounts[label, default: 0] += 1
        while block && !released { condition.wait() }
        condition.unlock()
    }
    func enqueued(_ label: String) { condition.lock(); enqueuedLabels.insert(label); condition.unlock() }
    func finished(_ label: String) { condition.lock(); finishedLabels.insert(label); condition.unlock() }
    func probes(_ label: String) -> Int { condition.lock(); defer { condition.unlock() }; return probeCounts[label, default: 0] }
    func isEnqueued(_ label: String) -> Bool { condition.lock(); defer { condition.unlock() }; return enqueuedLabels.contains(label) }
    func isFinished(_ label: String) -> Bool { condition.lock(); defer { condition.unlock() }; return finishedLabels.contains(label) }
    func release() { condition.lock(); released = true; condition.broadcast(); condition.unlock() }
}
private func waitForNearestReadGate(_ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(5)
    while !condition(), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
    guard condition() else { throw LocalStorageError.other("Metadata verification gate did not settle.") }
}
