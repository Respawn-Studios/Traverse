import Darwin
import Foundation
import Testing
@testable import FileOperations

struct FAT32DataExportTests {
    @Test func oneNewDataFileAndColdVerification() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let engine = fixture.engine()
        if try fixture.hasProvenance() {
            await #expect(throws: FileOperationFailure.copyMetadataMismatch) {
                try await fixture.plan("Refused.bin", with: engine, permitsFixtureProvenance: false)
            }
        }
        let plan = try await fixture.plan("Export.bin", with: engine)
        let outcome = try await engine.performFAT32DataExport(plan)
        guard case .locallyVerified(let id, let output) = outcome else {
            Issue.record("Expected exact data readback")
            return
        }
        #expect(output == fixture.destination.appendingPathComponent("Export.bin"))
        #expect(try Data(contentsOf: output) == fixture.data)
        #expect(try Data(contentsOf: fixture.source) == fixture.data)
        let cold = try await fixture.engine().pendingFAT32DataExports()
        #expect(cold.first?.id == id)
        #expect(cold.first?.state == .historicallyVerified)
        await #expect(throws: FileOperationFailure.invalidRequest) { try await engine.performFAT32DataExport(plan) }
        await #expect(throws: FileOperationFailure.conflict) { try await fixture.plan("EXPORT.bin", with: engine) }
        let reopened = fixture.engine()
        try await reopened.clearFAT32DataExportRecord(try #require(cold.first))
        #expect(try await reopened.pendingFAT32DataExports().isEmpty)
        #expect(try Data(contentsOf: output) == fixture.data)
    }

    @Test func lateCollisionPreservesOccupantAndInterruptionPreservesSource() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let occupant = Data("Existing generated destination".utf8)
        let collision = fixture.engine { phase in
            if case .beforeExclusiveCreate(let output) = phase { try occupant.write(to: output, options: .withoutOverwriting) }
        }
        let late = try await fixture.plan("Occupied.bin", with: collision)
        let refused = try await collision.performFAT32DataExport(late)
        guard case .occupied(let occupiedID, let occupied) = refused else {
            Issue.record("An exclusive conflict must be recorded without replacing the occupant")
            return
        }
        #expect(try Data(contentsOf: occupied) == occupant)

        let interrupted = fixture.engine { phase in
            if case .firstChunkWritten = phase { throw CancellationError() }
        }
        let partial = try await fixture.plan("Interrupted.bin", with: interrupted)
        let stopped = try await interrupted.performFAT32DataExport(partial)
        guard case .needsReview(let uncertainID, let intended) = stopped else {
            Issue.record("A submitted partial write must preserve its review record")
            return
        }
        let retained = try Data(contentsOf: intended)
        #expect(retained.count == 65_536)
        #expect(fixture.data.starts(with: retained))
        #expect(try Data(contentsOf: fixture.source) == fixture.data)
        #expect(try Data(contentsOf: occupied) == occupant)
        let cold = try await fixture.engine().pendingFAT32DataExports()
        #expect(cold.first(where: { $0.id == occupiedID })?.state == .exclusiveConflict)
        #expect(cold.first(where: { $0.id == uncertainID })?.state == .unsettled)
        let uncertain = try #require(cold.first(where: { $0.id == uncertainID }))
        await #expect(throws: FileOperationFailure.recoveryUncertain) {
            try await fixture.engine().clearFAT32DataExportRecord(uncertain)
        }

        let parked = fixture.destination.appendingPathComponent("Readback preserved.bin")
        let replaced = fixture.engine { phase in
            if case .afterReadbackRecorded(let output) = phase {
                try FileManager.default.moveItem(at: output, to: parked)
                try occupant.write(to: output, options: .withoutOverwriting)
            }
        }
        let checked = try await fixture.plan("Replaced.bin", with: replaced)
        guard case .needsReview(_, let disputed) = try await replaced.performFAT32DataExport(checked) else {
            Issue.record("A replaced name must not be accepted using the earlier historical proof")
            return
        }
        #expect(try Data(contentsOf: disputed) == occupant)
        #expect(try Data(contentsOf: parked) == fixture.data)
        #expect(try Data(contentsOf: fixture.source) == fixture.data)
    }

    private struct Fixture {
        let root: URL
        let source: URL
        let destination: URL
        let journal: URL
        let qualification: GroupedCopyQualification
        let data = Data(repeating: 0x61, count: 83_001)

        init() throws {
            let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .deletingLastPathComponent().deletingLastPathComponent()
            let parent = package.appendingPathComponent(".build/test-fixtures", isDirectory: true)
            guard parent.resolvingSymlinksInPath().path == parent.path else { throw FileOperationFailure.invalidRequest }
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            root = parent.appendingPathComponent("fat32-export-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try OperationJournal.writeExclusive(GroupedCopyQualification.marker, name: GroupedCopyQualification.markerName,
                                                anchor: DirectoryAnchor(root, resolve: false))
            qualification = try GroupedCopyQualification(root: root)
            source = root.appendingPathComponent("Local.bin")
            destination = root.appendingPathComponent("destination", isDirectory: true)
            journal = root.appendingPathComponent("journal", isDirectory: true)
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
            try data.write(to: source, options: .withoutOverwriting)
        }

        func engine(_ boundary: (@Sendable (FAT32DataExportBoundary) throws -> Void)? = nil) -> RecoverableFileOperations {
            var hooks = RecoveryHooks()
            hooks.fat32DataExportBoundary = boundary
            return RecoverableFileOperations(journalDirectory: journal, hooks: hooks)
        }

        func hasProvenance() throws -> Bool {
            let descriptor = open(source.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard descriptor >= 0 else { throw posixFailure() }
            defer { close(descriptor) }
            return try CopySecurity.read(descriptor).provenance != nil
        }

        func plan(_ name: String, with engine: RecoverableFileOperations,
                  permitsFixtureProvenance: Bool = true) async throws -> FAT32DataExportPlan {
            let parent = try DirectoryAnchor(root, resolve: false)
            let selected = try EntrySnapshot(parent: parent.fd, name: source.lastPathComponent)
            return try await engine.prepareFAT32DataExport(source: source, selected: selected,
                destinationDirectory: destination, name: name,
                admission: .generatedAPFS(qualification, permitsFixtureProvenance: permitsFixtureProvenance))
        }

        func remove() {
            guard let anchor = try? DirectoryAnchor(root, resolve: false), anchor.identity.sameObject(as: qualification.identity),
                  (try? OperationJournal.read(name: GroupedCopyQualification.markerName, anchor: anchor)) == GroupedCopyQualification.marker else { return }
            try? FileManager.default.removeItem(at: root)
        }
    }
}
