import Foundation
import StorageAnalysis
import Testing

@Suite("SpaceTreeAnalysisTests")
struct SpaceTreeAnalysisTests {
    @Test func rustAnalyzeTreeRespectsPrivacyExclusionsSymlinksAndHardlinks() async throws {
        let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        // Resolve worker from either repo root or Packages/ExplorerKit
        let candidates = [
            repoRoot.appendingPathComponent(".build/storage-scanner/storage-scanner-worker"),
            repoRoot.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(".build/storage-scanner/storage-scanner-worker")
        ]
        guard let workerURL = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            return // Skip gracefully if worker isn't built in standalone package-only environments
        }

        let fixture = repoRoot.appendingPathComponent(".build/fixtures/space-tree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let subA = fixture.appendingPathComponent("Alpha", isDirectory: true)
        let subB = fixture.appendingPathComponent("Beta", isDirectory: true)
        let sshDir = fixture.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)

        let payloadA = Data(repeating: 0x41, count: 64 * 1024)
        let fileA = subA.appendingPathComponent("big.bin")
        try payloadA.write(to: fileA)

        // Hardlink to big.bin in Beta — must NOT double-count bytes
        let hardlinkB = subB.appendingPathComponent("big-hardlink.bin")
        try FileManager.default.linkItem(at: fileA, to: hardlinkB)

        // Symlink loop back to fixture root — must be skipped safely
        let symLoop = subB.appendingPathComponent("loop")
        try FileManager.default.createSymbolicLink(at: symLoop, withDestinationURL: fixture)

        // Privacy-excluded .ssh file — must NOT appear in tree or totals
        try Data(repeating: 0x53, count: 32 * 1024).write(to: sshDir.appendingPathComponent("id_ed25519"))

        let report = try await SmartCleanupCatalog.analyzeSpaceTree(in: fixture, workerURL: workerURL, maxDepth: 3, maxChildren: 16)
        #expect(report.kind == "space_tree")
        #expect(report.schema == 1)
        #expect(report.total_files == 1)
        #expect(!report.tree.children.contains(where: { $0.name == ".ssh" }))
        #expect(report.total_bytes >= 64 * 1024)
        #expect(report.total_bytes < 128 * 1024)
    }

    @Test func rustFindDuplicatesDecodesExactWireContractAndExcludesPrivacy() async throws {
        let repoRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let candidates = [
            repoRoot.appendingPathComponent(".build/storage-scanner/storage-scanner-worker"),
            repoRoot.deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(".build/storage-scanner/storage-scanner-worker")
        ]
        guard let workerURL = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            return
        }

        let fixture = repoRoot.appendingPathComponent(".build/fixtures/dup-wire-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }

        let payload = Data(repeating: 0x5A, count: 8 * 1024)
        try payload.write(to: fixture.appendingPathComponent("copy1.dat"))
        try payload.write(to: fixture.appendingPathComponent("copy2.dat"))
        try Data(repeating: 0x11, count: 2048).write(to: fixture.appendingPathComponent("small1.dat"))
        try Data(repeating: 0x11, count: 2048).write(to: fixture.appendingPathComponent("small2.dat"))

        let sshDir = fixture.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try payload.write(to: sshDir.appendingPathComponent("secret_copy.dat"))

        let report = try await SmartCleanupCatalog.findDuplicates(in: fixture, workerURL: workerURL, minBytes: 1024)
        #expect(report.scanned_files == 4)
        #expect(report.groups.count == 2)
        #expect(report.total_reclaimable == UInt64(8 * 1024 + 2048))
        #expect(report.groups.allSatisfy { !$0.paths.contains(where: { $0.contains(".ssh") }) })
        #expect(report.groups.first?.reclaimable == UInt64(8 * 1024))
    }

    @Test func duplicateScanReportPruningRemovesSingletonsAndRecomputesReclaimable() {
        let g1 = DuplicateFileGroup(size: 1000, reclaimable: 2000, sha256: "aaa", paths: ["/tmp/a1", "/tmp/a2", "/tmp/a3"])
        let g2 = DuplicateFileGroup(size: 500, reclaimable: 500, sha256: "bbb", paths: ["/tmp/b1", "/tmp/b2"])
        let report = DuplicateScanReport(scanned_files: 10, total_reclaimable: 2500, groups: [g1, g2])

        let pruned = report.pruning(removedStandardizedPaths: [
            URL(fileURLWithPath: "/tmp/a2").standardizedFileURL.path,
            URL(fileURLWithPath: "/tmp/b1").standardizedFileURL.path
        ])
        #expect(pruned.scanned_files == 10)
        #expect(pruned.groups.count == 1)
        #expect(pruned.groups[0].paths == ["/tmp/a1", "/tmp/a3"])
        #expect(pruned.groups[0].reclaimable == 1000)
        #expect(pruned.total_reclaimable == 1000)
    }
}
