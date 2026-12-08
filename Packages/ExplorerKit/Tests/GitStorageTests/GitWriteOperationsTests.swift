import Foundation
import GitStorage
import Testing

@Suite("GitWriteOperationsTests")
struct GitWriteOperationsTests {
    @Test func stageCommitBranchAndStashInDisposableRepository() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/fixtures/git-write-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func runGit(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = root
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)
        }

        try runGit(["init", "-b", "main"])
        try runGit(["config", "user.name", "Traverse Test"])
        try runGit(["config", "user.email", "test@traverse.local"])

        let file = root.appendingPathComponent("hello.txt")
        try Data("hello world\n".utf8).write(to: file)

        _ = try await GitWriteOperations.stageAll(in: root)
        let commitResult = try await GitWriteOperations.commit(message: "Initial commit", in: root)
        #expect(!commitResult.summary.isEmpty)

        _ = try await GitWriteOperations.createBranch("  feature/test  ", in: root)
        let branches = try await GitWriteOperations.listBranches(in: root)
        #expect(branches.contains(where: { $0.name == "feature/test" && $0.isCurrent }))
        #expect(branches.contains(where: { $0.name == "main" && !$0.isCurrent }))

        do {
            _ = try await GitWriteOperations.createBranch("-bad", in: root)
            Issue.record("Expected invalidBranchName for leading dash branch name")
        } catch GitWriteFailure.invalidBranchName {
            // Expected
        }

        try Data("modified line\n".utf8).write(to: file)
        _ = try await GitWriteOperations.stashPush(message: "wip", in: root)
        let afterStash = try await GitWriteOperations.statusSummary(in: root)
        #expect(afterStash.isEmpty)

        _ = try await GitWriteOperations.stashPop(in: root)
        let afterPop = try await GitWriteOperations.statusSummary(in: root)
        #expect(!afterPop.isEmpty)

        _ = try await GitWriteOperations.discardChanges(relativePath: "hello.txt", in: root)
        _ = try await GitWriteOperations.checkoutBranch("main", in: root)
        let finalBranches = try await GitWriteOperations.listBranches(in: root)
        #expect(finalBranches.contains(where: { $0.name == "main" && $0.isCurrent }))
    }

    @Test func structuredPorcelainStatusPerFileStagingDiffAndAmend() async throws {
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/fixtures/git-porcelain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func runGit(_ args: [String]) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = root
            try p.run()
            p.waitUntilExit()
            #expect(p.terminationStatus == 0)
        }

        try runGit(["init", "-b", "main"])
        try runGit(["config", "user.name", "Traverse Test"])
        try runGit(["config", "user.email", "test@traverse.local"])

        let tracked = root.appendingPathComponent("alpha file.txt")
        try Data("line1\nline2\n".utf8).write(to: tracked)
        _ = try await GitWriteOperations.stage(paths: ["alpha file.txt"], in: root)
        _ = try await GitWriteOperations.commit(message: "Base commit", in: root)

        // Modify tracked file (unstaged " M") and add untracked file ("??")
        try Data("line1\nline2-edited\n".utf8).write(to: tracked)
        let untracked = root.appendingPathComponent("notes.md")
        try Data("# Notes\n".utf8).write(to: untracked)

        let entries = try await GitWriteOperations.structuredStatus(in: root)
        let mod = try #require(entries.first(where: { $0.path == "alpha file.txt" }))
        // Verify leading space in " M" is preserved (unstaged, NOT misclassified as staged!)
        #expect(mod.isUnstaged)
        #expect(!mod.isStaged)
        #expect(mod.unstagedBadge == "M")

        let unt = try #require(entries.first(where: { $0.path == "notes.md" }))
        #expect(unt.isUntracked)
        #expect(unt.isUnstaged)
        #expect(!unt.isStaged)

        let unstagedDiff = try await GitWriteOperations.diff(for: "alpha file.txt", staged: false, untracked: false, in: root)
        #expect(unstagedDiff.contains("+line2-edited"))
        #expect(unstagedDiff.contains("-line2"))

        // Stage only tracked file, verify staged vs unstaged split
        _ = try await GitWriteOperations.stage(paths: ["alpha file.txt"], in: root)
        let afterStage = try await GitWriteOperations.structuredStatus(in: root)
        let stagedMod = try #require(afterStage.first(where: { $0.path == "alpha file.txt" }))
        #expect(stagedMod.isStaged)
        #expect(!stagedMod.isUnstaged)

        let stagedDiff = try await GitWriteOperations.diff(for: "alpha file.txt", staged: true, untracked: false, in: root)
        #expect(stagedDiff.contains("+line2-edited"))

        // Amend commit and verify lastCommitMessage
        _ = try await GitWriteOperations.commit(message: "Amended base commit", amend: true, in: root)
        let lastMsg = await GitWriteOperations.lastCommitMessage(in: root)
        #expect(lastMsg == "Amended base commit")

        // Discard untracked file via git clean
        _ = try await GitWriteOperations.discardChanges(relativePath: "notes.md", untracked: true, in: root)
        let cleanEntries = try await GitWriteOperations.structuredStatus(in: root)
        #expect(cleanEntries.isEmpty)
    }
}
