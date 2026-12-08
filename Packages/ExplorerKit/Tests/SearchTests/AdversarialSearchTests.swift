import Foundation
import Search
import Testing

@Suite("AdversarialSearchTests")
struct AdversarialSearchTests {
    @Test func rejectsMalformedRegexAndSkipsEscapingSymlinksAndBinaries() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/fixtures/adversarial-search-\(UUID().uuidString)", isDirectory: true)
        let outside = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/fixtures/adversarial-outside-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: outside)
        }

        let secret = outside.appendingPathComponent("secret.txt")
        try Data("TOP_SECRET_CANARY_999\n".utf8).write(to: secret)
        let escapingLink = root.appendingPathComponent("escape.txt")
        try FileManager.default.createSymbolicLink(at: escapingLink, withDestinationURL: secret)

        let binary = root.appendingPathComponent("binary.dat")
        try Data([0x00, 0xFF, 0xFE] + Array("TOP_SECRET_CANARY_999".utf8)).write(to: binary)

        let safe = root.appendingPathComponent("safe.md")
        try Data("normal line\nSAFE_TOKEN_42\n".utf8).write(to: safe)

        let leakCheck = try await LocalContentSearch.search(query: "TOP_SECRET_CANARY_999", in: root)
        #expect(leakCheck.matches.isEmpty)

        let safeCheck = try await LocalContentSearch.search(query: "SAFE_TOKEN_42", in: root)
        #expect(safeCheck.matches.count == 1)

        // Malformed regex must fail cleanly with a thrown error rather than crashing
        var threwMalformed = false
        do {
            _ = try await LocalContentSearch.search(
                query: "[unclosed(group",
                in: root,
                options: ContentSearchOptions(useRegex: true)
            )
        } catch {
            threwMalformed = true
        }
        #expect(threwMalformed)
    }

    @Test func honorsImmediateCancellation() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/fixtures/cancel-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        for i in 0..<25 {
            try Data("line \(i) needle\n".utf8).write(to: root.appendingPathComponent("f_\(i).txt"))
        }

        let task = Task {
            try await LocalContentSearch.search(query: "needle", in: root)
        }
        task.cancel()
        do {
            _ = try await task.value
        } catch is CancellationError {
            // Expected cancellation path
        }
    }
}
