import Foundation
import Testing
@testable import FileOperations

@Suite struct PowerBatchRenameAndMetadataTests {
    @Test func regexReplaceSupportsCaptureGroupsAndRejectsInvalidPatterns() throws {
        let items = [
            BatchRenameName(name: "IMG_2026_01.png", isDirectory: false),
            BatchRenameName(name: "IMG_2026_02.png", isDirectory: false)
        ]
        let rule = BatchRenameRule.regexReplace(pattern: #"^IMG_(\d{4})_(\d{2})$"#, with: "photo-$1-$2",
                                                caseSensitive: true, preserveExtension: true)
        #expect(try rule.names(for: items) == ["photo-2026-01.png", "photo-2026-02.png"])

        let bad = BatchRenameRule.regexReplace(pattern: "[unclosed", with: "x", caseSensitive: true, preserveExtension: true)
        #expect(throws: BatchRenameValidation.invalidRule) {
            _ = try bad.names(for: items)
        }
    }

    @Test func caseTransformsAndTemplateTokensAndMultiStepChain() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 UTC
        let items = [
            BatchRenameName(name: "My Draft Report.TXT", isDirectory: false, modifiedAt: fixedDate, parentName: "Finance"),
            BatchRenameName(name: "Final Budget Summary.TXT", isDirectory: false, modifiedAt: fixedDate, parentName: "Finance")
        ]
        let chain = BatchRenameRule.chain([
            .changeCase(style: .kebabCase, preserveExtension: true),
            .template(pattern: "{parent}_{counter:001}_{name}", start: 1, step: 1, digits: 3, preserveExtension: true),
            .extensionChange(.lowercase)
        ])
        let out = try chain.names(for: items)
        #expect(out == ["Finance_001_my-draft-report.txt", "Finance_002_final-budget-summary.txt"])
    }

    @Test func localMetadataMutationModifiesPermissionsLockTagsAndComment() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("traverse-meta-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("sample.txt")
        try Data("hello".utf8).write(to: file)

        try LocalMetadataMutation.setPOSIXPermissions(0o640, at: file)
        var info = stat()
        #expect(lstat(file.path, &info) == 0)
        #expect((info.st_mode & 0o777) == 0o640)

        try LocalMetadataMutation.setFinderTags(["Blue", "Work"], at: file)
        #expect(Set(LocalMetadataMutation.readFinderTags(at: file)) == Set(["Blue", "Work"]))

        try LocalMetadataMutation.setFinderComment("Traverse verified comment", at: file)
        #expect(LocalMetadataMutation.readFinderComment(at: file) == "Traverse verified comment")

        try LocalMetadataMutation.setFinderComment("", at: file)
        #expect(LocalMetadataMutation.readFinderComment(at: file).isEmpty)

        var checkFile = file
        try LocalMetadataMutation.setLocked(true, at: checkFile)
        checkFile.removeAllCachedResourceValues()
        #expect((try checkFile.resourceValues(forKeys: [.isUserImmutableKey])).isUserImmutable == true)
        try LocalMetadataMutation.setLocked(false, at: checkFile)
        checkFile.removeAllCachedResourceValues()
        #expect((try checkFile.resourceValues(forKeys: [.isUserImmutableKey])).isUserImmutable == false)
    }

    @Test func batchRenameMetadataTemplateMatchesBetweenPreviewAndExecution() async throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        let root = repoRoot.appendingPathComponent(".build/fixtures/batch-rename-parity-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("Invoices", isDirectory: true)
        let stateDir = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileA = folder.appendingPathComponent("alpha.txt")
        let fileB = folder.appendingPathComponent("beta.txt")
        try Data("a".utf8).write(to: fileA)
        try Data("b".utf8).write(to: fileB)

        // Pin deterministic modification date (2025-06-15 12:00:00 UTC)
        let pinnedMod = Date(timeIntervalSince1970: 1_749_988_800)
        try FileManager.default.setAttributes([.modificationDate: pinnedMod], ofItemAtPath: fileA.path)
        try FileManager.default.setAttributes([.modificationDate: pinnedMod], ofItemAtPath: fileB.path)

        let fixedNow = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 UTC
        let rule = BatchRenameRule.template(
            pattern: "{parent}_{modified:yyyy}_{date:yyyyMMdd}_{counter:001}_{name}",
            start: 1, step: 1, digits: 3, preserveExtension: true
        )

        let previewNames = try rule.names(for: [
            BatchRenameName(name: "alpha.txt", isDirectory: false, modifiedAt: pinnedMod, parentName: "Invoices"),
            BatchRenameName(name: "beta.txt", isDirectory: false, modifiedAt: pinnedMod, parentName: "Invoices")
        ], referenceDate: fixedNow)

        let engine = RecoverableFileOperations(journalDirectory: stateDir)
        let selection = try await engine.observeSelection([fileA, fileB])
        let plan = try await engine.prepareBatchRename(
            sources: [fileA, fileB],
            rule: rule,
            observing: selection,
            referenceDate: fixedNow
        )
        let plannedNames = plan.items.map(\.newName)
        #expect(plannedNames == previewNames)
        #expect(plannedNames == [
            "Invoices_2025_20260101_001_alpha.txt",
            "Invoices_2025_20260101_002_beta.txt"
        ])
    }
}
