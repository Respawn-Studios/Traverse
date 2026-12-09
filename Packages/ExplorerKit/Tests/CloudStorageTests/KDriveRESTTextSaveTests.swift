import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct KDriveRESTTextSaveTests {
    enum EarlierRestore: CaseIterable, Sendable {
        case verified, staleHead, retired, changedBytes, unchanged, readOnly, stopped, precondition, lost
    }

    @Test(arguments: EarlierRestore.allCases)
    func restoresEarlierTextOnlyWithTheCheckedHeadAndLocalBackup(_ mode: EarlierRestore) async throws {
        let reply: ReplyMode = switch mode {
        case .precondition: .precondition
        case .lost: .lost
        default: .verified
        }
        let fixture = try Fixture(mode: reply, restoring: mode)
        defer { fixture.remove() }
        let (session, root) = try await fixture.connect(allowingSave: mode != .readOnly)
        let page = try await session.openFolder(40, in: root)
        let row = try #require(page.items.first)
        let draft = mode == .verified ? try await session.readOriginalTextDraft(row, in: page) : nil
        let versions = try await session.versionHistory(for: row.id, in: page) { true }
        let selected = try #require(versions.versions.first)
        let restore: @Sendable () async throws -> KDriveRESTTextSaveOutcome = {
            try await session.restoreEarlierTextVersion(selected.id, from: versions, in: page, history: fixture.history) { true }
        }
        if mode == .staleHead { await fixture.wire.change(.sameBytesDifferentTag) }
        switch mode {
        case .staleHead:
            await #expect(throws: KDriveRESTTextSaveFailure.changed) { try await restore() }
        case .retired, .changedBytes:
            await #expect(throws: KDriveRESTFailure.changed) { try await restore() }
        case .unchanged:
            await #expect(throws: KDriveRESTTextSaveFailure.unchanged) { try await restore() }
        case .readOnly:
            await #expect(throws: KDriveRESTTextSaveFailure.unavailable) { try await restore() }
        case .stopped:
            let task = Task { try await restore() }
            defer { task.cancel() }
            try await fixture.waitForHold()
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
        case .verified, .precondition, .lost:
            let outcome = try await restore()
            let review: KDriveRESTTextSaveReview
            switch (mode, outcome) {
            case (.verified, .verified(let saved)):
                #expect(saved.backupSettled && saved.nextDraft == nil && saved.review.verifiedAt != nil)
                review = saved.review
            case (.precondition, .sawPreconditionFailure(let refused)),
                (.lost, .needsReview(let refused)):
                review = refused
            default: Issue.record("The restore did not report the checked settlement"); return
            }
            #expect(await fixture.wire.hadExactBackupAtPost)
            #expect(await fixture.wire.uploadValidators == [Fixture.originalTag])
            if let draft {
                await #expect(throws: KDriveRESTTextSaveFailure.changed) {
                    try await session.validateOriginalTextDraftForSave(draft, in: page)
                }
            }
            let (reader, reopened) = try await fixture.connect(allowingSave: false)
            #expect(try await reader.pendingOriginalTextSaves(in: reopened, history: fixture.history).map(\.id) == [review.id])
            #expect(try await reader.readOriginalTextSaveBackup(review, in: reopened, history: fixture.history).encoded == Fixture.original)
            let folder = try await reader.openFolder(40, in: reopened)
            let state = try await reader.checkOriginalTextSave(review, in: folder, history: fixture.history)
            #expect(state == (mode == .precondition ? .matchingOriginal : .matchingSubmission))
            let refusal: KDriveRESTTextSaveFailure = mode == .precondition ? .awaitingReview : .changed
            await #expect(throws: refusal) { try await restore() }
            #expect(await fixture.wire.current == (mode == .precondition ? Fixture.original : Fixture.earlier))
        }
        let submitted = [.verified, .precondition, .lost].contains(mode)
        #expect(await fixture.wire.posts == (submitted ? 1 : 0))
        if !submitted { #expect(try await session.pendingOriginalTextSaves(in: page, history: fixture.history).isEmpty) }
        let earlierReads = switch mode {
        case .staleHead, .readOnly: 0
        case .retired, .unchanged: 1
        case .precondition: 3
        default: 2
        }
        #expect(await fixture.wire.earlierReads == earlierReads)
    }

    @Test func kDriveCheckedSaveRetainsExactBackupForReadOnlyReconnect() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        #expect(page.canOfferOriginalTextDraft && draft.contents.encoded == Fixture.original)
        #expect(try await writer.readCurrentOriginalText(from: draft, in: page).encoded == Fixture.original)
        let outcome = try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        guard case .verified(let verified) = outcome else { Issue.record("The conditional update was not verified"); return }
        let review = verified.review
        #expect(verified.backupSettled && verified.nextDraft?.contents.encoded == Fixture.edited)
        #expect(await fixture.wire.posts == 1)
        #expect(await fixture.wire.hadExactBackupAtPost)
        #expect(review.filename == "Note.txt" && review.backupByteCount == Fixture.original.count)
        #expect(try await writer.readCurrentOriginalText(from: draft, in: page).encoded == Fixture.edited)

        let (reader, root) = try await fixture.connect(allowingSave: false)
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await reader.readCurrentOriginalText(from: draft, in: root)
        }
        let pending = try await reader.pendingOriginalTextSaves(in: root, history: fixture.history)
        #expect(pending.map(\.id) == [review.id])
        #expect(try await reader.checkOriginalTextSave(review, in: root, history: fixture.history) == .matchingSubmission)
        let requests = await fixture.wire.requests
        #expect(try await reader.readOriginalTextSaveBackup(review, in: root, history: fixture.history).encoded == Fixture.original)
        try await reader.retireOriginalTextSaveBackup(review, in: root, history: fixture.history) { true }
        #expect(try await reader.pendingOriginalTextSaves(in: root, history: fixture.history).isEmpty)
        #expect(await fixture.wire.requests == requests)
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        }
        #expect(await fixture.wire.posts == 1)
        #expect(await fixture.wire.current == Fixture.edited)
    }


    @Test func kDriveVerifiedDraftRenewsTwiceWithTwoIndependentBackups() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (writer, page, firstDraft) = try await fixture.draft()
        let first = try await writer.saveOriginalText(Fixture.edit(), from: firstDraft, in: page, history: fixture.history) { true }
        guard case .verified(let firstResult) = first else { Issue.record("First save did not verify"); return }
        let secondDraft = try #require(firstResult.nextDraft)
        #expect(firstResult.backupSettled && firstResult.review.verifiedAt != nil)
        #expect(secondDraft.id != firstDraft.id && secondDraft.contents.encoded == Fixture.edited)
        #expect(secondDraft.original.revision.etag == Fixture.newTag)
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await writer.saveOriginalText(Fixture.secondEdit(), from: firstDraft, in: page, history: fixture.history) { true }
        }

        let second = try await writer.saveOriginalText(Fixture.secondEdit(), from: secondDraft, in: page, history: fixture.history) { true }
        guard case .verified(let secondResult) = second else { Issue.record("Second save did not verify"); return }
        let thirdDraft = try #require(secondResult.nextDraft)
        #expect(secondResult.backupSettled && thirdDraft.id != secondDraft.id)
        #expect(thirdDraft.contents.encoded == Fixture.editedAgain && thirdDraft.original.revision.etag == Fixture.secondTag)
        #expect(await fixture.wire.uploadValidators == [Fixture.originalTag, Fixture.newTag])
        #expect(await fixture.wire.hadExactBackupAtPost)
        await writer.disconnect()

        let (reader, root) = try await fixture.connect(allowingSave: false)
        let reviews = try await reader.pendingOriginalTextSaves(in: root, history: fixture.history)
        #expect(Set(reviews.map(\.id)) == Set([firstResult.review.id, secondResult.review.id]))
        #expect(reviews.allSatisfy { $0.verifiedAt != nil })
        let requests = await fixture.wire.requests
        #expect(try await reader.readOriginalTextSaveBackup(firstResult.review, in: root, history: fixture.history).encoded == Fixture.original)
        #expect(try await reader.readOriginalTextSaveBackup(secondResult.review, in: root, history: fixture.history).encoded == Fixture.edited)
        #expect(await fixture.wire.requests == requests)
    }

    @Test func kDriveDifferentFilesKeepTheirOwnDraftSaveAuthority() async throws {
        let fixture = try Fixture(includingSecondFile: true)
        defer { fixture.remove() }
        let (session, page, first) = try await fixture.draft()
        let original = try #require(page.items.first { $0.id == first.file.id })
        let other = try #require(page.items.first { $0.id != first.file.id })
        let latest = try await session.readOriginalTextDraft(original, in: page)
        let otherDraft = try await session.readOriginalTextDraft(other, in: page)
        #expect(otherDraft.contents.encoded == Fixture.otherOriginal && otherDraft.file.id != latest.file.id)

        let beforeSave = await fixture.wire.requests
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await session.validateOriginalTextDraftForSave(first, in: page)
        }
        try await session.validateOriginalTextDraftForSave(latest, in: page)
        try await session.validateOriginalTextDraftForSave(otherDraft, in: page)
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await session.saveOriginalText(Fixture.edit(), from: first, in: page, history: fixture.history) { true }
        }
        #expect(await fixture.wire.requests == beforeSave)
        let outcome = try await session.saveOriginalText(Fixture.edit(), from: latest, in: page, history: fixture.history) { true }
        guard case .verified(let saved) = outcome, let successor = saved.nextDraft else {
            Issue.record("Opening the other file invalidated a checked first draft")
            return
        }
        #expect(successor.file.id == latest.file.id && successor.contents.encoded == Fixture.edited)
        let afterSave = await fixture.wire.requests
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await session.saveOriginalText(Fixture.secondEdit(), from: latest, in: page, history: fixture.history) { true }
        }
        await #expect(throws: KDriveRESTTextSaveFailure.unchanged) {
            try await session.saveOriginalText(otherDraft.contents, from: otherDraft, in: page, history: fixture.history) { true }
        }
        #expect(await fixture.wire.requests == afterSave)
        #expect(await fixture.wire.uploadValidators == [Fixture.originalTag])

        let refreshed = try await session.refresh(page)
        let afterRefresh = await fixture.wire.requests
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await session.saveOriginalText(Fixture.secondEdit(), from: successor, in: refreshed, history: fixture.history) { true }
        }
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await session.saveOriginalText(otherDraft.contents, from: otherDraft, in: refreshed, history: fixture.history) { true }
        }
        #expect(await fixture.wire.requests == afterRefresh)
    }

    @Test func kDriveChangedRevisionAfterSettlementReturnsNoDraftOrSecondUpload() async throws {
        let fixture = try Fixture(mode: .changedReread)
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        let outcome = try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        guard case .verified(let result) = outcome else { Issue.record("Remote verification was lost"); return }
        #expect(result.backupSettled && result.nextDraft == nil)
        #expect(await fixture.wire.current == Fixture.edited)
        #expect(await fixture.wire.posts == 1)
        #expect(await fixture.wire.downloads == 3)
        let requests = await fixture.wire.requests
        #expect(try await writer.readOriginalTextSaveBackup(result.review, in: page, history: fixture.history).encoded == Fixture.original)
        #expect(await fixture.wire.requests == requests)
    }

    @Test func kDriveReplacementOfTheVerifiedBackupRefusesContinuation() async throws {
        let fixture = try Fixture(mode: .replacedArchive)
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        let outcome = try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        guard case .verified(let result) = outcome else { Issue.record("Private backup replacement changed the remote result"); return }
        #expect(!result.backupSettled && result.nextDraft == nil)
        #expect(await fixture.wire.replacedArchive)
        #expect(await fixture.wire.posts == 1)
    }

    @Test func kDriveUnavailableArchiveKeepsTheVerifiedActiveBackupVisible() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let unavailable = fixture.root.appendingPathComponent(KDriveRESTTextSaveHistory.verifiedNamespace.leaf)
        try Data().write(to: unavailable, options: [.withoutOverwriting])
        let (writer, page, draft) = try await fixture.draft()
        let outcome = try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        guard case .verified(let result) = outcome else { Issue.record("An unavailable archive changed the remote outcome"); return }
        #expect(!result.backupSettled && result.nextDraft == nil && result.review.verifiedAt == nil)
        let report = try await writer.originalTextSaveActivity(in: page, history: fixture.history)
        #expect(report.hasUnavailableRecords && report.reviews.map(\.id) == [result.review.id])
        #expect(try await writer.readOriginalTextSaveBackup(result.review, in: page, history: fixture.history).encoded == Fixture.original)
        let (another, freshPage, freshDraft) = try await fixture.draft()
        await #expect(throws: KDriveRESTTextSaveFailure.awaitingReview) {
            try await another.saveOriginalText(Fixture.secondEdit(), from: freshDraft, in: freshPage, history: fixture.history) { true }
        }
        #expect(await fixture.wire.posts == 1)
    }

    @Test func kDriveFullArchiveDoesNotReleaseActiveCustody() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let archived = PrivateProviderIntents<KDriveRESTVerifiedTextBackup>(stateDirectory: fixture.root,
            namespace: KDriveRESTTextSaveHistory.verifiedNamespace)
        for _ in 0..<32 { _ = try await archived.add(Fixture.verifiedBackup(for: Fixture.intent())) }
        let (writer, page, draft) = try await fixture.draft()
        let outcome = try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        guard case .verified(let result) = outcome else { Issue.record("A full archive changed the remote outcome"); return }
        #expect(!result.backupSettled && result.nextDraft == nil)
        let items = try await writer.pendingOriginalTextSaves(in: page, history: fixture.history)
        #expect(items.count == 33 && items.filter { $0.verifiedAt == nil }.map(\.id) == [result.review.id])
        #expect(try await writer.readOriginalTextSaveBackup(result.review, in: page, history: fixture.history).encoded == Fixture.original)
        let (other, freshPage, freshDraft) = try await fixture.draft()
        await #expect(throws: KDriveRESTTextSaveFailure.awaitingReview) {
            try await other.saveOriginalText(Fixture.secondEdit(), from: freshDraft, in: freshPage, history: fixture.history) { true }
        }
        #expect(await fixture.wire.posts == 1)
    }

    @Test func kDriveDuplicateColdCustodyPrefersActiveWithoutReleasingItsReservation() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let intent = Fixture.intent()
        _ = try await fixture.history.add(intent)
        let archived = PrivateProviderIntents<KDriveRESTVerifiedTextBackup>(stateDirectory: fixture.root,
            namespace: KDriveRESTTextSaveHistory.verifiedNamespace)
        _ = try await archived.add(Fixture.verifiedBackup(for: intent))

        let (writer, page, draft) = try await fixture.draft()
        let before = try await writer.pendingOriginalTextSaves(in: page, history: fixture.history)
        let review = try #require(before.first)
        #expect(before.count == 1 && review.id == intent.id && review.verifiedAt == nil)
        await #expect(throws: KDriveRESTTextSaveFailure.awaitingReview) {
            try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        }
        #expect(await fixture.wire.posts == 0)
        #expect(try await writer.readOriginalTextSaveBackup(review, in: page, history: fixture.history).encoded == Fixture.original)
        try await writer.retireOriginalTextSaveBackup(review, in: page, history: fixture.history) { true }
        let after = try await writer.pendingOriginalTextSaves(in: page, history: fixture.history)
        #expect(after.count == 1 && after.first?.id == intent.id && after.first?.verifiedAt != nil)
    }

    @Test func kDriveBrowseOnlyAndContinuationRowsGrantNoTextBodyAccess() async throws {
        let fixture = try Fixture(mode: .paged)
        defer { fixture.remove() }
        let (browser, root) = try await fixture.connect(allowingSave: false)
        let folder = try await browser.openFolder(40, in: root)
        #expect(!folder.permitsOriginalTextSave)
        await #expect(throws: KDriveRESTTextSaveFailure.unavailable) {
            try await browser.readOriginalTextDraft(try #require(folder.items.first), in: folder)
        }
        let (optedIn, ownRoot) = try await fixture.connect()
        let partial = try await optedIn.openFolder(40, in: ownRoot)
        #expect(partial.hasMore && !partial.isCompleteListing)
        let last = try await optedIn.nextPage(in: partial)
        #expect(!last.hasMore && !last.isCompleteListing && !last.canOfferOriginalTextDraft)
        await #expect(throws: KDriveRESTTextSaveFailure.unavailable) {
            try await optedIn.readOriginalTextDraft(try #require(last.items.first), in: last)
        }
        #expect(await fixture.wire.downloads == 0)
        #expect(await fixture.wire.posts == 0)
    }

    enum InvalidDraftMetadata: Equatable, Sendable {
        case missingWrite, sentinelTag, missingTag, locked, missingStatus, wrongParent, sharedFile, wrongMIME
    }

    @Test(arguments: [InvalidDraftMetadata.missingWrite, .sentinelTag, .missingTag,
                      .locked, .missingStatus, .wrongParent, .sharedFile, .wrongMIME])
    func kDriveDraftRefusesUnboundOrUnqualifiedMetadata(_ invalid: InvalidDraftMetadata) async throws {
        let fixture = try Fixture(invalid: invalid)
        defer { fixture.remove() }
        let (session, root) = try await fixture.connect()
        let page = try await session.openFolder(40, in: root)
        let row = try #require(page.items.first)
        let expected: KDriveRESTTextSaveFailure = [.sentinelTag, .wrongMIME].contains(invalid) ? .unavailable : .changed
        await #expect(throws: expected) { try await session.readOriginalTextDraft(row, in: page) }
        #expect(await fixture.wire.downloads == 0)
        #expect(await fixture.wire.posts == 0)
    }

    enum StaleSource: Equatable, Sendable { case user, organization, sameBytesDifferentTag, movedParent }

    @Test(arguments: [StaleSource.user, .organization, .sameBytesDifferentTag, .movedParent])
    func kDriveStaleAccountRouteOrValidatorRefusesBeforeAnotherBodyRead(_ stale: StaleSource) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        await fixture.wire.change(stale)
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        }
        #expect(await fixture.wire.downloads == 1)
        #expect(await fixture.wire.posts == 0)
        #expect(try await writer.pendingOriginalTextSaves(in: page, history: fixture.history).isEmpty)
    }

    @Test func kDriveLateParentMoveRefusesAfterBackupWithoutSubmitting() async throws {
        let fixture = try Fixture(mode: .lateMove)
        defer { fixture.remove() }
        let (session, page, draft) = try await fixture.draft()
        let outcome = try await session.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        guard case .notSubmitted(let review) = outcome else { Issue.record("The late move did not refuse submission"); return }
        #expect(await fixture.wire.posts == 0)
        #expect(try await session.readOriginalTextSaveBackup(review, in: page, history: fixture.history).encoded == Fixture.original)
        let downloads = await fixture.wire.downloads
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await session.checkOriginalTextSave(review, in: page, history: fixture.history)
        }
        #expect(await fixture.wire.downloads == downloads)
    }

    enum ReplyMode: Equatable, Sendable {
        case verified, precondition, unrecognizedPrecondition, wrongAcknowledgement, wrongReadback, sameTag
        case lost, lateMove, stopBefore, stopAfter, paged, changedReread, replacedArchive
    }

    @Test(arguments: [ReplyMode.precondition, .unrecognizedPrecondition, .wrongAcknowledgement, .wrongReadback, .sameTag, .lost])
    func kDriveUncertainRepliesRemainReadOnlyAcrossReconnect(_ mode: ReplyMode) async throws {
        let fixture = try Fixture(mode: mode)
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        let outcome = try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        switch (mode, outcome) {
        case (.precondition, .sawPreconditionFailure), (.unrecognizedPrecondition, .needsReview),
             (.wrongAcknowledgement, .needsReview), (.wrongReadback, .needsReview), (.sameTag, .needsReview),
             (.lost, .needsReview): break
        default: Issue.record("The original update settled incorrectly")
        }
        #expect(await fixture.wire.posts == 1)
        #expect(await fixture.wire.hadExactBackupAtPost)
        await writer.disconnect()
        let (cold, root) = try await fixture.connect(allowingSave: false)
        let reviews = try await cold.pendingOriginalTextSaves(in: root, history: fixture.history)
        let review = try #require(reviews.first)
        #expect(reviews.count == 1)
        #expect(try await cold.readOriginalTextSaveBackup(review, in: root, history: fixture.history).encoded == Fixture.original)
        let reported = try await cold.checkOriginalTextSave(review, in: root, history: fixture.history)
        let expected: KDriveRESTTextSaveStatus = switch mode {
        case .lost, .wrongAcknowledgement: .matchingSubmission
        case .wrongReadback, .sameTag: .differentObject
        default: .matchingOriginal
        }
        #expect(reported == expected)
        #expect(await fixture.wire.posts == 1)
    }

    @Test func kDrivePendingReceiptPreventsAnotherSubmissionOfTheSameFile() async throws {
        let fixture = try Fixture(mode: .precondition)
        defer { fixture.remove() }
        let (first, page, draft) = try await fixture.draft()
        let outcome = try await first.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        guard case .sawPreconditionFailure = outcome else { Issue.record("The generated refusal did not settle"); return }
        let (second, freshPage, freshDraft) = try await fixture.draft()
        await #expect(throws: KDriveRESTTextSaveFailure.awaitingReview) {
            try await second.saveOriginalText(Fixture.edit(), from: freshDraft, in: freshPage, history: fixture.history) { true }
        }
        #expect(await fixture.wire.posts == 1)
    }

    @Test(arguments: [ReplyMode.stopBefore, .stopAfter])
    func kDriveStopDrainsAndAnActiveReceiptCannotBeRetired(_ mode: ReplyMode) async throws {
        let fixture = try Fixture(mode: mode)
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        let (reader, root) = try await fixture.connect(allowingSave: false)
        let worker = Task {
            try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        }
        do {
            try await fixture.waitForHold()
            #expect(try await reader.pendingOriginalTextSaves(in: root, history: fixture.history).isEmpty)
            if mode == .stopAfter {
                let pending = try #require(await fixture.wire.submittedRecord)
                let requests = await fixture.wire.requests
                await #expect(throws: KDriveRESTTextSaveFailure.backupUnavailable) {
                    try await reader.retireOriginalTextSaveBackup(pending, in: root, history: fixture.history) { true }
                }
                #expect(await fixture.wire.requests == requests)
            }
            worker.cancel()
            let result = try await worker.value
            switch (mode, result) {
            case (.stopBefore, .notSubmitted), (.stopAfter, .needsReview): break
            default: Issue.record("Cancelled write settled incorrectly")
            }
        } catch {
            worker.cancel()
            _ = await worker.result
            throw error
        }
        let pending = try await reader.pendingOriginalTextSaves(in: root, history: fixture.history)
        let review = try #require(pending.first)
        #expect(try await reader.checkOriginalTextSave(review, in: root, history: fixture.history)
            == (mode == .stopBefore ? .matchingOriginal : .matchingSubmission))
        #expect(await fixture.wire.posts == (mode == .stopBefore ? 0 : 1))
    }

    @Test func kDriveColdBackupRefusesAnotherAccountAndRetiredPage() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let (writer, page, draft) = try await fixture.draft()
        let result = try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        guard case .verified(let verified) = result else { Issue.record("The expected backup was unavailable"); return }
        let review = verified.review
        let (other, otherRoot) = try await fixture.connect(allowingSave: false, token: Fixture.otherToken)
        let (owner, oldRoot) = try await fixture.connect(allowingSave: false)
        let ownerRoot = try await owner.refresh(oldRoot)
        let requests = await fixture.wire.requests
        #expect(try await other.pendingOriginalTextSaves(in: otherRoot, history: fixture.history).isEmpty)
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await other.checkOriginalTextSave(review, in: otherRoot, history: fixture.history)
        }
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await other.readOriginalTextSaveBackup(review, in: otherRoot, history: fixture.history)
        }
        await #expect(throws: KDriveRESTTextSaveFailure.changed) {
            try await other.retireOriginalTextSaveBackup(review, in: otherRoot, history: fixture.history) { true }
        }
        await #expect(throws: KDriveRESTFailure.changed) {
            try await owner.retireOriginalTextSaveBackup(review, in: oldRoot, history: fixture.history) { true }
        }
        #expect(try await owner.readOriginalTextSaveBackup(review, in: ownerRoot, history: fixture.history).encoded == Fixture.original)
        #expect(await fixture.wire.requests == requests)
    }
}

