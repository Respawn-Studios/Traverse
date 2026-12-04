import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct KoofrRESTFileRenameTests {
    @Test(arguments: [Wire.Disposition.accepted, .lateConflict, .lostAfterWrite, .wrongAcknowledgment, .wrongReadback])
    func submitsOneConditionalMoveAndOnlySettlesACheckedResult(_ disposition: Wire.Disposition) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let wire = Wire(disposition, profile: profile)
        let session = try Self.session(wire)
        let page = try await session.openRoot()
        let item = try #require(page.items.first)
        #expect(page.canRenameFile(item.id) && !page.canOfferFileCopies && !page.canOfferOriginalTextSave)
        let outcome = try await session.renameFile(id: item.id, to: Wire.newName, in: page, history: history) { true }
        #expect(outcome == disposition.outcome)
        let (submissions, held) = await (wire.submissions, wire.heldRecordAtSubmission)
        #expect(submissions == 1 && held)
        let entries = try await session.pendingFileRenames(in: page, history: history)
        if disposition.outcome == .needsReview {
            let review = try #require(entries.first)
            #expect(review.folderNames.isEmpty)
            await session.disconnect()
            let cold = try Self.session(wire, rename: false)
            let shown = try await cold.openRoot()
            #expect(try await cold.pendingFileRenames(in: shown, history: history).map(\.id) == [review.id])
            if disposition != .wrongReadback {
                #expect(try await cold.checkFileRename(review, in: shown, history: history) { true } == .newName)
            } else {
                await #expect(throws: KoofrRESTFailure.unexpectedReply) {
                    try await cold.checkFileRename(review, in: shown, history: history) { true }
                }
            }
            let different = try Self.session(Wire(.accepted, profile: profile, account: "different-account"), rename: false)
            let otherPage = try await different.openRoot()
            #expect(try await different.pendingFileRenames(in: otherPage, history: history).isEmpty)
            await #expect(throws: KoofrRESTFileRenameFailure.changed) {
                try await different.clearFileRenameRecord(review, in: otherPage, history: history) { true }
            }
            try await cold.clearFileRenameRecord(review, in: shown, history: history) { true }
            #expect(try await cold.pendingFileRenames(in: shown, history: history).isEmpty)
        } else {
            #expect(entries.isEmpty)
        }
        #expect(await wire.submissions == 1)
    }

    @Test(arguments: [false, true]) func originalPathAndDisplayedSelectionMustStillBeCurrent(_ stalePath: Bool) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let wire = Wire(.accepted, profile: profile)
        let readOnly = try Self.session(wire, rename: false)
        let initial = try await readOnly.openRoot()
        let row = try #require(initial.items.first)
        #expect(!initial.canRenameFile(row.id))
        await #expect(throws: KoofrRESTFileRenameFailure.unavailable) {
            try await readOnly.renameFile(id: row.id, to: Wire.newName, in: initial, history: history) { true }
        }
        let writable = try Self.session(wire)
        let shown = try await writable.openRoot()
        let item = try #require(shown.items.first)
        if stalePath { await wire.omitExactPath() }
        await #expect(throws: KoofrRESTFileRenameFailure.changed) {
            try await writable.renameFile(id: item.id, to: Wire.newName, in: shown, history: history) { stalePath }
        }
        let (submissions, reads) = await (wire.submissions, wire.bodyReads)
        #expect(submissions == 0 && reads == 0)
        #expect(try await writable.pendingFileRenames(in: shown, history: history).isEmpty)
    }

    @Test func occupiedAndEquivalentNamesAreRefusedBeforeContentOrMutation() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let wire = Wire(.accepted, profile: profile)
        await wire.addOccupant()
        let session = try Self.session(wire)
        let shown = try await session.openRoot()
        let item = try #require(shown.items.first { $0.name == Wire.oldName })
        let history = KoofrRESTFileRenameHistory(stateDirectory: profile)
        await #expect(throws: KoofrRESTFileRenameFailure.nameInUse) {
            try await session.renameFile(id: item.id, to: Wire.newName.lowercased(), in: shown, history: history) { true }
        }
        await #expect(throws: KoofrRESTFileRenameFailure.invalidName) {
            try await session.renameFile(id: item.id, to: Wire.oldName.lowercased(), in: shown, history: history) { true }
        }
        let (submissions, reads) = await (wire.submissions, wire.bodyReads)
        #expect(submissions == 0 && reads == 0)
    }

    @Test func previousCopyAndRenameRecordsProtectBothNamesAcrossActions() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let copies = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let saves = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let renames = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let old = KoofrRESTFileCopyIntent(account: Wire.binding, name: Wire.newName, bytes: Data())
        let heldCopy = try await copies.add(old)
        let wire = Wire(.lostBeforeWrite, profile: profile)
        let session = try Self.session(wire, otherWrites: true)
        let shown = try await session.openRoot()
        let item = try #require(shown.items.first)
        await #expect(throws: KoofrRESTFileRenameFailure.awaitingReview) {
            try await session.renameFile(id: item.id, to: Wire.newName, in: shown, history: renames) { true }
        }
        #expect(await wire.submissions == 0)
        #expect(try await session.pendingFileRenames(in: shown, history: renames).isEmpty)
        try await copies.retire(heldCopy)
        #expect(try await session.renameFile(id: item.id, to: Wire.newName, in: shown, history: renames) { true } == .needsReview)
        let draft = try await session.readEditorDraft(id: item.id, in: shown) { true }
        await #expect(throws: KoofrRESTOriginalTextFailure.awaitingReview) {
            try await session.saveOriginalText(try TextDocumentValue.original(Data("New text".utf8)),
                of: draft, in: shown, history: saves) { true }
        }
        await #expect(throws: KoofrRESTFileCopyFailure.awaitingReview) {
            try await session.createEmptyFile(named: Wire.newName, in: shown, history: copies) { true }
        }
        let (submissions, otherWrites) = await (wire.submissions, wire.otherWrites)
        #expect(submissions == 1 && otherWrites == 0)
        #expect(try await session.pendingFileCopies(in: shown, history: copies).isEmpty)
        #expect(try await session.pendingOriginalTextSaves(in: shown, history: saves).isEmpty)
        let review = try #require(try await session.pendingFileRenames(in: shown, history: renames).first)
        #expect(try await session.checkFileRename(review, in: shown, history: renames) { true } == .originalName)
    }

    @Test func pendingKoofrCopyAndOriginalSaveReserveTheSameNames() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let copies = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let saves = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let wire = Wire(.lostBeforeWrite, profile: profile)
        let session = try Self.session(wire, otherWrites: true)
        let shown = try await session.openRoot()
        let item = try #require(shown.items.first)

        let occupiedCopy = KoofrRESTFileCopyIntent(account: Wire.binding, name: Wire.oldName.lowercased(), bytes: Wire.original)
        let copy = try await copies.add(occupiedCopy)
        let draft = try await session.readEditorDraft(id: item.id, in: shown) { true }
        await #expect(throws: KoofrRESTOriginalTextFailure.awaitingReview) {
            try await session.saveOriginalText(try TextDocumentValue.original(Wire.written), of: draft,
                in: shown, history: saves) { true }
        }
        #expect(try await session.pendingOriginalTextSaves(in: shown, history: saves).isEmpty)
        try await copies.revalidate(copy)
        try await copies.retire(copy)

        let revision = KoofrRESTTextRevision(bytes: Wire.original.count, modified: Wire.modified, md5: Wire.md5)
        let unsettledSave = KoofrRESTOriginalTextIntent(account: Wire.binding, name: Wire.newName.lowercased(),
            revision: revision, original: Wire.original, submitted: Wire.written)
        let save = try await saves.add(unsettledSave)
        let differentFolder = KoofrRESTFileCopyIntent(account: Wire.binding, name: Wire.newName, bytes: Data(),
            folderNames: [Wire.folderName])
        let differentAccount = KoofrRESTFileCopyIntent(account: Data(repeating: 0x42, count: 32), name: Wire.newName, bytes: Data())
        #expect(try await !saves.overlaps(differentFolder))
        #expect(try await !saves.overlaps(differentAccount))
        await #expect(throws: KoofrRESTFileCopyFailure.awaitingReview) {
            try await session.createEmptyFile(named: Wire.newName, in: shown, history: copies) { true }
        }
        #expect(try await session.pendingFileCopies(in: shown, history: copies).isEmpty)
        try await saves.revalidate(save)
        let (moves, writes) = await (wire.submissions, wire.otherWrites)
        #expect(moves == 0 && writes == 0)
        try await saves.retire(save)
    }

    @Test(arguments: [Wire.Disposition.accepted, .lostAfterWrite])
    func renamesOnlyInsideTheCheckedKoofrFolderAndKeepsLostRepliesReviewable(_ disposition: Wire.Disposition) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let wire = Wire(disposition, profile: profile, nested: true)
        let writer = try Self.session(wire, rename: false, nestedRename: true)
        let root = try await writer.openRoot()
        let rootFile = try #require(root.items.first { $0.name == Wire.oldName })
        #expect(!root.canRenameFile(rootFile.id))
        let folder = try #require(root.items.first { $0.isFolder })
        let shown = try await writer.openFolder(folder.id, in: root)
        let item = try #require(shown.items.first { $0.name == Wire.oldName })
        #expect(shown.folderNames == [Wire.folderName] && shown.canRenameFile(item.id))
        let outcome = try await writer.renameFile(id: item.id, to: Wire.newName, in: shown, history: history) { true }
        #expect(outcome == disposition.outcome)
        #expect(await wire.heldRecordAtSubmission)
        let (writes, otherWrites) = await (wire.submissions, wire.otherWrites)
        #expect(writes == 1 && otherWrites == 0)

        await writer.disconnect()
        let reader = try Self.session(wire, rename: false)
        let reopened = try await reader.openRoot()
        #expect(reopened.showsName(Wire.oldName) && !reopened.showsName(Wire.newName))
        let pending = try await reader.pendingFileRenames(in: reopened, history: history)
        if disposition == .lostAfterWrite {
            let review = try #require(pending.first)
            #expect(pending.count == 1 && review.folderNames == [Wire.folderName]
                && review.originalName == Wire.oldName && review.newName == Wire.newName)
            #expect(try await reader.checkFileRename(review, in: reopened, history: history) { true } == .newName)
            #expect(try await reader.pendingFileRenames(in: reopened, history: history).map(\.id) == [review.id])
        } else { #expect(pending.isEmpty) }
        let reopenedFolder = try #require(reopened.items.first { $0.isFolder })
        let updated = try await reader.openFolder(reopenedFolder.id, in: reopened)
        #expect(updated.items.map(\.name) == [Wire.newName])
        #expect(await wire.submissions == 1)
        #expect(await wire.bodyReads == 2)
    }

    @Test func refusesKoofrFolderRenameWhenTheParentChangesAfterTheReceipt() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let wire = Wire(.accepted, profile: profile, nested: true)
        let session = try Self.session(wire, nestedRename: true)
        let root = try await session.openRoot()
        let folder = try #require(root.items.first { $0.isFolder })
        let shown = try await session.openFolder(folder.id, in: root)
        let item = try #require(shown.items.first { $0.name == Wire.oldName })
        await wire.changeParentAfterReceipt()
        await #expect(throws: KoofrRESTFileRenameFailure.changed) {
            try await session.renameFile(id: item.id, to: Wire.newName, in: shown, history: history) { true }
        }
        let (changed, writes, reads) = await (wire.changedParentWhileHoldingReceipt, wire.submissions, wire.bodyReads)
        #expect(changed && writes == 0 && reads == 1)
        #expect(try await session.pendingFileRenames(in: shown, history: history).isEmpty)
        let refreshed = try await session.refresh(shown)
        #expect(refreshed.items.map(\.name) == [Wire.oldName])
    }

    @Test func rootOnlyKoofrConsentDoesNotOfferRenameInsideAFolder() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let wire = Wire(.accepted, profile: profile, nested: true)
        let session = try Self.session(wire)
        let root = try await session.openRoot()
        let rootFile = try #require(root.items.first { $0.name == Wire.oldName })
        #expect(root.canRenameFile(rootFile.id))
        let folder = try #require(root.items.first { $0.isFolder })
        let shown = try await session.openFolder(folder.id, in: root)
        let item = try #require(shown.items.first { $0.name == Wire.oldName })
        #expect(!shown.canRenameFile(item.id))
        await #expect(throws: KoofrRESTFileRenameFailure.unavailable) {
            try await session.renameFile(id: item.id, to: Wire.newName, in: shown, history: history) { true }
        }
        let (writes, reads) = await (wire.submissions, wire.bodyReads)
        #expect(writes == 0 && reads == 0)
    }

    @Test func nestedRenameCustodyOverlapsCopyAndSaveOnlyInTheRecordedFolder() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let copies = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let saves = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let renames = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let revision = KoofrRESTFileRenameRevision(size: Int64(Wire.original.count), modified: Wire.modified, md5: Wire.md5)
        let textRevision = KoofrRESTTextRevision(bytes: Wire.original.count, modified: Wire.modified, md5: Wire.md5)
        let intent = KoofrRESTFileRenameIntent(account: Wire.binding, beneath: [Wire.folderName], original: Wire.oldName,
            destination: Wire.newName, revision: revision, bytes: Wire.original)
        let held = try await renames.add(intent)
        for folder in [[], ["Other Folder"], [Wire.folderName.uppercased()]] {
            let sameFolder = folder == [Wire.folderName.uppercased()]
            #expect(try await renames.contains(account: Wire.binding, name: Wire.oldName, beneath: folder) == sameFolder)
            #expect(try await renames.contains(account: Wire.binding, name: Wire.newName, beneath: folder) == sameFolder)
            let copy = try await copies.add(.init(account: Wire.binding, name: Wire.newName, bytes: Data(), folderNames: folder))
            let save = try await saves.add(.init(account: Wire.binding, name: Wire.oldName, folderNames: folder,
                revision: textRevision, original: Wire.original, submitted: Wire.written))
            #expect(try await copies.overlaps(intent) == sameFolder)
            #expect(try await saves.overlaps(intent) == sameFolder)
            try await copies.retire(copy)
            try await saves.retire(save)
        }
        try await renames.retire(held)
    }

    @Test(arguments: [Wire.Disposition.accepted, .lateConflict, .lostAfterWrite], [false, true])
    func paneMoveKeepsTheNameAndChecksBothFolders(_ disposition: Wire.Disposition, fromFolder: Bool) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let wire = Wire(disposition, profile: profile, nested: fromFolder, paneMove: true)
        let source = try Self.session(wire, rename: false, paneMove: true)
        let receiver = try Self.session(wire, rename: false, paneMove: true)
        let shown = try await Self.open(source, inFolder: fromFolder)
        let target = try await Self.open(receiver, inFolder: !fromFolder)
        let row = try #require(shown.items.first { $0.name == Wire.oldName })
        #expect(shown.canMoveFile(row.id, to: target) && !shown.canRenameFile(row.id))
        #expect(try await source.moveFile(id: row.id, in: shown, to: receiver, destination: target, history: history) { true }
            == disposition.outcome)
        let (submissions, held) = await (wire.submissions, wire.heldRecordAtSubmission)
        #expect(submissions == 1 && held)

        let currentSource = try await source.refresh(shown)
        let currentTarget = try await receiver.refresh(target)
        #expect(currentSource.showsName(Wire.oldName) == (disposition == .lateConflict))
        #expect(currentTarget.showsName(Wire.oldName))
        let matched = currentTarget.items.first { $0.name == Wire.oldName }
        #expect(matched?.byteCount == Int64((disposition == .lateConflict ? Wire.written : Wire.original).count))
        let pending = try await source.pendingFileRenames(in: currentSource, history: history)
        if disposition == .lostAfterWrite {
            let record = try #require(pending.first)
            #expect(record.folderNames == shown.folderNames && record.moveDestination == target.folderNames)
            #expect(try await history.contains(account: Wire.binding, name: Wire.oldName.lowercased(), beneath: shown.folderNames))
            #expect(try await history.contains(account: Wire.binding, name: Wire.oldName.lowercased(), beneath: target.folderNames))
            #expect(try await !history.contains(account: Wire.binding, name: Wire.oldName, beneath: ["Unrelated"]))
            await source.disconnect()
            await receiver.disconnect()
            let cold = try Self.session(wire, rename: false)
            let reconnected = try await cold.openRoot()
            #expect(try await cold.pendingFileRenames(in: reconnected, history: history).map(\.id) == [record.id])
            #expect(try await cold.checkFileRename(record, in: reconnected, history: history) { true } == .newName)
            try await cold.clearFileRenameRecord(record, in: reconnected, history: history) { true }
            #expect(try await cold.pendingFileRenames(in: reconnected, history: history).isEmpty)
        } else {
            #expect(pending.isEmpty)
        }
        let (finalSubmissions, otherWrites) = await (wire.submissions, wire.otherWrites)
        #expect(finalSubmissions == 1 && otherWrites == 0)
    }

    @Test func refusesStaleAndUnapprovedPaneMoveBeforeReadingTheFile() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let wire = Wire(.accepted, profile: profile, paneMove: true)
        let source = try Self.session(wire, paneMove: true)
        let shown = try await source.openRoot()
        let row = try #require(shown.items.first { !$0.isFolder })
        let receiver = try Self.session(wire, paneMove: true)
        let allowed = try await Self.open(receiver, inFolder: true)
        _ = try await receiver.refresh(allowed)
        await #expect(throws: KoofrRESTFailure.changed) {
            try await source.moveFile(id: row.id, in: shown, to: receiver, destination: allowed, history: history) { true }
        }
        let readOnly = try Self.session(wire, rename: true, nestedRename: true)
        let disallowed = try await Self.open(readOnly, inFolder: true)
        let other = try Self.session(Wire(.accepted, profile: profile, account: "other-account", paneMove: true), paneMove: true)
        let wrongAccount = try await Self.open(other, inFolder: true)
        for (session, target) in [(readOnly, disallowed), (other, wrongAccount)] {
            #expect(!shown.canMoveFile(row.id, to: target))
            await #expect(throws: KoofrRESTFileRenameFailure.unavailable) {
                try await source.moveFile(id: row.id, in: shown, to: session, destination: target, history: history) { true }
            }
        }
        let counts = await (wire.bodyReads, wire.submissions)
        #expect(counts == (0, 0))
    }

    @Test func paneMoveRechecksTheReceivingFolderAfterSavingItsIntent() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let wire = Wire(.accepted, profile: profile, paneMove: true)
        let source = try Self.session(wire, paneMove: true)
        let receiver = try Self.session(wire, paneMove: true)
        let shown = try await source.openRoot()
        let destination = try await Self.open(receiver, inFolder: true)
        let row = try #require(shown.items.first { !$0.isFolder })
        await wire.changeParentAfterReceipt()
        await #expect(throws: KoofrRESTFileRenameFailure.changed) {
            try await source.moveFile(id: row.id, in: shown, to: receiver, destination: destination, history: history) { true }
        }
        let (changed, submissions) = await (wire.changedParentWhileHoldingReceipt, wire.submissions)
        #expect(changed && submissions == 0)
        #expect(try await source.pendingFileRenames(in: shown, history: history).isEmpty)
    }

    @Test func stoppingDuringPaneMoveReceiptKeepsAnIndependentResultCheck() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileRenameHistory(stateDirectory: profile)
        let wire = Wire(.stoppedAfterWrite, profile: profile, paneMove: true)
        let source = try Self.session(wire, paneMove: true)
        let receiver = try Self.session(wire, paneMove: true)
        let shown = try await source.openRoot()
        let target = try await Self.open(receiver, inFolder: true)
        let row = try #require(shown.items.first { !$0.isFolder })
        let move = Task { try await source.moveFile(id: row.id, in: shown, to: receiver, destination: target, history: history) { true } }
        do { try await wire.waitUntilSubmitted() }
        catch { move.cancel(); _ = await move.result; throw error }
        move.cancel()
        #expect(try await move.value == .needsReview)
        let review = try #require(try await receiver.pendingFileRenames(in: target, history: history).first)
        #expect(try await receiver.checkFileRename(review, in: target, history: history) { true } == .newName)
        let (submissions, otherWrites) = await (wire.submissions, wire.otherWrites)
        #expect(submissions == 1 && otherWrites == 0)
    }

    private static func open(_ session: KoofrRESTSession, inFolder: Bool) async throws -> KoofrRESTFolderPage {
        let root = try await session.openRoot()
        guard inFolder else { return root }
        let folder = try #require(root.items.first { $0.isFolder })
        return try await session.openFolder(folder.id, in: root)
    }

    private static func session(_ wire: Wire, rename: Bool = true, otherWrites: Bool = false, nestedRename: Bool = false,
                                paneMove: Bool = false) throws -> KoofrRESTSession {
        try .init(email: Wire.email, appPassword: "generated-rename", permittingNewFiles: otherWrites,
            permittingOriginalTextSave: otherWrites, permittingFileRename: rename, permittingFileRenameInFolders: nestedRename,
            permittingFileMove: paneMove, generatedDownloadRequest: { try await wire.respond($0, limit: $1) })
    }

    actor Wire {
        enum Disposition: Sendable {
            case accepted, lateConflict, lostAfterWrite, stoppedAfterWrite, wrongAcknowledgment, wrongReadback, lostBeforeWrite
            var outcome: KoofrRESTFileRenameOutcome {
                switch self {
                case .accepted: .verified(localRecordRetained: false)
                case .lateConflict: .conflict(localRecordRetained: false)
                default: .needsReview
                }
            }
        }

        static let email = "generated@example.test"
        static let folderName = "Cases + 50%"
        static let oldName = "Original + Notes.txt"
        static let newName = "Renamed + Notes 50%.txt"
        static let original = Data("Exact generated body.\n".utf8)
        static let written = Data("Other generated body.\n".utf8)
        static let modified: Int64 = 1_736_000_001_234
        static let md5 = KoofrRESTTextRevision.md5(of: original)
        static let binding = Data(SHA256.hash(data: Data(["Traverse Koofr root copy v1", "generated-owner",
            "generated-primary", "generated-native"].joined(separator: "\0").utf8)))
        private static let root = "/api/v2/mounts/generated-primary"
        private let disposition: Disposition
        private let profile: URL
        private let account: String
        private let nested: Bool
        private let paneMove: Bool
        private var folderPath: String { "/" + Self.folderName }
        private var sourceFolder: String { nested ? folderPath : "/" }
        private var destinationFolder: String { paneMove ? (nested ? "/" : folderPath) : sourceFolder }
        private var sourcePath: String { Self.path(Self.oldName, in: sourceFolder) }
        private var finalName: String { paneMove ? Self.oldName : Self.newName }
        private var targetPath: String { Self.path(finalName, in: destinationFolder) }
        private var parentStamp: Int64 = 1_736_000_009_123
        private var changesParentAfterReceipt = false
        private var moved = false
        private var occupied = false
        private var includeExactPath = true
        private(set) var submissions = 0
        private(set) var bodyReads = 0
        private(set) var otherWrites = 0
        private(set) var heldRecordAtSubmission = false
        private(set) var changedParentWhileHoldingReceipt = false

        init(_ disposition: Disposition, profile: URL, account: String = "generated-owner", nested: Bool = false,
             paneMove: Bool = false) {
            self.disposition = disposition
            self.profile = profile
            self.account = account
            self.nested = nested
            self.paneMove = paneMove
        }

        func addOccupant() { occupied = true }
        func omitExactPath() { includeExactPath = false }
        func changeParentAfterReceipt() { changesParentAfterReceipt = true }

        func waitUntilSubmitted() async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while submissions == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            guard submissions == 1 && moved && heldRecordAtSubmission else { throw KoofrRESTFailure.unavailable }
        }

        func respond(_ request: URLRequest, limit: Int) async throws -> (Int, [String: String], Data) {
            guard let url = request.url, url.scheme == "https", url.host == "app.koofr.net",
                  let address = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw KoofrRESTFailure.unexpectedReply }
            if request.httpMethod == "PUT" { return try await submit(request, address: address) }
            guard request.httpMethod == "GET" else { otherWrites += 1; throw KoofrRESTFailure.unexpectedReply }
            let path = address.queryItems?.first(where: { $0.name == "path" })?.value
            let mount = #"{"id":"generated-primary","type":"device","origin":"generated-native","owner":{"id":"\#(account)"},"isPrimary":true,"online":true,"isShared":false,"permissions":{"READ":true,"OWNER":true,"WRITE":true}}"#
            let bytes: Data
            switch url.path {
            case "/api/v2/user": bytes = Data(#"{"id":"\#(account)","email":"\#(Self.email)"}"#.utf8)
            case "/api/v2/mounts": bytes = Data(#"{"mounts":[\#(mount)]}"#.utf8)
            case Self.root: bytes = Data(mount.utf8)
            case Self.root + "/files/list" where path == "/" || ((nested || paneMove) && path == folderPath):
                let folder = path ?? "/"
                let currentParent = moved ? destinationFolder : sourceFolder
                let currentName = moved ? finalName : Self.oldName
                var members: [String] = []
                if folder == currentParent { members.append(metadata(currentName, in: folder)) }
                if occupied && folder == destinationFolder { members.append(metadata(finalName, in: folder, original: false)) }
                if folder == "/" && (nested || paneMove) { members.append(folderMetadata) }
                if nested && !paneMove && folder == "/" { members.append(metadata(Self.oldName, in: folder)) }
                bytes = Data(#"{"files":[\#(members.joined(separator: ","))]}"#.utf8)
            case Self.root + "/files/info" where (nested || paneMove) && path == folderPath:
                if changesParentAfterReceipt, bodyReads == 1, hasRenameRecord() {
                    parentStamp += 1
                    changesParentAfterReceipt = false
                    changedParentWhileHoldingReceipt = true
                }
                bytes = Data(folderMetadata.utf8)
            case Self.root + "/files/info" where path == (moved ? targetPath : sourcePath):
                bytes = Data(metadata(moved ? finalName : Self.oldName, in: moved ? destinationFolder : sourceFolder).utf8)
            case "/content" + Self.root + "/files/get" where path == (moved ? targetPath : sourcePath):
                bodyReads += 1
                bytes = moved && disposition == .wrongReadback ? Self.written : Self.original
            default: throw KoofrRESTFailure.unexpectedReply
            }
            guard bytes.count <= limit else { throw KoofrRESTFailure.responseLimit }
            return (200, ["Content-Length": String(bytes.count)], bytes)
        }

        private func submit(_ request: URLRequest, address: URLComponents) async throws -> (Int, [String: String], Data) {
            submissions += 1
            heldRecordAtSubmission = hasRenameRecord()
            let raw = try #require(request.httpBody)
            let fields = try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any])
            let encodedParent = nested ? "%2FCases%20%2B%2050%25" : ""
            guard address.path == "/api/v2.1/mounts/generated-primary/files/move",
                  address.percentEncodedQuery == "path=\(encodedParent)%2FOriginal%20%2B%20Notes.txt",
                  request.value(forHTTPHeaderField: "Content-Type") == "application/json",
                  Set(fields.keys) == ["toMountId", "toPath", "ifSize", "ifModified", "ifHash"],
                  fields["toMountId"] as? String == "generated-primary", fields["toPath"] as? String == targetPath,
                  fields["ifSize"] as? Int == Self.original.count, fields["ifModified"] as? Int64 == Self.modified,
                  fields["ifHash"] as? String == Self.md5, !moved, !occupied else { throw KoofrRESTFailure.unexpectedReply }
            if disposition == .lateConflict { occupied = true; return (409, [:], Data()) }
            if disposition == .lostBeforeWrite { throw KoofrRESTFailure.unavailable }
            moved = true
            if nested || paneMove { parentStamp += 1 }
            if disposition == .lostAfterWrite { throw KoofrRESTFailure.unavailable }
            if disposition == .stoppedAfterWrite { try await Task.sleep(for: .seconds(10)) }
            let name = disposition == .wrongAcknowledgment ? "Some other name" : finalName
            return (200, [:], Data(#"{"name":"\#(name)"}"#.utf8))
        }

        private func hasRenameRecord() -> Bool {
            let directory = profile.appendingPathComponent("koofr-file-renames", isDirectory: true)
            let records = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
            return records?.filter { $0.hasPrefix("rename-file-") }.count == 1
        }

        private var folderMetadata: String {
            #"{"name":"\#(Self.folderName)","type":"dir","path":"\#(folderPath)","modified":\#(parentStamp)}"#
        }

        private static func path(_ name: String, in folder: String) -> String {
            (folder == "/" ? "" : folder) + "/" + name
        }

        private func metadata(_ name: String, in folder: String, original: Bool = true) -> String {
            let fullPath = Self.path(name, in: folder)
            let path = includeExactPath ? #","path":"\#(fullPath)""# : ""
            let bytes = original ? Self.original : Self.written
            let stamp = Self.modified + (original ? 0 : 1)
            return #"{"name":"\#(name)","type":"file","size":\#(bytes.count),"modified":\#(stamp),"hash":"\#(KoofrRESTTextRevision.md5(of: bytes))"\#(path)}"#
        }
    }
}
#endif
