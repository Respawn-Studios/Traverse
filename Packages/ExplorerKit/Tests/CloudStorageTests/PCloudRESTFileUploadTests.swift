import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct PCloudRESTFileUploadTests {
    @Test(arguments: [false, true])
    func localActivitySkipsAnAbsentProfileButRejectsAnInvalidOne(symlink: Bool) async throws {
        let fixture = try Fixture(.ordinary)
        defer { fixture.remove() }
        let profile = fixture.root.appendingPathComponent("Absent Activity Profile", isDirectory: true)
        let folders = PCloudRESTFolderCreateHistory(stateDirectory: profile)
        let uploads = PCloudRESTFileUploadHistory(stateDirectory: profile)
        let renames = PCloudRESTFolderRenameHistory(stateDirectory: profile)
        let (reader, page) = try await fixture.connect(writing: false)
        let requests = await fixture.wire.requests
        #expect(try await reader.pendingFolderCreations(in: page, history: folders).isEmpty)
        let empty = try await reader.fileUploadActivity(in: page, history: uploads)
        #expect(empty.entries.isEmpty && !empty.isAtCapacity)
        #expect(try await reader.pendingFolderRenames(in: page, history: renames).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: profile.path))

        if symlink { try FileManager.default.createSymbolicLink(at: profile, withDestinationURL: fixture.root) }
        else { try Data().write(to: profile, options: .withoutOverwriting) }
        await #expect(throws: PCloudRESTFolderCreateFailure.activityUnavailable) {
            try await reader.pendingFolderCreations(in: page, history: folders)
        }
        await #expect(throws: PCloudRESTFileUploadFailure.activityUnavailable) {
            try await reader.fileUploadActivity(in: page, history: uploads)
        }
        await #expect(throws: PCloudRESTFolderRenameFailure.activityUnavailable) {
            try await reader.pendingFolderRenames(in: page, history: renames)
        }
        #expect(await fixture.wire.requests == requests)
    }

    enum Mode: Equatable, Sendable {
        case ordinary, keepBoth, empty, emptyLateCollision, editor, revision, duplicate, accountCopy, revisionAccountCopy, tombstone, nameAlias, crossKind
        case latePermission, lateAccount, replacedLocal, replacedReceipt
        case wrongSuffix, reusedID, multipleIDs, lostReply, interruptedReadback, differentColdBytes, stopBefore, stopAfter

        var holdsOriginal: Bool { self == .keepBoth || self == .reusedID }
        var interruptsReadback: Bool { self == .interruptedReadback || self == .differentColdBytes }
        var usesEmptyInput: Bool { self == .empty || self == .emptyLateCollision }
        var hasSelectedOriginal: Bool { self == .editor || self == .revision || self == .duplicate }
        var resultName: String {
            if holdsOriginal || self == .emptyLateCollision { return Fixture.numbered }
            return self == .wrongSuffix ? "Réseau Notes (2).bin" : Fixture.name
        }
    }

    @Test(arguments: [Mode.ordinary, .keepBoth, .empty])
    func uploadsOneExactMultipartAndIndependentlyChecksItsReturnedID(_ mode: Mode) async throws {
        let fixture = try Fixture(mode)
        defer { fixture.remove() }
        let (session, page, offer) = try await fixture.prepare(directChild: mode == .keepBoth)
        let outcome = try await fixture.submit(offer, in: page, using: session)
        guard case .verified(let entry, let pending) = outcome else { Issue.record("Expected a verified upload"); return }
        #expect(pending == nil)
        let targetID: UInt64 = mode == .keepBoth ? 30 : 0
        #expect(entry.fileID == 42 && entry.name == mode.resultName && entry.byteCount == UInt64(offer.byteCount))
        #expect(entry.parentFolderID == targetID)
        #expect(await fixture.wire.posts == 1)
        #expect(await fixture.wire.intentWasDurableAtPost)
        #expect(await fixture.wire.acknowledgementExistedBeforeStat)
        #expect(await fixture.wire.contentReads == 1)
        #expect(try await session.fileUploadActivity(in: page, history: fixture.history).entries.isEmpty)
        await #expect(throws: PCloudRESTFileUploadFailure.changed) {
            try await fixture.submit(offer, in: page, using: session)
        }
        #expect(await fixture.wire.posts == 1)
    }

    @Test(arguments: [Mode.keepBoth, .ordinary, .lostReply])
    @MainActor func largerSingleUploadVerifiesBoundedChunksAndKeepsUncertainActivity(_ mode: Mode) async throws {
        let bytes = Data(repeating: 0x39, count: (5 << 20) + 17)
        let fixture = try Fixture(mode, localContents: bytes)
        defer { fixture.remove() }
        await #expect(throws: PCloudRESTFileUploadFailure.tooLarge) { try await fixture.selection() }
        let single = try await PCloudRESTFileUploadSelection.observe(fixture.file, excluding: [], retaining: true,
            allowingLargerSingleFile: true)
        let (session, root) = try await fixture.connect()
        let page = mode == .keepBoth ? try await session.openFolder("d30", in: root) : root
        let small = fixture.root.appendingPathComponent("Small.txt")
        try Fixture.bytes.write(to: small)
        let other = try await PCloudRESTFileUploadSelection.observe(small, excluding: [], retaining: true)
        await #expect(throws: PCloudRESTFileUploadFailure.invalidName) {
            try await session.uploadFiles([single, other], in: page, excluding: [], history: fixture.history,
                reporting: { _, _ in }, confirming: { true })
        }
        let tooLarge = try FileHandle(forWritingTo: small)
        try tooLarge.truncate(atOffset: UInt64(PCloudRESTFileUploadSelection.maximumSingleFileBytes) + 1)
        try tooLarge.close()
        await #expect(throws: PCloudRESTFileUploadFailure.singleFileTooLarge) {
            try await PCloudRESTFileUploadSelection.observe(small, excluding: [], retaining: true, allowingLargerSingleFile: true)
        }
        #expect(await fixture.wire.posts == 0)

        if mode == .ordinary { await fixture.wire.changeCurrentFile(.differentBytes) }
        let offer = try await session.prepareFileUpload(single, named: Fixture.name, in: page)
        var progress: [Int] = []
        let outcome = try await session.uploadFile(offer, in: page, excluding: [], history: fixture.history,
            reportingReadback: { received, total in
                #expect(total == bytes.count)
                progress.append(received)
            }, confirming: { true })
        switch (mode, outcome) {
        case (.keepBoth, .verified(let item, nil)):
            #expect(item.fileID == 42 && item.name == Fixture.numbered && item.byteCount == UInt64(bytes.count))
            #expect(progress.first == 0 && progress.last == bytes.count && progress.count > 2)
            #expect(zip(progress, progress.dropFirst()).allSatisfy { $0.0 < $0.1 })
            #expect(try await session.fileUploadActivity(in: page, history: fixture.history).entries.isEmpty)
        case (.ordinary, .needsReview(let review)), (.lostReply, .needsReview(let review)):
            let (reader, current) = try await fixture.connect(writing: false)
            let expected: PCloudRESTFileUploadStatus = mode == .lostReply
                ? .matchingCurrentFile(name: Fixture.name) : .acknowledgedButUnverified(name: Fixture.name)
            #expect(try await reader.checkFileUpload(review, in: current, history: fixture.history) { true } == expected)
            #expect(try await reader.fileUploadActivity(in: current, history: fixture.history).entries.map(\.id) == [review.id])
            #expect(progress == (mode == .ordinary ? [0] : []))
        default:
            Issue.record("Unexpected larger upload verification outcome")
        }
        #expect(await fixture.wire.posts == 1)
        #expect(await fixture.wire.contentReads == (mode == .ordinary ? 2 : 1))
    }

    @Test(arguments: [Mode.empty, .emptyLateCollision])
    func createsOneNamedEmptyFileAndReportsTheActualKeepBothName(_ mode: Mode) async throws {
        let fixture = try Fixture(mode)
        defer { fixture.remove() }
        let (session, page) = try await fixture.connect()
        let offer = try await session.prepareEmptyFile(named: Fixture.name, in: page)
        #expect(offer.byteCount == 0)
        guard case .verified(let item, nil) = try await fixture.submit(offer, in: page, using: session)
        else { Issue.record("Expected independently verified empty file"); return }
        #expect(item.fileID == 42 && item.name == mode.resultName && item.byteCount == 0)
        #expect(await fixture.wire.posts == 1)
        #expect(await fixture.wire.intentWasDurableAtPost)
        #expect(await fixture.wire.acknowledgementExistedBeforeStat)
        #expect(await fixture.wire.contentReads == 1)
        await #expect(throws: PCloudRESTFileUploadFailure.changed) {
            try await fixture.submit(offer, in: page, using: session)
        }
        #expect(await fixture.wire.posts == 1)
    }

    @Test func matchingEmptyFileDoesNotAcknowledgeTheRequest() async throws {
        let fixture = try Fixture(.empty)
        defer { fixture.remove() }
        let (session, page) = try await fixture.connect()
        let offer = try await session.prepareEmptyFile(named: Fixture.name, in: page)
        await fixture.wire.loseUploadResponse()
        guard case .needsReview(let review) = try await fixture.submit(offer, in: page, using: session)
        else { Issue.record("Expected unconfirmed empty file in Activity"); return }
        let (reader, root) = try await fixture.connect(writing: false)
        #expect(try await reader.fileUploadActivity(in: root, history: fixture.history).entries.first?.id == review.id)
        #expect(try await reader.checkFileUpload(review, in: root, history: fixture.history) { true } == .matchingCurrentFile(name: Fixture.name))
        #expect(try await reader.fileUploadActivity(in: root, history: fixture.history).entries.map(\.id) == [review.id])
        #expect(await fixture.wire.posts == 1)
    }

    @Test func publishesThePinnedEditorSnapshotWithTheOriginalIntact() async throws {
        let fixture = try Fixture(.editor)
        defer { fixture.remove() }
        let (session, page, draft) = try await fixture.readDraft()
        #expect(page.showsOriginal(for: draft) && draft.name == Fixture.originalName && draft.contents.encoded == Fixture.original)
        let edited = try TextDocumentValue.original(Fixture.edited)
        let offer = try await session.prepareTextCopy(edited, named: Fixture.name, of: draft, in: page)
        guard case .verified(let copy, nil) = try await fixture.submit(offer, in: page, using: session)
        else { Issue.record("Expected a verified draft copy"); return }
        #expect(copy.fileID == 42 && copy.parentFolderID == 30 && copy.name == Fixture.name)
        #expect(await fixture.wire.editorOriginalReads == 2)
        #expect(await fixture.wire.contentReads == 1)
        #expect(await fixture.wire.posts == 1)
    }

    @Test func keepsAnAcknowledgedCopyInReviewIfTheOriginalChangesAfterSubmission() async throws {
        let fixture = try Fixture(.editor)
        defer { fixture.remove() }
        let (session, page, draft) = try await fixture.readDraft()
        let edited = try TextDocumentValue.original(Fixture.edited)
        let offer = try await session.prepareTextCopy(edited, named: Fixture.name, of: draft, in: page)
        await fixture.wire.loseOriginalAfterUpload()
        guard case .needsReview(let review) = try await fixture.submit(offer, in: page, using: session)
        else { Issue.record("Expected pending review after the original changed"); return }
        #expect(await fixture.wire.contentReads == 0)
        let (reader, root) = try await fixture.connect(writing: false)
        #expect(try await reader.checkFileUpload(review, in: root, history: fixture.history) { true } == .verified(name: Fixture.name))
        #expect(await fixture.wire.contentReads == 1)
        #expect(await fixture.wire.posts == 1)
    }

    enum RevisionCopy: CaseIterable, Sendable { case verified, changedChecksum, lostResponse }

    @Test(arguments: RevisionCopy.allCases)
    func copiesOnlyTheExactEarlierVersionAndNeverOverwritesTheCurrentFile(_ state: RevisionCopy) async throws {
        let fixture = try Fixture(.revision)
        defer { fixture.remove() }
        let (session, root) = try await fixture.connect()
        let page = try await session.openFolder("d30", in: root)
        let versions = try await session.revisionHistory(for: "f18", in: page)
        await #expect(throws: PCloudRESTFileUploadFailure.invalidName) {
            try await session.prepareRevisionCopy(61, from: versions, named: Fixture.originalName, in: page)
        }
        if state == .changedChecksum { await fixture.wire.changeRevisionChecksumBeforeUpload() }
        if state == .lostResponse { await fixture.wire.loseUploadResponse() }
        let offer = try await session.prepareRevisionCopy(61, from: versions, named: Fixture.name, in: page)
        let outcome = try await fixture.submit(offer, in: page, using: session)
        switch (state, outcome) {
        case (.verified, .verified(let item, nil)):
            #expect(item.fileID == 42 && item.parentFolderID == 30 && item.name == Fixture.name)
            #expect(await fixture.wire.contentReads == 1)
        case (.changedChecksum, .notSubmitted(nil)):
            #expect(await fixture.wire.posts == 0)
        case (.lostResponse, .needsReview(let review)):
            #expect(try await session.checkFileUpload(review, in: page, history: fixture.history) { true } == .matchingCurrentFile(name: Fixture.name))
        default:
            Issue.record("Unexpected earlier version copy outcome")
        }
        #expect(await fixture.wire.revisionBodyReads == 1)
        #expect(await fixture.wire.revisionChecksumReads == 3)
        #expect(await fixture.wire.posts == (state == .changedChecksum ? 0 : 1))
        #expect(try await session.fileUploadActivity(in: page, history: fixture.history).entries.count == (state == .lostResponse ? 1 : 0))
    }

    enum PaneVersionCase: CaseIterable, Sendable {
        case sameAccount, sameAccountConflict, otherAccount, occupied, lateOccupant, changedVersion, retiredSource, lostReply
    }

    @Test(arguments: PaneVersionCase.allCases)
    func copiesAnEarlierVersionIntoAnIndependentlyBoundPane(_ mode: PaneVersionCase) async throws {
        let original = try Fixture(.revision)
        defer { original.remove() }
        let sameAccount = [.sameAccount, .sameAccountConflict].contains(mode)
        let receiving = try Fixture(sameAccount ? .revision : .revisionAccountCopy)
        defer { receiving.remove() }
        let (source, root) = try await original.connect(writing: false)
        let child = try await source.openFolder("d30", in: root)
        let versions = try await source.revisionHistory(for: "f18", in: child)
        let user: UInt64 = sameAccount ? 7 : 91
        let (target, targetRoot) = try await receiving.connect(user: user)
        let destination = sameAccount ? targetRoot : try await target.openFolder("d30", in: targetRoot)
        #expect(child.canCopyVersion(to: destination))
        if mode == .sameAccountConflict { await receiving.wire.refuseVersionCopyAtSubmission() }
        if mode == .occupied { await receiving.wire.configureAccountCopy(.occupied) }
        if mode == .lateOccupant { await receiving.wire.configureAccountCopy(.lateOccupant) }
        if mode == .changedVersion { await original.wire.changeRevisionChecksumBeforeUpload() }
        if mode == .lostReply { await receiving.wire.loseUploadResponse() }
        let offer = try await target.preparePaneRevisionCopy(61, from: versions, source: source, in: child,
            named: Fixture.name, to: destination) { true }
        if mode == .retiredSource {
            _ = try await source.reopen(child.location, from: child)
            await #expect(throws: PCloudRESTFailure.changed) {
                try await receiving.submit(offer, in: destination, using: target)
            }
            let counts = await (original.wire.revisionBodyReads, receiving.wire.posts)
            #expect(counts == (0, 0))
            return
        }
        let outcome = try await receiving.submit(offer, in: destination, using: target)
        switch (mode, outcome) {
        case (.sameAccount, .verified(let item, nil)), (.otherAccount, .verified(let item, nil)):
            #expect(item.fileID == 42 && item.name == Fixture.name && item.parentFolderID == destination.folder.folderID)
            #expect(await receiving.wire.acknowledgementExistedBeforeStat)
        case (.occupied, .differentNameRequired(nil)), (.lateOccupant, .differentNameRequired(nil)),
             (.sameAccountConflict, .differentNameRequired(nil)), (.changedVersion, .notSubmitted(nil)):
            break
        case (.lostReply, .needsReview(let receipt)):
            await target.disconnect()
            let (reader, freshRoot) = try await receiving.connect(writing: false, user: user)
            let fresh = try await reader.openFolder("d30", in: freshRoot)
            #expect(try await reader.fileUploadActivity(in: fresh, history: receiving.history).entries.map(\.id) == [receipt.id])
            #expect(try await reader.checkFileUpload(receipt, in: fresh, history: receiving.history) { true } == .matchingCurrentFile(name: Fixture.name))
            #expect(try await source.fileUploadActivity(in: child, history: receiving.history).entries.isEmpty)
        default:
            Issue.record("Unexpected pCloud version pane Copy outcome")
        }
        let sourceCounts = await (original.wire.revisionBodyReads, original.wire.posts)
        let receivingCounts = await (receiving.wire.contentReads, receiving.wire.posts)
        #expect(sourceCounts == (mode == .occupied ? 0 : 1, 0))
        let didVerify = [.sameAccount, .otherAccount, .lostReply].contains(mode)
        #expect(receivingCounts == (didVerify ? 1 : 0, didVerify || mode == .sameAccountConflict ? 1 : 0))
        let freshSource = try await source.reopen(child.location, from: child)
        #expect(freshSource.items.contains { $0.id == "f18" && $0.name == Fixture.originalName })
    }

    enum DuplicateCase: CaseIterable, Sendable { case verified, changedSource, lateConflict, lost, invalidReply }

    @Test(arguments: DuplicateCase.allCases)
    func duplicatesTheCheckedFileWithNoOverwriteAndRetainsUnconfirmedRequests(_ result: DuplicateCase) async throws {
        let fixture = try Fixture(.duplicate)
        defer { fixture.remove() }
        await fixture.wire.configureDuplicate(result)
        let (session, root) = try await fixture.connect()
        let page = try await session.openFolder("d30", in: root)
        #expect(page.canDuplicateFile("f18") && !page.canDuplicateFile("d31"))
        await #expect(throws: PCloudRESTFileUploadFailure.invalidName) {
            try await session.prepareDuplicateFile("f18", named: Fixture.originalName, in: page)
        }
        let offer = try await session.prepareDuplicateFile("f18", named: Fixture.name, in: page)
        let outcome = try await fixture.submit(offer, in: page, using: session)
        switch (result, outcome) {
        case (.verified, .verified(let item, nil)):
            #expect(item.fileID == 42 && item.parentFolderID == 30 && item.name == Fixture.name)
            let (reads, acknowledged) = await (fixture.wire.contentReads, fixture.wire.acknowledgementExistedBeforeStat)
            #expect(reads == 1 && acknowledged)
        case (.changedSource, .notSubmitted(nil)), (.lateConflict, .differentNameRequired(nil)):
            #expect(await fixture.wire.contentReads == 0)
        case (.lost, .needsReview(let review)), (.invalidReply, .needsReview(let review)):
            #expect(review.title == "File Copy · \(Fixture.name)")
            #expect(try await session.checkFileUpload(review, in: page, history: fixture.history) { true } == .matchingCurrentFile(name: Fixture.name))
            #expect(await fixture.wire.contentReads == 1)
        default:
            Issue.record("Unexpected server-side pCloud duplicate outcome")
        }
        let activity = try await session.fileUploadActivity(in: page, history: fixture.history)
        #expect(activity.entries.count == ([.lost, .invalidReply].contains(result) ? 1 : 0))
        #expect(await fixture.wire.editorOriginalReads == 1)
        #expect(await fixture.wire.posts == (result == .changedSource ? 0 : 1))
        let latest = try await session.reopen(page.location, from: page)
        #expect(latest.items.first(where: { $0.id == "f18" })?.name == Fixture.originalName)
    }

    enum PaneCopyCase: CaseIterable, Sendable { case verified, occupied, lateConflict, lost, reusedID }

    @Test(arguments: PaneCopyCase.allCases)
    func copiesTheSameNameBetweenOwnedFoldersWithAnIndependentID(_ result: PaneCopyCase) async throws {
        let fixture = try Fixture(.duplicate)
        defer { fixture.remove() }
        await fixture.wire.configurePaneCopy(result)
        let (source, root) = try await fixture.connect(writing: false)
        let child = try await source.openFolder("d30", in: root)
        let (target, destination) = try await fixture.connect()
        #expect(child.canCopyFile("f18", to: destination) && !child.canCopyFile("d31", to: destination))
        let offer = try await target.preparePaneCopy("f18", from: source, in: child, named: Fixture.originalName, to: destination) { true }
        let outcome = try await fixture.submit(offer, in: destination, using: target)
        switch (result, outcome) {
        case (.verified, .verified(let file, nil)):
            #expect(file.fileID == 42 && file.parentFolderID == 0 && file.name == Fixture.originalName)
            #expect(await fixture.wire.acknowledgementExistedBeforeStat)
            #expect(await fixture.wire.contentReads == 1)
        case (.occupied, .differentNameRequired(nil)), (.lateConflict, .differentNameRequired(nil)):
            #expect(await fixture.wire.contentReads == 0)
        case (.lost, .needsReview(let review)), (.reusedID, .needsReview(let review)):
            #expect(try await target.checkFileUpload(review, in: destination, history: fixture.history) { true } == .matchingCurrentFile(name: Fixture.originalName))
            #expect(await fixture.wire.contentReads == 1)
        default: Issue.record("Unexpected pCloud pane copy result")
        }
        let activity = try await target.fileUploadActivity(in: destination, history: fixture.history)
        #expect(activity.entries.count == ([.lost, .reusedID].contains(result) ? 1 : 0))
        #expect(await fixture.wire.editorOriginalReads == (result == .occupied ? 0 : 1))
        #expect(await fixture.wire.posts == (result == .occupied ? 0 : 1))
        let fresh = try await source.reopen(child.location, from: child)
        #expect(fresh.items.contains(where: { $0.id == "f18" && $0.name == Fixture.originalName }))
    }

    @Test func refusesMismatchedSessionsAndRetiredPaneCopiesBeforeReadingTheFile() async throws {
        let fixture = try Fixture(.duplicate)
        defer { fixture.remove() }
        let (source, root) = try await fixture.connect(writing: false)
        let child = try await source.openFolder("d30", in: root)
        let (other, otherRoot) = try await fixture.connect(user: 91)
        let (target, destination) = try await fixture.connect()
        #expect(child.canCopyFile("f18", to: otherRoot))
        await #expect(throws: PCloudRESTFailure.changed) {
            try await other.preparePaneCopy("f18", from: target, in: child, named: Fixture.originalName, to: otherRoot) { true }
        }
        let offer = try await target.preparePaneCopy("f18", from: source, in: child, named: Fixture.originalName, to: destination) { true }
        _ = try await source.reopen(child.location, from: child)
        await #expect(throws: PCloudRESTFailure.changed) {
            try await fixture.submit(offer, in: destination, using: target)
        }
        let (reads, posts) = await (fixture.wire.editorOriginalReads, fixture.wire.posts)
        #expect(reads == 0 && posts == 0)
        #expect(try await target.fileUploadActivity(in: destination, history: fixture.history).entries.isEmpty)
    }

    enum AccountCopyCase: CaseIterable, Sendable { case verified, occupied, lateOccupant, changedSource, lostReply }

    @Test(arguments: AccountCopyCase.allCases)
    func copiesFromASeparateAccountWithOneReceivingUpload(_ result: AccountCopyCase) async throws {
        let original = try Fixture(.duplicate)
        defer { original.remove() }
        let receiving = try Fixture(.accountCopy)
        defer { receiving.remove() }
        let (source, sourceRoot) = try await original.connect(writing: false)
        let (target, targetRoot) = try await receiving.connect(user: 91)
        let child = try await source.openFolder("d30", in: sourceRoot)
        let destination = try await target.openFolder("d30", in: targetRoot)
        #expect(child.folder.folderID == destination.folder.folderID && !child.representsSameAccount(as: destination))
        #expect(child.canCopyFile("f18", to: destination) && !child.canCopyFile("d31", to: destination))
        await receiving.wire.configureAccountCopy(result)
        if result == .changedSource { await original.wire.changeOriginalChecksum(startingWith: 4) }
        let offer = try await target.preparePaneCopy("f18", from: source, in: child, named: Fixture.name, to: destination) { true }
        let outcome = try await receiving.submit(offer, in: destination, using: target)
        switch (result, outcome) {
        case (.verified, .verified(let file, nil)):
            #expect(file.parentFolderID == 30 && file.name == Fixture.name && file.fileID == 42)
            #expect(await receiving.wire.acknowledgementExistedBeforeStat)
        case (.occupied, .differentNameRequired(nil)), (.lateOccupant, .differentNameRequired(nil)),
             (.changedSource, .notSubmitted(nil)):
            break
        case (.lostReply, .needsReview(let review)):
            #expect(try await target.checkFileUpload(review, in: destination, history: receiving.history) { true } == .matchingCurrentFile(name: Fixture.name))
            #expect(try await source.fileUploadActivity(in: child, history: receiving.history).entries.isEmpty)
        default: Issue.record("Unexpected outcome for a copy to another pCloud account")
        }
        let activity = try await target.fileUploadActivity(in: destination, history: receiving.history)
        #expect(activity.entries.count == (result == .lostReply ? 1 : 0))
        let (sourceReads, sourcePosts, destReads, destPosts) = await
            (original.wire.editorOriginalReads, original.wire.posts, receiving.wire.contentReads, receiving.wire.posts)
        #expect(sourcePosts == 0 && sourceReads == (result == .occupied ? 0 : 1))
        #expect(destPosts == ([.verified, .lostReply].contains(result) ? 1 : 0) && destReads == destPosts)
        let fresh = try await source.reopen(child.location, from: child)
        #expect(fresh.items.contains { $0.id == "f18" && $0.name == Fixture.originalName })
    }

    @Test func rejectsOtherAccountsConnectionsVisitsAndTheOriginalName() async throws {
        let fixture = try Fixture(.editor)
        defer { fixture.remove() }
        let (session, page, draft) = try await fixture.readDraft()
        let edited = try TextDocumentValue.original(Fixture.edited)
        for user: UInt64 in [7, 91] {
            let (other, root) = try await fixture.connect(user: user)
            let child = try await other.openFolder("d30", in: root)
            await #expect(throws: PCloudRESTFileUploadFailure.changed) {
                try await other.prepareTextCopy(edited, named: Fixture.name, of: draft, in: child)
            }
        }
        await #expect(throws: PCloudRESTFileUploadFailure.invalidName) {
            try await session.prepareTextCopy(edited, named: "Selected Draft Source (2).txt", of: draft, in: page)
        }
        let nonUTF8 = try TextDocumentValue.edited("Unicode", format: .init(bom: true, lineEnding: .lf, encoding: .utf16LittleEndian))
        await #expect(throws: PCloudRESTEditorDraftFailure.unsupportedText) {
            try await session.prepareTextCopy(nonUTF8, named: Fixture.name, of: draft, in: page)
        }
        let offer = try await session.prepareTextCopy(edited, named: Fixture.name, of: draft, in: page)
        let fresh = try await session.reopen(page.location, from: page)
        #expect(!fresh.showsOriginal(for: draft))
        await #expect(throws: PCloudRESTFileUploadFailure.changed) {
            try await session.prepareTextCopy(edited, named: Fixture.name, of: draft, in: fresh)
        }
        await #expect(throws: PCloudRESTFileUploadFailure.changed) {
            try await fixture.submit(offer, in: fresh, using: session)
        }
        #expect(await fixture.wire.posts == 0)
    }

    @MainActor @Test(arguments: [false, true])
    func refusesChangedOriginalBytesOrRetiredEditorBeforePost(originalChanged: Bool) async throws {
        let fixture = try Fixture(.editor)
        defer { fixture.remove() }
        let (session, page, draft) = try await fixture.readDraft()
        let edited = try TextDocumentValue.original(Fixture.edited)
        let offer = try await session.prepareTextCopy(edited, named: Fixture.name, of: draft, in: page)
        let presentation = Presentation()
        if originalChanged { await fixture.wire.changeOriginalBytes() }
        else { await fixture.wire.beforeReceivingInventory { presentation.current = false } }
        let outcome = try await session.uploadFile(offer, in: page, excluding: [], history: fixture.history) { presentation.current }
        guard case .notSubmitted(nil) = outcome else { Issue.record("A stale draft reached submission"); return }
        #expect(await fixture.wire.editorOriginalReads == 2)
        #expect(await fixture.wire.posts == 0)
        #expect(try await session.fileUploadActivity(in: page, history: fixture.history).entries.isEmpty)
    }

    @MainActor private final class Presentation { var current = true }

    @Test func independentDefaultOffAndDeepOrStalePageRefuse() async throws {
        let fixture = try Fixture(.ordinary)
        defer { fixture.remove() }
        let source = try await fixture.selection()
        let (reader, root) = try await fixture.connect(writing: false, creatingFolders: true)
        #expect(root.canOfferFolderCreation && !root.canOfferFileUpload)
        await #expect(throws: PCloudRESTFileUploadFailure.unavailable) {
            try await reader.prepareFileUpload(source, named: Fixture.name, in: root)
        }
        await #expect(throws: PCloudRESTFileUploadFailure.unavailable) {
            try await reader.prepareEmptyFile(named: Fixture.name, in: root)
        }
        let (writer, initial) = try await fixture.connect()
        let approved = try await writer.prepareFileUpload(source, named: Fixture.name, in: initial)
        let child = try await writer.openFolder("d30", in: initial)
        let deep = try await writer.openFolder("d31", in: child)
        #expect(child.canOfferFileUpload && child.canUploadLocalFiles && !deep.canOfferFileUpload && !deep.canUploadLocalFiles)
        await #expect(throws: PCloudRESTFileUploadFailure.unavailable) {
            try await writer.prepareFileUpload(source, named: Fixture.name, in: deep)
        }
        await #expect(throws: PCloudRESTFileUploadFailure.unavailable) {
            try await writer.prepareEmptyFile(named: Fixture.name, in: deep)
        }
        await #expect(throws: PCloudRESTFailure.changed) { try await fixture.submit(approved, in: initial, using: writer) }
        #expect(await fixture.wire.posts == 0)
    }

    enum NestedUpload: CaseIterable, Sendable {
        case newFile, localCopy, ancestorChanged, localFileReplaced, permissionRevoked, lostReply, acknowledged
    }

    @Test func nestedIntentFitsTheLongestCheckedRouteAndFilename() throws {
        let part = "s\u{FF000}?"
        let folderName = String(repeating: part, count: 42) + "???"
        let filename = String(repeating: part, count: 36) + "????"
        #expect(folderName.utf8.count == 255 && filename.utf8.count == 220)
        let ids = [UInt64(0)] + (0..<15).map { UInt64.max - UInt64($0) }
        let folderBytes = Data(folderName.utf8).base64EncodedString()
        let parents: [[String: Any]] = ids.dropLast().map {
            ["id": NSNumber(value: $0), "name": $0 == 0 ? Data("/".utf8).base64EncodedString() : folderBytes]
        }
        let record: [String: Any] = ["id": NSNumber(value: ids[15]), "parentID": NSNumber(value: ids[14]),
                                     "name": folderBytes, "ancestors": parents]
        let folder = try JSONDecoder().decode(PCloudRecordedFolder.self, from: JSONSerialization.data(withJSONObject: record))
        let intent = PCloudFileUploadIntent(account: Data(repeating: 7, count: 32), parent: folder, name: filename, body: Data())
        try intent.validate()
        let encoded = try JSONEncoder().encode(intent)
        #expect(encoded.count > 8 << 10 && encoded.count <= PCloudFileUploadIntent.maximumBytes)
        #expect(try JSONDecoder().decode(PCloudFileUploadIntent.self, from: encoded) == intent)
    }

    @Test func reconnectRemembersNestedUploadOnlyForTheNewGrant() async throws {
        let fixture = try Fixture(.ordinary)
        defer { fixture.remove() }
        let keychain = GeneratedLoginKeychain()
        let vault = PCloudRESTSavedConnection(backend: keychain)
        let grant = PCloudRESTGrant(userID: 7, region: .europe, token: "generated-pcloud-upload-7")
        let readOnly = try await vault.remember(grant, nickname: "Browse")
        let shallow = try await vault.remember(grant, nickname: "Root and first level", permitsCreation: true)
        let (authorized, page) = try await fixture.connect(creatingFolders: true, nestedLocalUploads: true)
        let fresh = try await authorized.rememberConnection(in: vault, from: page, nickname: "Nested writes", retainingWriteAccess: true)
        let cold = PCloudRESTSavedConnection(backend: keychain)
        for shortcut in [readOnly, shallow, fresh] {
            let reopened = try await cold.reconnect(shortcut, generatedRequest: { try await fixture.wire.send($0, limit: $1) })
            let child = try await reopened.session.openFolder("d30", in: reopened.page)
            let deep = try await reopened.session.openFolder("d31", in: child)
            #expect(child.canUploadLocalFiles == (shortcut != readOnly))
            #expect(deep.canUploadLocalFiles == (shortcut == fresh))
            #expect(!deep.canOfferFolderCreation && !deep.canOfferFileUpload)
            if shortcut == fresh {
                #expect(try await reopened.session.prepareEmptyFile(named: Fixture.name, in: deep).byteCount == 0)
            }
        }
        #expect(await fixture.wire.posts == 0)
    }

    @Test(arguments: NestedUpload.allCases)
    func nestedLocalWritesUseTheExactRouteAndLeaveOtherWritesHeld(_ kind: NestedUpload) async throws {
        let mode: Mode = switch kind {
        case .newFile: .empty
        case .lostReply: .lostReply
        case .acknowledged: .interruptedReadback
        default: .ordinary
        }
        let fixture = try Fixture(mode)
        defer { fixture.remove() }
        let (session, root) = try await fixture.connect(creatingFolders: true, nestedLocalUploads: true)
        let child = try await session.openFolder("d30", in: root)
        let page = try await session.openFolder("d31", in: child)
        #expect(page.canUploadLocalFiles && !page.canOfferFolderCreation && !page.canOfferFileUpload)
        if kind == .ancestorChanged { await fixture.wire.moveAncestorAfterReservation() }
        if kind == .localFileReplaced { await fixture.wire.replaceLocalFileAfterReservation() }
        if kind == .permissionRevoked { await fixture.wire.revokeNestedWriteAfterReservation() }
        let offer = if kind == .newFile {
            try await session.prepareEmptyFile(named: Fixture.name, in: page)
        } else {
            try await session.prepareFileUpload(fixture.selection(), named: Fixture.name, in: page)
        }
        let outcome = try await fixture.submit(offer, in: page, using: session)
        switch (kind, outcome) {
        case (.newFile, .verified(let item, nil)), (.localCopy, .verified(let item, nil)):
            #expect(item.parentFolderID == 31 && item.name == Fixture.name && item.byteCount == UInt64(offer.byteCount))
            #expect(await fixture.wire.posts == 1)
            #expect(await fixture.wire.contentReads == 1)
        case (.ancestorChanged, .notSubmitted(nil)), (.localFileReplaced, .notSubmitted(nil)), (.permissionRevoked, .notSubmitted(nil)):
            #expect(await fixture.wire.posts == 0)
            #expect(await fixture.wire.contentReads == 0)
            #expect(try await session.fileUploadActivity(in: page, history: fixture.history).entries.isEmpty)
        case (.lostReply, .needsReview(let review)), (.acknowledged, .needsReview(let review)):
            let (cold, reconnected) = try await fixture.connect(writing: false)
            #expect(try await cold.fileUploadActivity(in: reconnected, history: fixture.history).entries.map(\.id) == [review.id])
            let expected: PCloudRESTFileUploadStatus = kind == .lostReply
                ? .matchingCurrentFile(name: Fixture.name) : .verified(name: Fixture.name)
            #expect(try await cold.checkFileUpload(review, in: reconnected, history: fixture.history) { true } == expected)
            await fixture.wire.renameAncestor()
            let refused: PCloudRESTFileUploadStatus = kind == .lostReply ? .unconfirmed : .acknowledgedButUnverified(name: Fixture.name)
            #expect(try await cold.checkFileUpload(review, in: reconnected, history: fixture.history) { true } == refused)
            #expect(await fixture.wire.posts == 1)
            #expect(await fixture.wire.contentReads == 1)
            #expect(try await cold.fileUploadActivity(in: reconnected, history: fixture.history).entries.map(\.id) == [review.id])
        default: Issue.record("A nested upload lost its exact route or submission boundary")
        }
        #expect(try Data(contentsOf: fixture.file) == (mode.usesEmptyInput ? Data() : Fixture.bytes))
    }

    @Test(arguments: [Mode.tombstone, .nameAlias, .crossKind])
    func refusesADeletedOrAliasedNameRatherThanReusingItsIdentity(_ mode: Mode) async throws {
        let fixture = try Fixture(mode)
        defer { fixture.remove() }
        let (session, page, offer) = try await fixture.prepare()
        guard case .differentNameRequired(nil) = try await fixture.submit(offer, in: page, using: session)
        else { Issue.record("Expected an explicit different-name result"); return }
        #expect(await fixture.wire.posts == 0)
        #expect(try await session.fileUploadActivity(in: page, history: fixture.history).entries.isEmpty)
    }

    @Test(arguments: [Mode.latePermission, .lateAccount, .replacedLocal, .replacedReceipt])
    func revalidatesAccountFolderLocalSourceAndReceiptBeforePost(_ mode: Mode) async throws {
        let fixture = try Fixture(mode)
        defer { fixture.remove() }
        let (session, page, offer) = try await fixture.prepare()
        guard case .notSubmitted = try await fixture.submit(offer, in: page, using: session)
        else { Issue.record("The preflight should refuse before POST"); return }
        #expect(await fixture.wire.posts == 0)
    }

    @Test(arguments: [Mode.wrongSuffix, .reusedID, .multipleIDs, .lostReply])
    func ambiguousReplyLeavesOneNonReplayableIntent(_ mode: Mode) async throws {
        let fixture = try Fixture(mode)
        defer { fixture.remove() }
        let (session, page, offer) = try await fixture.prepare()
        guard case .needsReview(let initial) = try await fixture.submit(offer, in: page, using: session)
        else { Issue.record("Expected a retained unconfirmed request"); return }
        let (reopened, current) = try await fixture.connect()
        let activity = try await reopened.fileUploadActivity(in: current, history: fixture.history)
        let record = try #require(activity.entries.first)
        #expect(record.id == initial.id)
        let matches = [.multipleIDs, .lostReply].contains(mode)
        let expected: PCloudRESTFileUploadStatus = matches ? .matchingCurrentFile(name: Fixture.name) : .unconfirmed
        #expect(try await reopened.checkFileUpload(record, in: current, history: fixture.history) { true } == expected)
        let source = try await fixture.selection()
        let overlapping = try await reopened.prepareFileUpload(source, named: Fixture.numbered, in: current)
        await #expect(throws: PCloudRESTFileUploadFailure.awaitingReview) {
            try await fixture.submit(overlapping, in: current, using: reopened)
        }
        #expect(await fixture.wire.posts == 1)
        #expect(await fixture.wire.contentReads == (matches ? 1 : 0))
    }

    @Test(arguments: [Mode.interruptedReadback, .differentColdBytes])
    func acknowledgesBeforeReadbackAndColdCheckRemainsAccountBoundAndReadOnly(_ mode: Mode) async throws {
        let fixture = try Fixture(mode)
        defer { fixture.remove() }
        let (writer, initial, offer) = try await fixture.prepare(directChild: true)
        guard case .needsReview(let published) = try await fixture.submit(offer, in: initial, using: writer)
        else { Issue.record("The interrupted readback should leave acknowledged Activity"); return }
        await writer.disconnect()
        let (other, otherRoot) = try await fixture.connect(writing: false, user: 91)
        #expect(try await other.fileUploadActivity(in: otherRoot, history: fixture.history).entries.isEmpty)
        let beforeWrongAccount = await fixture.wire.requests
        await #expect(throws: PCloudRESTFileUploadFailure.changed) {
            try await other.checkFileUpload(published, in: otherRoot, history: fixture.history) { true }
        }
        #expect(await fixture.wire.requests == beforeWrongAccount)

        let (reader, root) = try await fixture.connect(writing: false)
        #expect(!root.canOfferFileUpload)
        let activity = try await reader.fileUploadActivity(in: root, history: fixture.history)
        let record = try #require(activity.entries.first)
        #expect(record.id == published.id && record.parentName == "Local Work")
        let result = try await reader.checkFileUpload(record, in: root, history: fixture.history) { true }
        let expected: PCloudRESTFileUploadStatus = mode == .differentColdBytes
            ? .acknowledgedButUnverified(name: Fixture.name) : .verified(name: Fixture.name)
        #expect(result == expected)
        #expect(await fixture.wire.contentReads == 1)
        #expect(try await reader.fileUploadActivity(in: root, history: fixture.history).entries.count == 1)
        let beforeClear = await fixture.wire.requests
        try await reader.forgetFileUpload(record, in: root, history: fixture.history) { true }
        #expect(await fixture.wire.requests == beforeClear && beforeClear > 0)
        #expect(try await reader.fileUploadActivity(in: root, history: fixture.history).entries.isEmpty)
        #expect(await fixture.wire.posts == 1)
    }

    @Test(arguments: [Mode.stopBefore, .stopAfter])
    func stopPreservesTheSubmissionBoundary(_ mode: Mode) async throws {
        let fixture = try Fixture(mode)
        defer { fixture.remove() }
        let (session, page, offer) = try await fixture.prepare()
        let task = Task { try await fixture.submit(offer, in: page, using: session) }
        do {
            try await fixture.waitForHold()
            task.cancel()
            switch (mode, try await task.value) {
            case (.stopBefore, .notSubmitted(nil)), (.stopAfter, .needsReview): break
            default: Issue.record("Stop reported the wrong submission state")
            }
        } catch {
            task.cancel()
            _ = await task.result
            throw error
        }
        let (reader, root) = try await fixture.connect(writing: false)
        let review = try await reader.fileUploadActivity(in: root, history: fixture.history).entries
        if mode == .stopBefore {
            #expect(review.isEmpty)
        } else {
            let record = try #require(review.first)
            #expect(try await reader.checkFileUpload(record, in: root, history: fixture.history) { true } == .matchingCurrentFile(name: Fixture.name))
        }
        #expect(await fixture.wire.posts == (mode == .stopBefore ? 0 : 1))
    }

    @MainActor
    @Test(arguments: [false, true])
    func settlesAnAcknowledgedLocalUploadWhenFocusMovesOrStopArrives(_ stop: Bool) async throws {
        let fixture = try Fixture(.ordinary)
        defer { fixture.remove() }
        let (session, page, offer) = try await fixture.prepare()
        var isPresenting = true
        await fixture.wire.beforeUploadReply {
            isPresenting = false
            if stop { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let outcome = try await session.uploadFile(offer, in: page, excluding: [], history: fixture.history) { isPresenting }
        #expect(!isPresenting)
        #expect(await fixture.wire.posts == 1)
        switch (stop, outcome) {
        case (false, .verified(let file, nil)):
            #expect(file.fileID == 42 && file.name == Fixture.name)
            #expect(await fixture.wire.contentReads == 1)
            #expect(try await session.fileUploadActivity(in: page, history: fixture.history).entries.isEmpty)
        case (true, .needsReview(let review)):
            #expect(await fixture.wire.contentReads == 0)
            let (cold, root) = try await fixture.connect(writing: false)
            #expect(try await cold.checkFileUpload(review, in: root, history: fixture.history) { true }
                == .verified(name: Fixture.name))
            #expect(try await cold.fileUploadActivity(in: root, history: fixture.history).entries.map(\.id) == [review.id])
        default: Issue.record("Expected checked completion or an acknowledged Stop")
        }
        #expect(await fixture.wire.posts == 1)
    }

    enum CurrentFileChange: CaseIterable, Sendable { case missing, alias, differentBytes, replacedAfterRead }

    @Test(arguments: CurrentFileChange.allCases)
    func unacknowledgedUploadOnlyReportsOneExactStableMatchingFile(_ change: CurrentFileChange) async throws {
        let fixture = try Fixture(.lostReply)
        defer { fixture.remove() }
        let (writer, page, offer) = try await fixture.prepare()
        guard case .needsReview(let review) = try await fixture.submit(offer, in: page, using: writer)
        else { Issue.record("Expected an unacknowledged upload"); return }
        await writer.disconnect()
        await fixture.wire.changeCurrentFile(change)
        let (reader, current) = try await fixture.connect(writing: false)
        #expect(try await reader.checkFileUpload(review, in: current, history: fixture.history) { true } == .unconfirmed)
        #expect(await fixture.wire.contentReads == ([.differentBytes, .replacedAfterRead].contains(change) ? 1 : 0))
        #expect(await fixture.wire.posts == 1)
        #expect(try await reader.fileUploadActivity(in: current, history: fixture.history).entries.map(\.id) == [review.id])
    }

    @Test func refusesOutOfScopeLocalFilesAndAmbiguousProviderSuffixes() async throws {
        let fixture = try Fixture(.ordinary)
        defer { fixture.remove() }
        await #expect(throws: PCloudRESTFileUploadFailure.localFileUnavailable) {
            try await PCloudRESTFileUploadSelection.observe(fixture.file, excluding: [fixture.root], retaining: true)
        }
        let descriptor = try FileHandle(forWritingTo: fixture.file)
        try descriptor.truncate(atOffset: UInt64(PCloudRESTFileUploadSelection.maximumBytes) + 1)
        try descriptor.close()
        await #expect(throws: PCloudRESTFileUploadFailure.tooLarge) { try await fixture.selection() }
        #expect(PCloudFileUploadName.accepts("Readme (2)", for: "Readme"))
        #expect(PCloudFileUploadName.accepts("Archive.tar (239).gz", for: "Archive.tar.gz"))
        for name in ["Readme (1)", "Readme (02)", "Readme (10000)", "Readme (٢)", "README (2)", "Readme (2).bin"] {
            #expect(!PCloudFileUploadName.accepts(name, for: "Readme"))
        }
        #expect(!PCloudRESTSession.acceptsFileUploadName("bad\"name.txt"))
        #expect(!PCloudRESTSession.acceptsFileUploadName("bad\r\nname.txt"))
    }
}