private extension KDriveRESTTextSaveTests {
    enum CopyMode: Sendable, CaseIterable {
        case verified, providerName, providerNameInterrupted, occupied, lateConflict, lost, alteredBytes, latePermission
    }

    enum FolderMode: Sendable, CaseIterable { case verified, occupied, revoked, lost, differentID }

    @Test(arguments: FolderMode.allCases)
    func checkedNewKDriveFolderRequiresSeparateCapabilityAndAVisibleIdentity(_ mode: FolderMode) async throws {
        let fixture = try Fixture(folderMode: mode)
        defer { fixture.remove() }
        let history = KDriveRESTFileCopyHistory(stateDirectory: fixture.root)
        let (session, root) = try await fixture.connect(allowingSave: false, allowingCopies: true)
        #expect(!root.canOfferNewFolders)
        let page = try await session.openFolder(40, in: root)
        #expect(page.canOfferNewFolders)
        let name = Fixture.newFolder
        let before = await fixture.wire.requests
        #expect(try await session.createFolder(named: name, in: page, history: history) { false }
                == .notSubmitted(localRecordRetained: false))
        #expect(await fixture.wire.requests == before)
        let outcome = try await session.createFolder(named: name, in: page, history: history) { true }
        let submitted = mode == .occupied || mode == .revoked ? 0 : 1
        switch mode {
        case .verified: #expect(outcome == .verified(name: name, localRecordRetained: false))
        case .occupied: #expect(outcome == .nameInUse(localRecordRetained: false))
        case .revoked: #expect(outcome == .notSubmitted(localRecordRetained: false))
        case .lost, .differentID: #expect(outcome == .needsReview)
        }
        let records = try await session.pendingFileCopies(in: page, history: history)
        if mode == .lost || mode == .differentID {
            let record = try #require(records.first)
            #expect(records.count == 1 && record.createsFolder && record.name == name)
            let (reader, reopenedRoot) = try await fixture.connect(allowingSave: false)
            #expect(!record.canCheck(in: reopenedRoot))
            let reopened = try await reader.openFolder(40, in: reopenedRoot)
            #expect(!reopened.canOfferNewFolders && record.canCheck(in: reopened))
            #expect(try await reader.checkFileCopy(record, in: reopened, history: history) { true } == .folderVisible)
            let (other, otherRoot) = try await fixture.connect(allowingSave: false, token: Fixture.otherToken)
            #expect(try await other.pendingFileCopies(in: otherRoot, history: history).isEmpty)
        } else {
            #expect(records.isEmpty)
        }
        #expect(await fixture.wire.folderPosts == submitted)
        #expect(await fixture.wire.copyPosts == 0)
        #expect(await fixture.wire.posts == 0)
        #expect(await fixture.wire.downloads == 0)
    }

    @Test(arguments: CopyMode.allCases)
    func checkedNewKDriveFilesNeverReplaceAndKeepUnconfirmedReview(_ mode: CopyMode) async throws {
        let fixture = try Fixture(copyMode: mode)
        defer { fixture.remove() }
        let history = KDriveRESTFileCopyHistory(stateDirectory: fixture.root)
        let (writer, root) = try await fixture.connect(allowingSave: false, allowingCopies: true)
        await #expect(throws: KDriveRESTFileCopyFailure.unavailable) {
            try await writer.createEmptyFile(named: "Draft Copy.md", in: root, history: history) { true }
        }
        let page = try await writer.openFolder(40, in: root)
        #expect(page.canOfferNewFiles && page.canOfferTextDraft && !page.canOfferOriginalTextDraft)
        let original = try #require(page.items.first { $0.id == 51 })
        let draft = try await writer.readOriginalTextDraft(original, in: page)
        await #expect(throws: KDriveRESTTextSaveFailure.unavailable) {
            try await writer.saveOriginalText(Fixture.edit(), from: draft, in: page, history: fixture.history) { true }
        }
        let before = await fixture.wire.requests
        #expect(try await writer.createEmptyFile(named: "Blank", in: page, history: history) { false }
            == .notSubmitted(localRecordRetained: false))
        #expect(await fixture.wire.requests == before)
        await #expect(throws: KDriveRESTFileCopyFailure.invalidName) {
            try await writer.publishTextCopy(Fixture.edit(), named: "note.txt", from: draft, in: page, history: history) { true }
        }
        let outcome = try await writer.publishTextCopy(Fixture.edit(), named: "Draft Copy.md", from: draft, in: page, history: history) { true }
        switch mode {
        case .verified: #expect(outcome == .verified(name: "Draft Copy.md", localRecordRetained: false))
        case .providerName: #expect(outcome == .verified(name: "Draft Copy (1).md", localRecordRetained: false))
        case .occupied, .lateConflict: #expect(outcome == .nameInUse(localRecordRetained: false))
        case .latePermission: #expect(outcome == .notSubmitted(localRecordRetained: false))
        case .lost, .alteredBytes, .providerNameInterrupted: #expect(outcome == .needsReview)
        }
        let writes = mode == .occupied || mode == .latePermission ? 0 : 1
        #expect(await fixture.wire.copyPosts == writes)
        #expect(await fixture.wire.posts == 0)
        #expect(await fixture.wire.current == Fixture.original)
        let active = try await writer.pendingFileCopies(in: page, history: history)
        if [.lost, .alteredBytes, .providerNameInterrupted].contains(mode) {
            let record = try #require(active.first)
            #expect(active.count == 1 && record.name == "Draft Copy.md" && record.folderName == "Personal")
            let (reader, reconnectRoot) = try await fixture.connect(allowingSave: false)
            #expect(try await reader.pendingFileCopies(in: reconnectRoot, history: history).map(\.id) == [record.id])
            #expect(!record.canCheck(in: reconnectRoot))
            let checked = try await reader.openFolder(40, in: reconnectRoot)
            let observed = try await reader.checkFileCopy(record, in: checked, history: history) { true }
            switch mode {
            case .providerNameInterrupted:
                #expect(observed == .acknowledgedFile(name: "Draft Copy (1).md", matches: true))
                #expect(await fixture.wire.copyDownloads == 2)
                await fixture.wire.replaceCopyWithIdenticalBytes()
                let replacement = try await reader.checkFileCopy(record, in: checked, history: history) { true }
                #expect(replacement == .acknowledgedFile(name: "Draft Copy (1).md", matches: false))
                #expect(await fixture.wire.copyDownloads == 2)
            case .lost: #expect(observed == .matchingContents)
            case .alteredBytes: #expect(observed == .acknowledgedFile(name: "Draft Copy.md", matches: false))
            default: Issue.record("Expected a retained kDrive copy")
            }
            let (other, otherRoot) = try await fixture.connect(allowingSave: false, token: Fixture.otherToken)
            #expect(try await other.pendingFileCopies(in: otherRoot, history: history).isEmpty)
            await #expect(throws: KDriveRESTFailure.changed) {
                try await other.clearFileCopy(record, in: otherRoot, history: history) { true }
            }
            let requests = await fixture.wire.requests
            try await reader.clearFileCopy(record, in: checked, history: history) { true }
            #expect(await fixture.wire.requests == requests)
            #expect(await fixture.wire.copyPosts == writes)
        } else {
            #expect(active.isEmpty)
        }
    }

    struct Fixture {
        static let original = Data("Before fixture\n".utf8)
        static let otherOriginal = Data("Second file's original fixture\n".utf8)
        static let edited = Data("Edited fixture\n".utf8)
        static let editedAgain = Data("Second checked edit\n".utf8)
        static let earlier = Data("Earlier checked text\n".utf8)
        static let token = "generated-kdrive-save-grant"
        static let otherToken = "generated-kdrive-other-grant"
        static let originalTag = "b0b1B2b3b4b5b6b7"
        static let newTag = "e0e1e2e3e4e5e6e7"
        static let secondTag = "f0f1f2f3f4f5f6f7"
        static let conflictingTag = "a0a1a2a3a4a5a6a7"
        static let newFolder = "Reviewed Folder"
        let root: URL
        let wire: Wire
        let history: KDriveRESTTextSaveHistory

        init(mode: ReplyMode = .verified, invalid: InvalidDraftMetadata? = nil, copyMode: CopyMode? = nil,
             folderMode: FolderMode? = nil, includingSecondFile: Bool = false, restoring: EarlierRestore? = nil) throws {
            let directory = try LocalStorageTestFixtures.directory()
            root = directory
            wire = .init(directory: directory, mode: mode, invalid: invalid, copyMode: copyMode, folderMode: folderMode,
                         includesSecondFile: includingSecondFile, restoring: restoring)
            history = .init(stateDirectory: directory)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
        static func edit() throws -> TextDocumentValue { try .original(edited) }

        static func secondEdit() throws -> TextDocumentValue { try .original(editedAgain) }

        static func intent() -> KDriveRESTTextSaveIntent {
            .init(version: 1, id: UUID(), account: KDriveRESTTextRules.accountBinding(.init(userID: 17, organizationID: 27, driveID: 88)),
                driveID: 88, storedTrail: [
                    .init(.init(id: 1, name: "Root", parentID: nil, visibility: "is_root")),
                    .init(.init(id: 40, name: "Personal", parentID: 1, visibility: "is_private_space")),
                ], file: .init(id: 51, parentID: 40, nameBytes: Data("Note.txt".utf8)),
                originalRevision: .init(etag: originalTag, byteCount: original.count, mimeType: "text/plain"),
                original: original, originalDigest: KDriveRESTTextRules.digest(original),
                submittedSize: edited.count, submittedDigest: KDriveRESTTextRules.digest(edited))
        }

        static func verifiedBackup(for intent: KDriveRESTTextSaveIntent) -> KDriveRESTVerifiedTextBackup {
            .init(version: 1, intent: intent,
                verifiedRevision: .init(etag: newTag, byteCount: edited.count, mimeType: "text/plain"), verifiedAt: Date())
        }

        func connect(allowingSave: Bool = true, allowingCopies: Bool = false, token: String = Self.token) async throws -> (KDriveRESTSession, KDriveRESTPage) {
            let session = KDriveRESTSession(generatedHTTPReply: { [wire] request, limit in
                let (status, bytes) = try await wire.send(request, limit: limit)
                let headers = request.url?.path.hasSuffix("/download") == true ? ["Content-Type": "application/octet-stream"] : [:]
                return (status, bytes, headers)
            })
            let page = try await session.connect(token: token, driveID: 88, permittingOriginalTextSave: allowingSave,
                                                 permittingFileCopies: allowingCopies)
            return (session, page)
        }

        func draft() async throws -> (KDriveRESTSession, KDriveRESTPage, KDriveRESTTextDraft) {
            let (session, root) = try await connect()
            let folder = try await session.openFolder(40, in: root)
            let item = try #require(folder.items.first)
            return (session, folder, try await session.readOriginalTextDraft(item, in: folder))
        }

        func waitForHold() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await wire.holding) {
                guard ContinuousClock.now < deadline else { throw KDriveRESTFailure.unexpectedReply }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    actor Wire {
        let directory: URL
        let mode: ReplyMode
        let invalid: InvalidDraftMetadata?
        let copyMode: CopyMode?
        let folderMode: FolderMode?
        let includesSecondFile: Bool
        let restoring: EarlierRestore?
        private var userID = 17
        private var organizationID = 27
        private var parentID = 40
        private var tag = Fixture.originalTag
        private var projections = 0
        private(set) var current = Fixture.original
        private(set) var requests = 0, downloads = 0, posts = 0
        private(set) var earlierReads = 0
        private var versionListings = 0
        private(set) var holding = false, hadExactBackupAtPost = false
        private(set) var replacedArchive = false, uploadValidators: [String] = []
        private(set) var submittedRecord: KDriveRESTTextSaveReview?
        private(set) var copyPosts = 0, copyDownloads = 0
        private var copyID = 61
        private var copy: (name: String, bytes: Data)?
        private(set) var folderPosts = 0
        private var madeFolder = false

        init(directory: URL, mode: ReplyMode, invalid: InvalidDraftMetadata?, copyMode: CopyMode?, folderMode: FolderMode?,
             includesSecondFile: Bool, restoring: EarlierRestore?) {
            self.directory = directory
            self.mode = mode
            self.invalid = invalid
            self.copyMode = copyMode
            self.folderMode = folderMode
            self.includesSecondFile = includesSecondFile
            self.restoring = restoring
        }

        func change(_ stale: StaleSource) {
            switch stale {
            case .user: userID = 18
            case .organization: organizationID = 28
            case .sameBytesDifferentTag: tag = Fixture.newTag
            case .movedParent: parentID = 41
            }
        }

        func replaceCopyWithIdenticalBytes() { copyID = 64 }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            let address = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
            #expect(address.scheme == "https" && address.host == "api.infomaniak.com")
            #expect(auth == "Bearer " + Fixture.token || auth == "Bearer " + Fixture.otherToken)
            #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-cache")
            requests += 1
            if request.httpMethod == "POST" {
                if let folderMode { return try createFolder(request, address: address, mode: folderMode) }
                if let copyMode { return try uploadCopy(request, address: address, mode: copyMode) }
                return try await upload(request, address: address, limit: limit)
            }
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            #expect(request.value(forHTTPHeaderField: "If-Match") == nil)
            switch address.path {
            case "/2/profile":
                return packet(#"{"id":\#(auth == "Bearer " + Fixture.otherToken ? 91 : userID)}"#)
            case "/2/drive/88":
                return packet(#"{"id":88,"name":"Generated Drive","account_id":\#(organizationID),"in_maintenance":false,"is_locked":false}"#)
            case "/3/drive/88/files/1":
                #expect(address.queryItems == [.init(name: "with", value: "capabilities")])
                return packet(#"{"id":1,"drive_id":88,"parent_id":0,"name":"Root","type":"dir","status":null,"visibility":"is_root","capabilities":{"can_read":true}}"#)
            case "/3/drive/88/files/40":
                #expect(address.queryItems == [.init(name: "with", value: "capabilities")])
                if let folderMode {
                    let canCreate = try folderMode != .revoked || copyRecords().isEmpty
                    return packet(#"{"id":40,"drive_id":88,"parent_id":1,"name":"Personal","type":"dir","status":"ok","visibility":"is_private_space","capabilities":{"can_read":true,"can_create_directory":\#(canCreate),"can_create_file":false,"can_upload":false}}"#)
                }
                if copyMode != nil {
                    let canCreate = try copyMode != .latePermission || copyRecords().isEmpty
                    return packet(#"{"id":40,"drive_id":88,"parent_id":1,"name":"Personal","type":"dir","status":null,"visibility":"is_private_space","capabilities":{"can_read":true,"can_create_file":\#(canCreate),"can_upload":true}}"#)
                }
                return packet(Self.folder)
            case "/3/drive/88/files/1/files":
                #expect(address.queryItems == [.init(name: "limit", value: "64")])
                return children(Self.folder)
            case "/3/drive/88/files/40/files":
                let paged = mode == .paged && address.queryItems == [.init(name: "limit", value: "64")]
                #expect(address.queryItems == [.init(name: "limit", value: "64")]
                    || (mode == .paged && address.queryItems == [.init(name: "limit", value: "64"), .init(name: "cursor", value: "next")]))
                let original = #"{"id":51,"drive_id":88,"parent_id":40,"name":"Note.txt","type":"file","status":null,"visibility":"is_in_private_space","size":\#(current.count)}"#
                if madeFolder { return children(original + "," + newFolder(id: listedFolderID)) }
                if folderMode == .occupied {
                    let occupied = Fixture.newFolder.uppercased()
                    return children(original + "," + #"{"id":60,"drive_id":88,"parent_id":40,"name":"\#(occupied)","type":"file","status":"ok","visibility":"is_in_private_space","size":4}"#)
                }
                if let copy { return children(original + "," + copiedFile(copy)) }
                if copyMode == .occupied {
                    let folder = #"{"id":60,"drive_id":88,"parent_id":40,"name":"DRAFT COPY.MD","type":"dir","status":"locked","visibility":"is_in_private_space"}"#
                    return children(original + "," + folder)
                }
                return children(includesSecondFile ? original + "," + Self.otherFile : original, paged: paged)
            case "/3/drive/88/files/\(copyID)":
                guard let copy else { throw KDriveRESTFailure.unexpectedReply }
                return packet(copiedFile(copy))
            case "/3/drive/88/files/62", "/3/drive/88/files/63":
                #expect(address.queryItems == [.init(name: "with", value: "capabilities")])
                guard madeFolder, address.path.hasSuffix("/\(listedFolderID)") else { throw KDriveRESTFailure.unexpectedReply }
                return packet(newFolder(id: listedFolderID))
            case "/2/drive/88/files/\(copyID)/download":
                guard let copy, copy.bytes.count == limit, address.queryItems == nil else { throw KDriveRESTFailure.unexpectedReply }
                copyDownloads += 1
                if copyMode == .providerNameInterrupted, copyDownloads == 1 { return (503, Data()) }
                return (200, copy.bytes)
            case "/3/drive/88/files/51":
                #expect(address.queryItems == [.init(name: "with", value: "capabilities,etag,lock")])
                projections += 1
                try changeVerifiedRereadIfNeeded()
                if projections == 5 {
                    if mode == .stopBefore { try await hold() }
                    if mode == .lateMove { parentID = 41 }
                }
                return packet(file())
            case "/2/drive/88/files/51/download":
                #expect(address.queryItems == nil && limit == current.count)
                #expect(request.value(forHTTPHeaderField: "Accept") == "application/octet-stream")
                #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                downloads += 1
                return (200, current)
            case "/3/drive/88/files/51/versions" where restoring != nil:
                versionListings += 1
                if restoring == .retired, versionListings >= 4 {
                    return (200, Data(#"{"result":"success","page":1,"pages":1,"total":0,"items_per_page":100,"data":[]}"#.utf8))
                }
                let size = restoring == .unchanged ? Fixture.original.count : Fixture.earlier.count
                return (200, Data(#"{"result":"success","page":1,"pages":1,"total":1,"items_per_page":100,"data":[{"id":7,"keep_forever":true,"size":\#(size),"mime_type":"text/plain","created_at":1700000000}]}"#.utf8))
            case "/2/drive/88/files/51/versions/7/download" where restoring != nil:
                earlierReads += 1
                #expect(address.queryItems == nil && request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                if restoring == .stopped, earlierReads == 2 { try await hold() }
                var bytes = restoring == .unchanged ? Fixture.original : Fixture.earlier
                if restoring == .changedBytes, earlierReads > 1 { bytes[0] = 88 }
                #expect(limit == bytes.count)
                return (200, bytes)
            case "/3/drive/88/files/52" where includesSecondFile:
                #expect(address.queryItems == [.init(name: "with", value: "capabilities,etag,lock")])
                return packet(Self.otherFile)
            case "/2/drive/88/files/52/download" where includesSecondFile:
                #expect(address.queryItems == nil && limit == Fixture.otherOriginal.count)
                #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                return (200, Fixture.otherOriginal)
            default: throw KDriveRESTFailure.unexpectedReply
            }
        }

        private func copyRecords() throws -> [URL] {
            let custody = directory.appendingPathComponent("kdrive-file-copies", isDirectory: true)
            guard FileManager.default.fileExists(atPath: custody.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(at: custody, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
        }

        private func copiedFile(_ item: (name: String, bytes: Data)) -> String {
            #"{"id":\#(copyID),"drive_id":88,"parent_id":40,"name":"\#(item.name)","type":"file","status":null,"visibility":"is_in_private_space","size":\#(item.bytes.count),"mime_type":"text/markdown","etag":"abcdef1234567890","capabilities":{"can_read":true}}"#
        }

        private var listedFolderID: Int { folderMode == .differentID ? 63 : 62 }

        private func newFolder(id: Int) -> String {
            #"{"id":\#(id),"drive_id":88,"parent_id":40,"name":"\#(Fixture.newFolder)","type":"dir","status":"ok","visibility":"is_in_private_space","capabilities":{"can_read":true}}"#
        }

        private func createFolder(_ request: URLRequest, address: URLComponents, mode: FolderMode) throws -> (Int, Data) {
            folderPosts += 1
            let record = try #require(try copyRecords().first)
            let intent = try JSONDecoder().decode(KDriveRESTFileCopyIntent.self, from: Data(contentsOf: record))
            let body = try #require(request.httpBody)
            let payload = try JSONDecoder().decode([String: String].self, from: body)
            #expect(!madeFolder && intent.createsFolder && intent.name == Fixture.newFolder)
            #expect(address.path == "/3/drive/88/files/40/directory" && address.query == nil && payload == ["name": Fixture.newFolder])
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            madeFolder = true
            if mode == .lost { throw KDriveRESTFailure.unavailable }
            return packet(newFolder(id: 62))
        }

        private func uploadCopy(_ request: URLRequest, address: URLComponents, mode: CopyMode) throws -> (Int, Data) {
            copyPosts += 1
            let record = try #require(try copyRecords().first)
            let intent = try JSONDecoder().decode(KDriveRESTFileCopyIntent.self, from: Data(contentsOf: record))
            let body = try #require(request.httpBody)
            let checksum = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            #expect(address.path == "/3/drive/88/upload" && address.queryItems == [
                .init(name: "directory_id", value: "40"), .init(name: "file_name", value: "Draft Copy.md"),
                .init(name: "conflict", value: "error"), .init(name: "client_token", value: intent.id.uuidString.lowercased()),
                .init(name: "total_size", value: String(body.count)), .init(name: "total_chunk_hash", value: "sha256:" + checksum)
            ])
            #expect(body == Fixture.edited && intent.matches(body) && request.value(forHTTPHeaderField: "If-Match") == nil)
            if mode == .lateConflict { return (409, Data(#"{"result":"error","error":{"code":"file_already_exists_error"}}"#.utf8)) }
            let item = (name: mode == .providerName || mode == .providerNameInterrupted ? "Draft Copy (1).md" : "Draft Copy.md",
                        bytes: mode == .alteredBytes ? Data(repeating: 45, count: body.count) : body)
            copy = item
            if mode == .lost { throw KDriveRESTFailure.unavailable }
            return packet(copiedFile(item))
        }

        private func changeVerifiedRereadIfNeeded() throws {
            guard posts == 1, mode == .changedReread || mode == .replacedArchive else { return }
            let archive = directory.appendingPathComponent(KDriveRESTTextSaveHistory.verifiedNamespace.leaf, isDirectory: true)
            guard FileManager.default.fileExists(atPath: archive.path) else { return }
            if mode == .changedReread { tag = Fixture.conflictingTag; return }
            guard !replacedArchive else { return }
            let names = try FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)
            let receipt = try #require(names.first { $0.pathExtension == "json" })
            let duplicate = directory.appendingPathComponent("generated-verification-replacement")
            try Data(contentsOf: receipt).write(to: duplicate, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: duplicate.path)
            try FileManager.default.moveItem(at: receipt, to: directory.appendingPathComponent("generated-held-verification"))
            try FileManager.default.moveItem(at: duplicate, to: receipt)
            replacedArchive = true
        }

        private func upload(_ request: URLRequest, address: URLComponents, limit: Int) async throws -> (Int, Data) {
            let edited = try #require(request.httpBody)
            let hash = SHA256.hash(data: edited).map { String(format: "%02x", $0) }.joined()
            #expect(address.path == "/3/drive/88/upload" && address.queryItems == [
                .init(name: "file_id", value: "51"), .init(name: "total_size", value: String(edited.count)),
                .init(name: "total_chunk_hash", value: "sha256:" + hash)
            ])
            let expected = restoring != nil ? Fixture.earlier : posts == 0 ? Fixture.edited : Fixture.editedAgain
            #expect(edited == expected && limit == 64 << 10)
            let suppliedValidator = try #require(request.value(forHTTPHeaderField: "If-Match"))
            #expect(suppliedValidator == tag)
            uploadValidators.append(suppliedValidator)
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
            let custody = directory.appendingPathComponent("kdrive-original-text-saves", isDirectory: true)
            let records = try FileManager.default.contentsOfDirectory(at: custody, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasSuffix(".json") }
            #expect(records.count == 1)
            let record = try #require(records.first)
            let sealed = try JSONDecoder().decode(KDriveRESTTextSaveIntent.self, from: Data(contentsOf: record))
            submittedRecord = .init(intent: sealed)
            hadExactBackupAtPost = sealed.original == current && sealed.originalRevision.etag == tag
                && sealed.file.id == 51 && sealed.file.parentID == 40 && sealed.driveID == 88
                && sealed.account == KDriveRESTTextRules.accountBinding(.init(userID: 17, organizationID: 27, driveID: 88))
                && sealed.submittedDigest == Data(SHA256.hash(data: edited))
            posts += 1
            if mode == .precondition {
                return (412, Data(#"{"result":"error","error":{"code":"file_concurrent_modification_error"}}"#.utf8))
            }
            if mode == .unrecognizedPrecondition { return (412, Data(#"{"result":"error","error":{"code":"unrelated"}}"#.utf8)) }
            current = edited
            if mode != .sameTag { tag = posts == 1 ? Fixture.newTag : Fixture.secondTag }
            if mode == .lost { throw KDriveRESTFailure.unavailable }
            if mode == .stopAfter { try await hold() }
            if mode == .wrongReadback { current[0] = 88 }
            return packet(file(id: mode == .wrongAcknowledgement ? 52 : 51))
        }

        private static let folder = #"{"id":40,"drive_id":88,"parent_id":1,"name":"Personal","type":"dir","status":null,"visibility":"is_private_space","capabilities":{"can_read":true}}"#
        private static let otherFile = #"{"id":52,"drive_id":88,"parent_id":40,"name":"Other.txt","type":"file","status":null,"visibility":"is_in_private_space","size":\#(Fixture.otherOriginal.count),"mime_type":"text/plain","etag":"d0d1d2d3d4d5d6d7","capabilities":{"can_read":true,"can_write":true}}"#

        private func packet(_ data: String) -> (Int, Data) {
            (200, Data(#"{"result":"success","data":\#(data)}"#.utf8))
        }

        private func children(_ row: String, paged: Bool = false) -> (Int, Data) {
            let cursor = paged ? #""next""# : "null"
            return (200, Data(#"{"result":"success","data":[\#(row)],"has_more":\#(paged),"cursor":\#(cursor),"response_at":1795000000}"#.utf8))
        }

        private func file(id: Int = 51) -> String {
            let parent = invalid == .wrongParent ? 41 : parentID
            let visibility = invalid == .sharedFile ? "is_in_shared_space" : "is_in_private_space"
            let status = invalid == .missingStatus ? "" : #","status":null"#
            let lock = invalid == .locked ? #","lock":{"locked_at":1795000000}"# : ""
            let caps = if restoring != nil { #"{"can_read":true,"can_write":true,"can_download":true}"# }
                else if invalid == .missingWrite { #"{"can_read":true}"# }
                else { #"{"can_read":true,"can_write":true}"# }
            let mime = invalid == .wrongMIME ? "text/html" : "text/plain"
            let validator = invalid == .sentinelTag ? "blank" : tag
            let etag = invalid == .missingTag ? "" : #","etag":"\#(validator)""#
            return #"{"id":\#(id),"drive_id":88,"parent_id":\#(parent),"name":"Note.txt","type":"file","visibility":"\#(visibility)","size":\#(current.count),"mime_type":"\#(mime)","capabilities":\#(caps)\#(status)\#(lock)\#(etag)}"#
        }

        private func hold() async throws {
            holding = true
            try await Task.sleep(for: .seconds(10))
        }
    }
}
#endif
