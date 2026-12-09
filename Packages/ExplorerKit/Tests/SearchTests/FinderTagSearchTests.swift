import Darwin
import ExplorerCore
import Foundation
@testable import Search
import Testing

@Suite("FinderTagSearch")
struct FinderTagSearchTests {
    @Test("SpotlightFilenamePlan builds kMDItemUserTags predicate for tag-only and combined queries")
    func spotlightTagPredicate() throws {
        let tagOnly = try SearchRequest(filename: "", finderTag: "Red")
        #expect(SpotlightFilenamePlan.expression(tagOnly) == "kMDItemUserTags == \"Red\"cd")

        let combined = try SearchRequest(filename: "invoice", finderTag: "Client \"A\"")
        let expr = SpotlightFilenamePlan.expression(combined)
        #expect(expr.contains("kMDItemUserTags == \"Client \\\"A\\\"\"cd"))
        #expect(expr.contains("kMDItemFSName == \"*invoice*\"cd"))
    }

    @Test("SearchRequest matches Finder tags case-insensitively and rejects invalid tags")
    func requestMatchesAndValidatesTag() throws {
        let req = try SearchRequest(filename: "", finderTag: "Urgent")
        let matching = FileEntry(
            url: URL(fileURLWithPath: "/tmp/a.txt"),
            name: "a.txt",
            kind: .file,
            finderTags: ["urgent"]
        )
        let nonMatching = FileEntry(
            url: URL(fileURLWithPath: "/tmp/b.txt"),
            name: "b.txt",
            kind: .file,
            finderTags: ["Blue"]
        )
        #expect(req.matches(matching))
        #expect(!req.matches(nonMatching))

        #expect(throws: SearchValidationError.invalidRequest) {
            _ = try SearchRequest(filename: "", finderTag: "   ")
        }
        #expect(throws: SearchValidationError.invalidRequest) {
            _ = try SearchRequest(filename: "", finderTag: "bad/tag")
        }
    }

    @Test("LocalMetadataSearch finds tagged files when filename is empty")
    func localMetadataSearchFindsTaggedFiles() async throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let base = package.appendingPathComponent(".build/tag-fixtures", isDirectory: true)
        let root = base.appendingPathComponent("search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let taggedFile = root.appendingPathComponent("tagged.txt")
        let plainFile = root.appendingPathComponent("plain.txt")
        try Data("a".utf8).write(to: taggedFile)
        try Data("b".utf8).write(to: plainFile)

        // Write native _kMDItemUserTags xattr directly (same as Finder / LocalMetadataMutation).
        let encoded = try PropertyListSerialization.data(fromPropertyList: ["Project Alpha\n4"], format: .binary, options: 0)
        let status = encoded.withUnsafeBytes { ptr -> Int32 in
            setxattr(taggedFile.path, FinderTagItem.userTagsXAttr, ptr.baseAddress, encoded.count, 0, XATTR_NOFOLLOW)
        }
        #expect(status == 0)

        let scope = try SearchScope(root: root)
        let request = try SearchRequest(filename: "", finderTag: "project alpha")
        let search = LocalMetadataSearch()
        let session = search.start(request: request, scope: scope)

        var matches: [SearchMatch] = []
        for await event in session.events {
            if case .batch(let batch) = event.payload {
                matches.append(contentsOf: batch)
            }
        }
        #expect(matches.count == 1)
        #expect(matches.first?.entry.name == "tagged.txt")
        #expect(matches.first?.entry.finderTagItems.first?.colorIndex == 4)
    }

    @Test("IndexedResultGate respects showHidden for global tagged hidden folders while excluding .ssh")
    func indexedResultGateHiddenFoldersAndCredentialLocations() async throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let base = package.appendingPathComponent(".build/tag-fixtures", isDirectory: true)
        let root = base.appendingPathComponent("hidden-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let codexDir = root.appendingPathComponent(".codex", isDirectory: true)
        let sshDir = root.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)

        let encoded = try PropertyListSerialization.data(fromPropertyList: ["Blue\n4"], format: .binary, options: 0)
        for dir in [codexDir, sshDir] {
            let status = encoded.withUnsafeBytes { ptr -> Int32 in
                setxattr(dir.path, FinderTagItem.userTagsXAttr, ptr.baseAddress, encoded.count, 0, XATTR_NOFOLLOW)
            }
            #expect(status == 0)
        }

        let request = try SearchRequest(filename: "", finderTag: "Blue")

        // When showHidden is false, .codex is filtered out.
        let hiddenOffSession = SearchSession(roots: [root], policy: SearchPolicy(), source: .spotlightIndex)
        IndexedResultGate.observe(codexDir, roots: [root], request: request, includeExternalVolumes: true, showHidden: false, state: hiddenOffSession.state)
        hiddenOffSession.state.finish()
        var hiddenOffMatches: [SearchMatch] = []
        for await event in hiddenOffSession.events {
            if case .batch(let batch) = event.payload { hiddenOffMatches.append(contentsOf: batch) }
        }
        #expect(hiddenOffMatches.isEmpty)

        // When showHidden is true, .codex is included, while .ssh stays excluded.
        let hiddenOnSession = SearchSession(roots: [root], policy: SearchPolicy(), source: .spotlightIndex)
        IndexedResultGate.observe(codexDir, roots: [root], request: request, includeExternalVolumes: true, showHidden: true, state: hiddenOnSession.state)
        IndexedResultGate.observe(sshDir, roots: [root], request: request, includeExternalVolumes: true, showHidden: true, state: hiddenOnSession.state)
        hiddenOnSession.state.finish()
        var hiddenOnMatches: [SearchMatch] = []
        for await event in hiddenOnSession.events {
            if case .batch(let batch) = event.payload { hiddenOnMatches.append(contentsOf: batch) }
        }
        #expect(hiddenOnMatches.count == 1)
        #expect(hiddenOnMatches.first?.entry.name == ".codex")
    }
}