private extension PCloudRESTFileUploadTests {
    struct Fixture: Sendable {
        static let name = "Réseau Notes.txt"
        static let numbered = "Réseau Notes (2).txt"
        static let bytes = Data([0, 0x0d, 0x0a, 0x39, 0xff])
        static let originalName = "Selected Draft Source.txt"
        static let original = Data("Generated original\n".utf8)
        static let edited = Data("Edited draft ✓\n".utf8)
        static let earlier = Data([0x39, 0, 0xff, 0x07])
        let root: URL
        let file: URL
        let history: PCloudRESTFileUploadHistory
        let wire: Wire

        init(_ mode: Mode, localContents: Data? = nil) throws {
            root = try LocalStorageTestFixtures.directory()
            file = root.appendingPathComponent("Generated Input.bin")
            history = .init(stateDirectory: root)
            wire = Wire(root: root, file: file, mode: mode, localContents: localContents)
            try (localContents ?? (mode.usesEmptyInput ? Data() : Self.bytes)).write(to: file)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }

        func selection() async throws -> PCloudRESTFileUploadSelection {
            try await .observe(file, excluding: [], retaining: true)
        }

        func connect(writing: Bool = true, creatingFolders: Bool = false, user: UInt64 = 7, nestedLocalUploads: Bool = false) async throws
            -> (PCloudRESTSession, PCloudRESTFolderPage) {
            let session = try PCloudRESTSession(region: .europe, oauthUserID: user, accessToken: "generated-pcloud-upload-\(user)",
                allowingFolderCreation: creatingFolders, allowingFileUpload: writing,
                allowingNestedLocalUploads: nestedLocalUploads,
                generatedRequest: { [wire] in try await wire.send($0, limit: $1) })
            return (session, try await session.openRoot())
        }

