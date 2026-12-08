import Foundation
import XCTest
@testable import FileOperations

final class BackgroundRecoverySettlementTests: XCTestCase {
    private func makeFixtureRoot() throws -> (base: URL, root: URL, state: URL, journal: URL) {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let parent = package.appendingPathComponent(".build/bg-settlement-fixtures", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let base = parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: base,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let root = base.appendingPathComponent("work", isDirectory: true)
        let state = base.appendingPathComponent("state", isDirectory: true)
        let journal = state.appendingPathComponent("journal", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(
            at: state,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return (base, root, state, journal)
    }

    func testVerificationNonMutatingClassification() {
        XCTAssertTrue(OperationRecoveryLocationReport.Verification.publishedOutput.isNonMutatingSettlement)
        XCTAssertTrue(OperationRecoveryLocationReport.Verification.keepNewName.isNonMutatingSettlement)
        XCTAssertTrue(OperationRecoveryLocationReport.Verification.keepOriginalName.isNonMutatingSettlement)
        XCTAssertFalse(OperationRecoveryLocationReport.Verification.finishSaving.isNonMutatingSettlement)
    }

    func testSettlesInterruptedCompletedRenameWithNewName() async throws {
        let (base, root, _, journal) = try makeFixtureRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = root.appendingPathComponent("Before.txt")
        let target = root.appendingPathComponent("After.txt")
        try Data("hello rename".utf8).write(to: source, options: .withoutOverwriting)

        let interruptedService = RecoverableFileOperations(
            journalDirectory: journal,
            hooks: RecoveryHooks(beforeSync: { _ in throw FileOperationFailure.ioFailure })
        )
        let interrupted = await interruptedService.perform(.rename(source: source, name: target.lastPathComponent))
        let recordID = try XCTUnwrap(interrupted.recordID)

        let cold = RecoverableFileOperations(journalDirectory: journal)
        let before = try await cold.inspectExistingHistory()
        XCTAssertEqual(before.unfinishedCount, 1)

        let settlement = await cold.settleVerifiedInterruptedOperations(candidates: before.records)
        XCTAssertEqual(settlement.inspectedCount, 1)
        XCTAssertEqual(settlement.settledCount, 1)
        XCTAssertEqual(settlement.skippedCount, 0)
        XCTAssertEqual(settlement.settled.first?.recordID, recordID)
        XCTAssertEqual(settlement.settled.first?.verification, .keepNewName)

        let after = try await cold.inspectExistingHistory()
        XCTAssertEqual(after.unfinishedCount, 0)
        let updated = try XCTUnwrap(after.records.first(where: { $0.id == recordID }))
        XCTAssertEqual(updated.state, "committed")
        XCTAssertTrue(updated.canUndo)
        XCTAssertFalse(updated.requiresReviewAttention)
        XCTAssertEqual(try Data(contentsOf: target), Data("hello rename".utf8))
    }

    func testSettlesInterruptedUnappliedRenameKeepingOriginalName() async throws {
        let (base, root, _, journal) = try makeFixtureRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = root.appendingPathComponent("Original.txt")
        try Data("keep original".utf8).write(to: source, options: .withoutOverwriting)

        let interruptedService = RecoverableFileOperations(
            journalDirectory: journal,
            hooks: RecoveryHooks(beforeExclusiveRename: { _, _ in throw FileOperationFailure.ioFailure })
        )
        let interrupted = await interruptedService.perform(.rename(source: source, name: "Renamed.txt"))
        let recordID = try XCTUnwrap(interrupted.recordID)

        let cold = RecoverableFileOperations(journalDirectory: journal)
        let before = try await cold.inspectExistingHistory()
        XCTAssertEqual(before.unfinishedCount, 1)

        let settlement = await cold.settleVerifiedInterruptedOperations(candidates: before.records)
        XCTAssertEqual(settlement.settledCount, 1)
        XCTAssertEqual(settlement.settled.first?.recordID, recordID)
        XCTAssertEqual(settlement.settled.first?.verification, .keepOriginalName)

        let after = try await cold.inspectExistingHistory()
        XCTAssertEqual(after.unfinishedCount, 0)
        let updated = try XCTUnwrap(after.records.first(where: { $0.id == recordID }))
        XCTAssertEqual(updated.state, "undone")
        XCTAssertFalse(updated.requiresReviewAttention)
        XCTAssertEqual(try Data(contentsOf: source), Data("keep original".utf8))
    }

    func testSettlesPublishedNewFolderWithoutMutatingFiles() async throws {
        let (base, root, state, journal) = try makeFixtureRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let destination = root.appendingPathComponent("CreatedFolder", isDirectory: true)

        let interruptedService = RecoverableFileOperations(
            journalDirectory: journal,
            hooks: RecoveryHooks(beforeSync: { location in
                if location.path == destination.path { throw FileOperationFailure.ioFailure }
            }),
            protecting: [state],
            prefersPrivateTransferStorage: true
        )
        let interrupted = await interruptedService.perform(.createFolder(parent: root, name: destination.lastPathComponent))
        let recordID = try XCTUnwrap(interrupted.recordID)

        let cold = RecoverableFileOperations(journalDirectory: journal, protecting: [state], prefersPrivateTransferStorage: true)
        let before = try await cold.inspectExistingHistory()
        XCTAssertEqual(before.unfinishedCount, 1)

        let settlement = await cold.settleVerifiedInterruptedOperations(candidates: before.records)
        XCTAssertEqual(settlement.settledCount, 1)
        XCTAssertEqual(settlement.settled.first?.recordID, recordID)
        XCTAssertEqual(settlement.settled.first?.verification, .publishedOutput)

        let after = try await cold.inspectExistingHistory()
        XCTAssertEqual(after.unfinishedCount, 0)
        let updated = try XCTUnwrap(after.records.first(where: { $0.id == recordID }))
        XCTAssertEqual(updated.state, "committed")
        XCTAssertTrue(updated.canUndo)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }

    func testNeverAutoPublishesStagedCreationRequiringFinishSaving() async throws {
        let (base, root, state, journal) = try makeFixtureRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let destination = root.appendingPathComponent("UnpublishedFolder", isDirectory: true)

        let interruptedService = RecoverableFileOperations(
            journalDirectory: journal,
            hooks: RecoveryHooks(beforeExclusiveRename: { _, target in
                if target.path == destination.path { throw FileOperationFailure.ioFailure }
            }),
            protecting: [state],
            prefersPrivateTransferStorage: true
        )
        let interrupted = await interruptedService.perform(.createFolder(parent: root, name: destination.lastPathComponent))
        let recordID = try XCTUnwrap(interrupted.recordID)

        let cold = RecoverableFileOperations(journalDirectory: journal, protecting: [state], prefersPrivateTransferStorage: true)
        let before = try await cold.inspectExistingHistory()
        let request = try XCTUnwrap(before.records.first(where: { $0.id == recordID })?.locationCheck)
        let check = try await cold.checkRecoveryLocations(request)
        XCTAssertEqual(check.verification, .finishSaving)

        let settlement = await cold.settleVerifiedInterruptedOperations(candidates: before.records)
        XCTAssertEqual(settlement.inspectedCount, 1)
        XCTAssertEqual(settlement.settledCount, 0)
        XCTAssertEqual(settlement.skippedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))

        let after = try await cold.inspectExistingHistory()
        XCTAssertEqual(after.unfinishedCount, 1)
        let unchanged = try XCTUnwrap(after.records.first(where: { $0.id == recordID }))
        XCTAssertTrue(unchanged.requiresReviewAttention)
    }

    func testLeavesAmbiguousReplacedRenameForManualReview() async throws {
        let (base, root, _, journal) = try makeFixtureRoot()
        defer { try? FileManager.default.removeItem(at: base) }
        let source = root.appendingPathComponent("Before.txt")
        let target = root.appendingPathComponent("After.txt")
        try Data("original".utf8).write(to: source, options: .withoutOverwriting)

        let interruptedService = RecoverableFileOperations(
            journalDirectory: journal,
            hooks: RecoveryHooks(beforeSync: { _ in throw FileOperationFailure.ioFailure })
        )
        let interrupted = await interruptedService.perform(.rename(source: source, name: target.lastPathComponent))
        let recordID = try XCTUnwrap(interrupted.recordID)

        // Create an unrelated file at the old source path so verification is ambiguous (nil).
        try Data("new unrelated occupant".utf8).write(to: source, options: .withoutOverwriting)

        let cold = RecoverableFileOperations(journalDirectory: journal)
        let before = try await cold.inspectExistingHistory()
        let settlement = await cold.settleVerifiedInterruptedOperations(candidates: before.records)
        XCTAssertEqual(settlement.inspectedCount, 1)
        XCTAssertEqual(settlement.settledCount, 0)
        XCTAssertEqual(settlement.skippedCount, 1)

        let after = try await cold.inspectExistingHistory()
        XCTAssertEqual(after.unfinishedCount, 1)
        let unchanged = try XCTUnwrap(after.records.first(where: { $0.id == recordID }))
        XCTAssertTrue(unchanged.requiresReviewAttention)
    }
}
