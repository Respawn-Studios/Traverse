import FileOperations
import Foundation
import Testing

@Suite("AdversarialResilienceTests")
struct AdversarialResilienceTests {
    @Test func hostileFilenamesAndMetadataMutationAreHandledSafely() throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/fixtures/adversarial-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 1. Hostile filenames (shell metacharacters, Unicode accents) in BatchRenameRule
        let hostileNames = [
            "$(echo hi).txt",
            "file;echo pwned.txt",
            "report`id`|cat.md",
            "café_résumé.txt"
        ]
        let items = hostileNames.map { BatchRenameName(name: $0, isDirectory: false) }
        let rule = BatchRenameRule.regexReplace(pattern: #"[\$\(\);`\|]"#, with: "_", caseSensitive: true, preserveExtension: true)
        let proposed = try rule.names(for: items)
        #expect(proposed.count == hostileNames.count)
        #expect(proposed.allSatisfy { !$0.contains(";") && !$0.contains("$(") && !$0.contains("|") })

        // 1b. Path traversal, slash-injection, Unicode RLO bidi spoofing, and NUL-byte rejection
        for bad in ["../escape.txt", "dir/file.txt", "$(rm -rf /).txt", "café_\u{202E}txt.exe", "a\0b.txt"] {
            #expect(throws: BatchRenameValidation.unsafeName) {
                _ = try BatchRenameRule.addText(prefix: "p_", suffix: "", preserveExtension: true)
                    .names(for: [BatchRenameName(name: bad, isDirectory: false)])
            }
        }

        // 2. Metadata mutations on a real file succeed cleanly without touching outside root
        let file = root.appendingPathComponent("safe.txt")
        try Data("ok\n".utf8).write(to: file)
        try LocalMetadataMutation.setFinderTags(["Blue", "Green"], at: file)
        #expect(LocalMetadataMutation.readFinderTags(at: file) == ["Blue", "Green"])
        try LocalMetadataMutation.setPOSIXPermissions(0o640, at: file)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        #expect((mode & 0o777) == 0o640)
    }

    @Test func fiftyConcurrentBatchRenameStormsNeverRace() async throws {
        let items = (0..<30).map { BatchRenameName(name: "IMG_\($0).JPG", isDirectory: false) }
        let rule = BatchRenameRule.chain([
            .regexReplace(pattern: #"IMG_(\d+)"#, with: "photo-$1", caseSensitive: true, preserveExtension: true),
            .changeCase(style: .lowercase, preserveExtension: false),
            .extensionChange(.replace("webp"))
        ])

        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<50 {
                group.addTask {
                    let result = try rule.names(for: items)
                    return result.count
                }
            }
            var total = 0
            for try await count in group {
                #expect(count == 30)
                total += 1
            }
            #expect(total == 50)
        }
    }
}