        func prepare(directChild: Bool = false) async throws -> (PCloudRESTSession, PCloudRESTFolderPage, PCloudRESTFileUploadOffer) {
            let (session, root) = try await connect()
            let page = directChild ? try await session.openFolder("d30", in: root) : root
            let source = try await selection()
            return (session, page, try await session.prepareFileUpload(source, named: Self.name, in: page))
        }

        func readDraft() async throws -> (PCloudRESTSession, PCloudRESTFolderPage, PCloudRESTEditorDraft) {
            let (session, root) = try await connect()
            let child = try await session.openFolder("d30", in: root)
            return (session, child, try await session.readEditorDraft(id: "f18", in: child) { true })
        }

        func submit(_ offer: PCloudRESTFileUploadOffer, in page: PCloudRESTFolderPage, using session: PCloudRESTSession) async throws
            -> PCloudRESTFileUploadOutcome {
            try await session.uploadFile(offer, in: page, excluding: [], history: history) { true }
        }

        func waitForHold() async throws {
            for _ in 0..<200 {
                if await wire.holding { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw PCloudRESTFailure.unexpectedReply
        }
    }

    actor Wire {
        let root: URL
        let input: URL
        let mode: Mode
        let body: Data
        private(set) var requests = 0
        private(set) var posts = 0
        private(set) var contentReads = 0
        private(set) var editorOriginalReads = 0
        private(set) var revisionBodyReads = 0
        private(set) var revisionChecksumReads = 0
        private(set) var holding = false
        private(set) var intentWasDurableAtPost = false
        private(set) var acknowledgementExistedBeforeStat = false
        private var accountReads = 0
        private var statReads = 0
        private var sentFolder: UInt64?
        private var original = Fixture.original
        private var suppressUploadReply = false
        private var originalGoesMissing = false
        private var changesLateRevisionChecksum = false
        private var duplicateCase = DuplicateCase.verified
        private var paneCopyCase: PaneCopyCase?
        private var refusesVersionCopy = false
        private var accountCopyCase: AccountCopyCase?
        private var receivingInventoryReads = 0
        private var changesOriginalChecksumFrom: Int?
        private var originalChecksumReads = 0
        private var currentFileChange: CurrentFileChange?
        private var beforeInventory: (@MainActor @Sendable () -> Void)?
        private var beforeUploadAnswer: (@MainActor @Sendable () -> Void)?
        private var lateAncestorMove = false
        private var lateInputReplacement = false
        private var latePermissionRevocation = false
        private var nestedPermissionRevoked = false
        private var ancestorRenamed = false
        private let modified = "Tue, 14 Nov 2023 10:00:00 +0000"

        init(root: URL, file: URL, mode: Mode, localContents: Data?) {
            self.root = root
            self.input = file
            self.mode = mode
            switch mode {
            case .empty, .emptyLateCollision: body = Data()
            case .editor: body = Fixture.edited
            case .revision, .revisionAccountCopy: body = Fixture.earlier
            case .duplicate, .accountCopy: body = Fixture.original
            default: body = localContents ?? Fixture.bytes
            }
        }

        func loseUploadResponse() { suppressUploadReply = true }
        func changeOriginalBytes() { original = Data(repeating: 65, count: original.count) }
        func loseOriginalAfterUpload() { originalGoesMissing = true }
        func changeRevisionChecksumBeforeUpload() { changesLateRevisionChecksum = true }
        func refuseVersionCopyAtSubmission() { refusesVersionCopy = true }
        func configureDuplicate(_ result: DuplicateCase) { duplicateCase = result }
        func configurePaneCopy(_ result: PaneCopyCase) { paneCopyCase = result }
        func configureAccountCopy(_ result: AccountCopyCase) { accountCopyCase = result }
        func changeOriginalChecksum(startingWith read: Int) { changesOriginalChecksumFrom = read }
        func changeCurrentFile(_ change: CurrentFileChange) { currentFileChange = change }
        func beforeReceivingInventory(_ body: @escaping @MainActor @Sendable () -> Void) { beforeInventory = body }
        func beforeUploadReply(_ body: @escaping @MainActor @Sendable () -> Void) { beforeUploadAnswer = body }
        func moveAncestorAfterReservation() { lateAncestorMove = true }
        func renameAncestor() { ancestorRenamed = true }
        func replaceLocalFileAfterReservation() { lateInputReplacement = true }
        func revokeNestedWriteAfterReservation() { latePermissionRevocation = true }

        private var resultName: String { paneCopyCase == nil ? mode.resultName : Fixture.originalName }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            requests += 1
            guard let url = request.url, url.scheme == "https", url.user == nil, url.password == nil else {
                throw PCloudRESTFailure.unexpectedReply
            }
            let bearer = request.value(forHTTPHeaderField: "Authorization")
            let content = mode == .differentColdBytes || currentFileChange == .differentBytes
                ? Data(repeating: 0x4d, count: body.count) : body
            if url.host == "c63.pcloud.com" {
                if url.path == "/generated/earlier", mode == .revision {
                    guard url.query == nil, bearer == nil, request.value(forHTTPHeaderField: "Cookie") == nil,
                          request.httpMethod == "GET", limit == Fixture.earlier.count else { throw PCloudRESTFailure.unexpectedReply }
                    revisionBodyReads += 1
                    return (200, Fixture.earlier)
                }
                if url.path == "/generated/original", mode == .editor || mode == .duplicate {
                    guard url.query == nil, bearer == nil, request.value(forHTTPHeaderField: "Cookie") == nil,
                          request.httpMethod == "GET", limit == original.count else { throw PCloudRESTFailure.unexpectedReply }
                    editorOriginalReads += 1
                    return (200, original)
                }
                guard sentFolder != nil, url.path == "/generated/key", url.query == nil, bearer == nil,
                      request.value(forHTTPHeaderField: "Cookie") == nil, request.httpMethod == "GET", limit == body.count
                else { throw PCloudRESTFailure.unexpectedReply }
                contentReads += 1
                return (200, content)
            }
            guard url.host == "eapi.pcloud.com", let bearer,
                  ["Bearer generated-pcloud-upload-7", "Bearer generated-pcloud-upload-91"].contains(bearer) else {
                throw PCloudRESTFailure.unexpectedReply
            }
            let message: String
            if url.path == "/copyfile", mode == .duplicate || mode == .revision {
                let receipt = try readIntent()
                let copyingVersion = mode == .revision
                let target: UInt64 = copyingVersion || paneCopyCase != nil ? 0 : 30
                let encoded = paneCopyCase == nil ? "R%C3%A9seau%20Notes.txt" : "Selected%20Draft%20Source.txt"
                let versionQuery = copyingVersion ? "&revisionid=61" : ""
                guard request.httpMethod == "POST", url.query == nil, bearer.hasSuffix("-7"), sentFolder == nil,
                      request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded",
                      request.httpBody == Data("fileid=18\(versionQuery)&tofolderid=\(target)&toname=\(encoded)&noover=1".utf8),
                      receipt.isDuplicate == true, receipt.matches(copyingVersion ? Fixture.earlier : original),
                      receipt.name == resultName, receipt.parent.id == target
                else { throw PCloudRESTFailure.unexpectedReply }
                posts += 1
                if duplicateCase == .lateConflict || paneCopyCase == .lateConflict || refusesVersionCopy {
                    return (200, Data(#"{"result":2004,"error":"Name in use"}"#.utf8))
                }
                sentFolder = target
                if duplicateCase == .lost || paneCopyCase == .lost { throw PCloudRESTFailure.unavailable }
                let unexpected = duplicateCase == .invalidReply ? #","deletedfileid":"18""# : ""
                let id = paneCopyCase == .reusedID ? 18 : 42
                message = #"{"result":0,"metadata":\#(file(id, resultName, target))\#(unexpected)}"#
            } else if url.path == "/uploadfile" {
                let receivingID: UInt64 = mode == .accountCopy || mode == .revisionAccountCopy ? 91 : 7
                guard request.httpMethod == "POST", url.query == nil, bearer.hasSuffix("-\(receivingID)"), sentFolder == nil,
                      let type = request.value(forHTTPHeaderField: "Content-Type"),
                      type.hasPrefix("multipart/form-data; boundary=Traverse-"),
                      let boundary = type.components(separatedBy: "boundary=").last else { throw PCloudRESTFailure.unexpectedReply }
                let receipt = try readIntent()
                let folder = receipt.parent.id
                if folder == 31 {
                    #expect(receipt.version == 2 && receipt.parent.trail.map(\.id) == [0, 30, 31]
                        && receipt.parent.trail.map(\.name) == ["/", "Local Work", "Deeper"])
                }
                var expected = Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"folderid\"\r\n\r\n\(folder)\r\n"
                    + "--\(boundary)\r\nContent-Disposition: form-data; name=\"nopartial\"\r\n\r\n1\r\n"
                    + "--\(boundary)\r\nContent-Disposition: form-data; name=\"renameifexists\"\r\n\r\n1\r\n"
                    + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(Fixture.name)\"\r\n"
                    + "Content-Type: application/octet-stream\r\n\r\n").utf8)
                expected.append(body)
                expected.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
                guard request.httpBody == expected, receipt.matches(body), receipt.name == Fixture.name,
                      receipt.account == PCloudFileUploadIntent.account(region: .europe, userID: receivingID)
                else { throw PCloudRESTFailure.unexpectedReply }
                intentWasDurableAtPost = true
                posts += 1
                sentFolder = folder
                if mode == .stopAfter { try await hold() }
                if mode == .lostReply || accountCopyCase == .lostReply || suppressUploadReply { throw PCloudRESTFailure.unavailable }
                let id = mode == .reusedID ? 18 : 42
                let ids = mode == .multipleIDs ? "42,43" : String(id)
                message = #"{"result":0,"fileids":[\#(ids)],"metadata":[\#(file(id, mode.resultName, folder))]}"#
                await beforeUploadAnswer?()
            } else {
                guard request.httpMethod == "GET", request.httpBody == nil else { throw PCloudRESTFailure.unexpectedReply }
                switch url.path {
                case "/userinfo":
                    guard url.query == nil else { throw PCloudRESTFailure.unexpectedReply }
                    accountReads += 1
                    let user = bearer.hasSuffix("-91") ? 91 : (mode == .lateAccount && accountReads > 1 ? 81 : 7)
                    message = #"{"result":0,"userid":\#(user)}"#
                case "/listfolder":
                    if mode == .stopBefore && !holding && url.query == "folderid=0&showdeleted=1" { try await hold() }
                    if mode == .editor && url.query == "folderid=30&showdeleted=1" && sentFolder == nil {
                        await beforeInventory?()
                    }
                    message = try list(url)
                case "/stat":
                    if mode == .revision && url.query == "fileid=18" {
                        message = #"{"result":0,"metadata":\#(file(18, Fixture.originalName, 30, size: original.count))}"#
                        break
                    }
                    guard url.query == "fileid=42", let folder = sentFolder else { throw PCloudRESTFailure.unexpectedReply }
                    statReads += 1
                    let intent = try readIntent()
                    let ackArea = root.appendingPathComponent("pcloud-file-upload-acknowledgements", isDirectory: true)
                    let ackName = PCloudFileUploadAcknowledgement.recordName(intent.id)
                    let ack = try JSONDecoder().decode(PCloudFileUploadAcknowledgement.self, from: Data(contentsOf: ackArea.appendingPathComponent(ackName)))
                    try ack.validate(for: intent)
                    acknowledgementExistedBeforeStat = true
                    if mode.interruptsReadback && statReads == 1 { throw PCloudRESTFailure.unavailable }
                    message = #"{"result":0,"metadata":\#(file(42, resultName, folder))}"#
                case "/checksumfile":
                    if url.query == "fileid=18", mode == .editor || mode == .duplicate {
                        originalChecksumReads += 1
                        let observed = duplicateCase == .changedSource && originalChecksumReads >= 3
                            || changesOriginalChecksumFrom.map { originalChecksumReads >= $0 } == true
                            ? Data(repeating: 71, count: original.count) : original
                        message = checksum(observed, metadata: file(18, Fixture.originalName, 30, size: original.count))
                    } else {
                        guard url.query == "fileid=42", let folder = sentFolder else { throw PCloudRESTFailure.unexpectedReply }
                        message = checksum(content, metadata: file(42, resultName, folder))
                    }
                case "/listrevisions":
                    guard mode == .revision, url.query == "fileid=18" || url.query == "fileid=18&showchecksums=1"
                    else { throw PCloudRESTFailure.unexpectedReply }
                    var checksumField = ""
                    if url.query?.contains("showchecksums=1") == true {
                        revisionChecksumReads += 1
                        let observed = changesLateRevisionChecksum && revisionChecksumReads == 3 ? Data("late".utf8) : Fixture.earlier
                        let digest = Insecure.SHA1.hash(data: observed).map { String(format: "%02x", $0) }.joined()
                        checksumField = #","sha1":"\#(digest)""#
                    }
                    let selected = file(18, Fixture.originalName, 30, size: original.count)
                    message = #"{"result":0,"metadata":\#(selected),"revisions":[{"revisionid":61,"size":\#(Fixture.earlier.count),"hash":"1234","created":"Tue, 14 Nov 2023 10:00:00 +0000"\#(checksumField)}]}"#
                case "/getfilelink":
                    let path: String
                    switch url.query {
                    case "fileid=18&forcedownload=1&skipfilename=1" where mode == .editor || mode == .duplicate: path = "original"
                    case "fileid=18&revisionid=61&forcedownload=1&skipfilename=1" where mode == .revision: path = "earlier"
                    case "fileid=42&forcedownload=1&skipfilename=1" where sentFolder != nil: path = "key"
                    default: throw PCloudRESTFailure.unexpectedReply
                    }
                    message = #"{"result":0,"hosts":["c63.pcloud.com"],"path":"/generated/\#(path)","expires":"Thu, 05 Oct 2090 09:00:00 +0000"}"#
                default:
                    throw PCloudRESTFailure.unexpectedReply
                }
            }
            let bytes = Data(message.utf8)
            guard bytes.count <= limit else { throw PCloudRESTFailure.responseLimit }
            return (200, bytes)
        }

