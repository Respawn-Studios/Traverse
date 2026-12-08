import Foundation
import Search
import Testing

@Suite("LocalContentSearchTests")
struct LocalContentSearchTests {
    @Test func findsPlainAndRegexMatchesWhileSkippingBinariesAndSymlinks() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/fixtures/content-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let note = root.appendingPathComponent("notes.txt")
        try Data("alpha line\nTraverse Power Search 2026\nomega line\n".utf8).write(to: note)

        let binary = root.appendingPathComponent("blob.bin")
        try Data([0x00, 0x01, 0x02] + Array("Traverse Power Search".utf8)).write(to: binary)

        let link = root.appendingPathComponent("alias.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: note)

        let plain = try await LocalContentSearch.search(query: "power search", in: root)
        #expect(plain.matches.count == 1)
        #expect(plain.matches.first?.lineNumber == 2)
        #expect(plain.matches.first?.relativePath == "notes.txt")

        let rx = try await LocalContentSearch.search(
            query: "Power\\s+Search\\s+\\d{4}",
            in: root,
            options: ContentSearchOptions(caseSensitive: true, useRegex: true)
        )
        #expect(rx.matches.count == 1)
        #expect(rx.matches.first?.lineNumber == 2)
    }
}