        private func checksum(_ bytes: Data, metadata: String) -> String {
            let sha1 = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let sha256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return #"{"result":0,"metadata":\#(metadata),"sha1":"\#(sha1)","sha256":"\#(sha256)"}"#
        }

        private func hold() async throws {
            holding = true
            try await Task.sleep(for: .seconds(5))
            throw PCloudRESTFailure.unexpectedReply
        }

        private func list(_ url: URL) throws -> String {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            guard query.count == 2 || query.count == 3, query.first?.name == "folderid",
                  let address = query.first?.value, let folder = UInt64(address), [0, 30, 31].contains(folder)
            else { throw PCloudRESTFailure.unexpectedReply }
            let full = url.query == "folderid=\(folder)&showdeleted=1"
            let foldersOnly = url.query == "folderid=\(folder)&noshares=1&nofiles=1"
            guard full || foldersOnly || url.query == "folderid=\(folder)&noshares=1" else { throw PCloudRESTFailure.unexpectedReply }
            if foldersOnly && folder == 30 && (lateAncestorMove || latePermissionRevocation) && (try? readIntent()) != nil {
                if lateAncestorMove { ancestorRenamed = true }
                if latePermissionRevocation { nestedPermissionRevoked = true }
            }
            if full && folder == 31 && lateInputReplacement && (try? readIntent()) != nil {
                try body.write(to: input, options: .atomic)
            }
            if full && mode == .replacedLocal { try body.write(to: input, options: .atomic) }
            if full && mode == .replacedReceipt {
                let receipt = try readIntent()
                let directory = root.appendingPathComponent("pcloud-file-uploads", isDirectory: true)
                try JSONEncoder().encode(receipt).write(to: directory.appendingPathComponent(receipt.recordName), options: .atomic)
            }
            var entries: [String] = []
            if folder == 0 { entries.append(directory(30, ancestorRenamed ? "Moved Work" : "Local Work", parent: 0)) }
            if folder == 30 { entries.append(directory(31, "Deeper", parent: 30)) }
            if !foldersOnly {
                let receivesConflict = folder == (mode == .keepBoth ? 30 : 0)
                if mode.holdsOriginal && receivesConflict {
                    entries.append(file(18, Fixture.name, folder, size: mode == .reusedID ? body.count + 1 : nil))
                }
                if mode == .emptyLateCollision && sentFolder == folder { entries.append(file(18, Fixture.name, folder)) }
                if mode.hasSelectedOriginal && folder == 30 && (!originalGoesMissing || sentFolder == nil) {
                    entries.append(file(18, Fixture.originalName, folder, size: original.count))
                }
                if mode == .nameAlias && folder == 0 { entries.append(file(18, "réseau notes.txt", folder)) }
                if mode == .crossKind && folder == 0 { entries.append(directory(44, Fixture.name, parent: 0)) }
                if mode == .tombstone && folder == 0 && full { entries.append(file(18, Fixture.numbered, folder, deleted: true)) }
                if paneCopyCase == .occupied && folder == 0 { entries.append(file(53, Fixture.originalName, folder)) }
                if (mode == .accountCopy || mode == .revisionAccountCopy) && folder == 30 && full {
                    receivingInventoryReads += 1
                    if accountCopyCase == .occupied || (accountCopyCase == .lateOccupant && receivingInventoryReads >= 2) {
                        entries.append(file(53, Fixture.name, folder))
                    }
                }
                if sentFolder == folder && currentFileChange != .missing {
                    let replacement = full && currentFileChange == .replacedAfterRead && contentReads > 0
                    entries.append(file(replacement ? 43 : 42, resultName, folder))
                    if currentFileChange == .alias { entries.append(file(44, resultName.uppercased(), folder)) }
                }
            }
            let folderName = folder == 0 ? "/" : (folder == 30 ? (ancestorRenamed ? "Moved Work" : "Local Work") : "Deeper")
            let parent = folder == 31 ? 30 : 0
            let item = directory(folder, folderName, parent: UInt64(parent))
            let canCreate = !(full && (mode == .latePermission || folder == 31 && nestedPermissionRevoked))
            return #"{"result":0,"metadata":\#(item.dropLast()),"cancreate":\#(canCreate),"contents":[\#(entries.joined(separator: ","))]}}"#
        }

        private func directory(_ id: UInt64, _ name: String, parent: UInt64) -> String {
            #"{"id":"d\#(id)","folderid":\#(id),"isfolder":true,"ismine":true,"isshared":false,"parentfolderid":\#(parent),"name":"\#(name)","modified":"\#(modified)"}"#
        }

        private func file(_ id: Int, _ name: String, _ folder: UInt64, deleted: Bool = false, size: Int? = nil) -> String {
            let tombstone = deleted ? ",\"isdeleted\":true" : ""
            return #"{"id":"f\#(id)","fileid":\#(id),"isfolder":false,"ismine":true,"isshared":false,"parentfolderid":\#(folder),"name":"\#(name)","modified":"\#(modified)","size":\#(size ?? body.count),"hash":321\#(tombstone)}"#
        }

        private func readIntent() throws -> PCloudFileUploadIntent {
            let directory = root.appendingPathComponent("pcloud-file-uploads", isDirectory: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("upload-") }
            guard names.count == 1, let name = names.first else { throw PCloudRESTFailure.unexpectedReply }
            let bytes = try Data(contentsOf: directory.appendingPathComponent(name))
            let result = try JSONDecoder().decode(PCloudFileUploadIntent.self, from: bytes)
            try result.validate()
            return result
        }
    }
}
#endif
