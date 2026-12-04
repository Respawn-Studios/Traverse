#if DEBUG
import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

@Suite struct KoofrRESTFileCopyTests {
    @Test(arguments: [false, true])
    func activityTreatsOnlyAnAbsentPrivateProfileAsEmpty(_ symlink: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let absent = root.appendingPathComponent("Profile", isDirectory: true)
        let wire = Wire()
        let browser = try await Self.open(wire, writing: false)
        let requests = await wire.requests
        let copy = KoofrRESTFileCopyHistory(stateDirectory: absent)
        let original = KoofrRESTOriginalTextHistory(stateDirectory: absent)
        let rename = KoofrRESTFileRenameHistory(stateDirectory: absent)
        #expect(try await browser.owner.pendingFileCopies(in: browser.page, history: copy).isEmpty)
        #expect(try await browser.owner.pendingOriginalTextSaves(in: browser.page, history: original).isEmpty)
        #expect(try await browser.owner.pendingFileRenames(in: browser.page, history: rename).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: absent.path))

        if symlink { try FileManager.default.createSymbolicLink(at: absent, withDestinationURL: root) }
        else { try Data().write(to: absent, options: .withoutOverwriting) }
        await #expect(throws: KoofrRESTFileCopyFailure.activityUnavailable) {
            try await browser.owner.pendingFileCopies(in: browser.page, history: copy)
        }
        await #expect(throws: KoofrRESTOriginalTextFailure.activityUnavailable) {
            try await browser.owner.pendingOriginalTextSaves(in: browser.page, history: original)
        }
        await #expect(throws: KoofrRESTFileRenameFailure.activityUnavailable) {
            try await browser.owner.pendingFileRenames(in: browser.page, history: rename)
        }
        #expect(await wire.requests == requests)
        #expect(await wire.mutationAttempts == 0)
    }

    enum UploadGroup: CaseIterable, Sendable { case complete, occupied, secondLost, retiredSelection, focusMovesDuringReply }

    @Test(arguments: UploadGroup.allCases) @MainActor
    func groupedUploadsAccountForEachSeparateVerifiedFile(_ mode: UploadGroup) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        let input = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile); try? FileManager.default.removeItem(at: input) }
        let names = ["A.txt", "B.txt", "C.txt"]
        let data: [Data] = [Data([0, 127, 255]), Data([2]), Data([3])]
        let expected = Dictionary(uniqueKeysWithValues: zip(names, data))
        let targets = names.map { input.appendingPathComponent($0) }
        var sources: [KoofrRESTUploadSelection] = []
        for (file, bytes) in zip(targets, data) {
            try bytes.write(to: file, options: .withoutOverwriting)
            sources.append(try await KoofrRESTUploadSelection.observe(file, excluding: [], retaining: "generated group"))
        }
        let wire = Wire(group: mode, groupExpected: expected)
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let writer = try await Self.open(wire, writing: true)
        var current = true
        var progress: [Int] = []
        if mode == .focusMovesDuringReply { await wire.beforeUploadReply { current = false } }
        if mode == .occupied {
            await #expect(throws: KoofrRESTFileCopyFailure.nameInUse) {
                try await writer.owner.uploadFileCopies(sources, in: writer.page, excluding: [],
                    history: history, reporting: { _, _ in }, confirming: { true })
            }
            #expect(await wire.groupPosts.isEmpty)
        } else {
            let report = try await writer.owner.uploadFileCopies(sources, in: writer.page, excluding: [],
                history: history, reporting: { complete, total in
                    #expect(total == names.count)
                    progress.append(complete)
                    if mode == .retiredSelection, complete == 1 { current = false }
                }, confirming: { current })
            let sent = await wire.groupPosts
            switch mode {
            case .complete:
                #expect(report.verified == 3 && report.stop == nil && sent == names && progress == [0, 1, 2])
            case .secondLost:
                guard case .unconfirmed("B.txt") = report.stop else { Issue.record("Missing the unconfirmed second upload"); return }
                #expect(report.verified == 1 && sent == Array(names.prefix(2)) && progress == [0, 1])
            case .retiredSelection, .focusMovesDuringReply:
                guard case .refused("B.txt", _) = report.stop else { Issue.record("A retired selection must stop the group"); return }
                #expect(report.verified == 1 && sent == ["A.txt"] && progress == [0, 1])
                #expect(await wire.readbacks == 1)
            case .occupied: break
            }
        }
        let restored = try targets.map { try Data(contentsOf: $0) }
        #expect(restored == data)
        await writer.owner.disconnect()
        let cold = try await Self.open(wire, writing: false)
        let records = try await cold.owner.pendingFileCopies(in: cold.page, history: history)
        if mode == .secondLost {
            let checked = try #require(records.first)
            #expect(records.map(\.name) == ["B.txt"])
            #expect(try await cold.owner.checkFileCopy(checked, in: cold.page, history: history) { true } == .matches)
            #expect(await wire.groupPosts == Array(names.prefix(2)))
        } else { #expect(records.isEmpty) }
    }

    enum ReplyBoundary: CaseIterable, Sendable { case focusMoves, stopOnSuccess, stopOnConflict }

    @Test(arguments: ReplyBoundary.allCases, [false, true]) @MainActor
    func localUploadSettlesOnlyTheReturnedRequest(_ boundary: ReplyBoundary, nested: Bool) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let bytes = Data([6, 0, 37])
        let input = profile.appendingPathComponent("Local.bin")
        try bytes.write(to: input, options: .withoutOverwriting)
        let selected = try await KoofrRESTUploadSelection.observe(input, excluding: [], retaining: true)
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let wire = Wire(sending: bytes, failure: !nested && boundary == .stopOnConflict ? .occupied : nil,
            nestedCreation: nested ? (boundary == .stopOnConflict ? .occupied : .verified) : nil)
        let writer = try await Self.open(wire, writing: true, copiesInFolders: nested)
        let target = if nested {
            try await writer.owner.openFolder(try #require(writer.page.items.first?.id), in: writer.page)
        } else { writer.page }
        var current = true
        await wire.beforeUploadReply {
            if boundary == .focusMoves { current = false }
            else { withUnsafeCurrentTask { $0?.cancel() } }
        }
        let outcome = try await writer.owner.uploadFileCopy(selected, named: Wire.filename, in: target, excluding: [], history: history) { current }
        let (posts, reads) = await (wire.posts, wire.readbacks)
        #expect(posts == 1 && reads == (boundary == .focusMoves ? 1 : 0))
        #expect(try Data(contentsOf: input) == bytes)
        switch boundary {
        case .focusMoves: #expect(outcome == .verified(localRecordRetained: false))
        case .stopOnSuccess: #expect(outcome == .needsReview)
        case .stopOnConflict:
            #expect(outcome == .nameInUse(localRecordRetained: false))
            #expect(await wire.stored == Wire.occupant)
        }

        await writer.owner.disconnect()
        let cold = try await Self.open(wire, writing: false)
        let records = try await cold.owner.pendingFileCopies(in: cold.page, history: history)
        if boundary == .stopOnSuccess {
            let review = try #require(records.first)
            #expect(records.count == 1 && review.name == Wire.filename)
            #expect(try await cold.owner.checkFileCopy(review, in: cold.page, history: history) { true } == .matches)
        } else { #expect(records.isEmpty) }
        #expect(await wire.posts == 1)
    }

    enum Duplicate: CaseIterable, Sendable { case verified, changed, occupied, cancelled, lost }

    enum LargerUpload: CaseIterable, Sendable { case root, nested, lostReply, changedBody }

    @Test(arguments: LargerUpload.allCases) @MainActor
    func readsBackLargerSingleUploadsAndRetainsOnlyUnverifiedRecords(_ mode: LargerUpload) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let bytes = Data(repeating: 0xc7, count: (5 << 20) + 17)
        let file = profile.appendingPathComponent("Local.bin")
        try bytes.write(to: file, options: .withoutOverwriting)
        await #expect(throws: KoofrRESTFileCopyFailure.localFileTooLarge) {
            try await KoofrRESTUploadSelection.observe(file, excluding: [], retaining: true)
        }
        let selected = try await KoofrRESTUploadSelection.observe(file, excluding: [], retaining: true, allowingLargerSingleFile: true)
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let nested = mode == .nested
        let wire = Wire(sending: bytes, failure: mode == .lostReply ? .lost : nil, nestedCreation: nested ? .verified : nil)
        if mode == .changedBody { await wire.corruptUploadReadback() }
        let writer = try await Self.open(wire, writing: true, copiesInFolders: nested)
        let target = if nested {
            try await writer.owner.openFolder(try #require(writer.page.items.first?.id), in: writer.page)
        } else { writer.page }
        if mode == .root {
            let smallFile = profile.appendingPathComponent("Small.bin")
            try Data([0]).write(to: smallFile, options: .withoutOverwriting)
            let small = try await KoofrRESTUploadSelection.observe(smallFile, excluding: [], retaining: true)
            await #expect(throws: KoofrRESTFileCopyFailure.invalidName) {
                try await writer.owner.uploadFileCopies([selected, small], in: target, excluding: [],
                    history: history, reporting: { _, _ in }, confirming: { true })
            }

            let tooLarge = profile.appendingPathComponent("Too Large.bin")
            try Data().write(to: tooLarge, options: .withoutOverwriting)
            let output = try FileHandle(forWritingTo: tooLarge)
            try output.truncate(atOffset: UInt64(KoofrRESTUploadSelection.maximumSingleFileBytes) + 1)
            try output.close()
            await #expect(throws: KoofrRESTFileCopyFailure.singleFileTooLarge) {
                try await KoofrRESTUploadSelection.observe(tooLarge, excluding: [], retaining: true, allowingLargerSingleFile: true)
            }
            #expect(await wire.mutationAttempts == 0)
        }
        var progress: [Int] = []
        let published = try await writer.owner.uploadFileCopy(selected, named: Wire.filename, in: target,
            excluding: [], history: history, reportingReadback: { received, total in
                #expect(total == bytes.count)
                progress.append(received)
            }, confirming: { true })

        let canVerify = mode == .root || nested
        #expect(published == (canVerify ? .verified(localRecordRetained: false) : .needsReview))
        #expect(try Data(contentsOf: file) == bytes)
        if canVerify {
            #expect(progress.first == 0 && progress.last == bytes.count && progress.count > 2)
            #expect(zip(progress, progress.dropFirst()).allSatisfy { $0 < $1 })
        } else { #expect(progress == (mode == .changedBody ? [0] : [])) }

        await writer.owner.disconnect()
        let cold = try await Self.open(wire, writing: false)
        let records = try await cold.owner.pendingFileCopies(in: cold.page, history: history)
        if canVerify { #expect(records.isEmpty) }
        else {
            #expect(records.map(\.name) == [Wire.filename])
            let review = try #require(records.first)
            if mode == .lostReply {
                #expect(try await cold.owner.checkFileCopy(review, in: cold.page, history: history) { true } == .matches)
            } else {
                await #expect(throws: KoofrRESTFailure.unexpectedReply) {
                    try await cold.owner.checkFileCopy(review, in: cold.page, history: history) { true }
                }
            }
        }
        let (posts, reads) = await (wire.posts, wire.readbacks)
        #expect(posts == 1 && reads == (mode == .changedBody ? 2 : 1))
    }

    @Test(arguments: Duplicate.allCases)
    func duplicateKeepsTheSourceAndUsesOneVerifiedNewName(_ mode: Duplicate) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let bytes = Data([1, 0, 255, 7])
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let wire = Wire(sending: bytes, failure: mode == .lost ? .lost : nil, original: bytes)
        if mode == .occupied { await wire.installOccupant() }
        if mode == .changed { await wire.changeOriginalBeforeSubmission() }
        let writer = try await Self.open(wire, writing: true)
        let source = try #require(writer.page.items.first { $0.name == Wire.originalName })
        #expect(writer.page.canDuplicateFile(source.id))
        switch mode {
        case .occupied:
            await #expect(throws: KoofrRESTFileCopyFailure.nameInUse) {
                try await writer.owner.duplicateFile(id: source.id, named: Wire.filename, in: writer.page, history: history) { true }
            }
        case .changed, .cancelled:
            await #expect(throws: KoofrRESTFailure.changed) {
                try await writer.owner.duplicateFile(id: source.id, named: Wire.filename, in: writer.page, history: history) {
                    mode != .cancelled
                }
            }
        case .verified, .lost:
            let result = try await writer.owner.duplicateFile(id: source.id, named: Wire.filename, in: writer.page, history: history) { true }
            #expect(result == (mode == .verified ? .verified(localRecordRetained: false) : .needsReview))
            #expect(await wire.stored == bytes)
        }
        let (reads, writes) = await (wire.originalReads, wire.posts)
        switch mode {
        case .occupied, .cancelled: #expect(reads == 0 && writes == 0)
        case .changed: #expect(reads == 1 && writes == 0)
        case .verified, .lost: #expect(reads == 2 && writes == 1)
        }
        if mode != .changed { #expect(await wire.original == bytes) }
        if mode == .occupied { #expect(await wire.stored == Wire.occupant) }
        await writer.owner.disconnect()
        let cold = try await Self.open(wire, writing: false)
        let row = try #require(cold.page.items.first { $0.name == Wire.originalName })
        #expect(!cold.page.canDuplicateFile(row.id))
        let records = try await cold.owner.pendingFileCopies(in: cold.page, history: history)
        if mode == .lost {
            let review = try #require(records.first)
            #expect(try await cold.owner.checkFileCopy(review, in: cold.page, history: history) { true } == .matches)
            let (posts, readbacks) = await (wire.posts, wire.readbacks)
            #expect(posts == 1 && readbacks == 1)
        } else { #expect(records.isEmpty) }
    }

    @Test(arguments: [false, true], [false, true])
    func copiesTheCheckedKoofrFileBetweenSeparateAccounts(_ losesReply: Bool, intoFolder: Bool) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let bytes = Data([0, 127, 255, 7])
        let senderWire = Wire(account: "generated-sender", original: bytes, nestedCreation: .verified)
        let receiverWire = Wire(account: "generated-receiver", sending: bytes, failure: losesReply ? .lost : nil,
            nestedCreation: intoFolder ? .verified : nil)
        let sender = try await Self.open(senderWire, writing: false)
        let receiver = try await Self.open(receiverWire, writing: !intoFolder, copiesInFolders: intoFolder)
        let folder = try #require(sender.page.items.first { $0.isFolder })
        let sourcePage = try await sender.owner.openFolder(folder.id, in: sender.page)
        let item = try #require(sourcePage.items.first { $0.name == Wire.originalName })
        let destination: KoofrRESTFolderPage
        if intoFolder {
            let folder = try #require(receiver.page.items.first { $0.isFolder })
            destination = try await receiver.owner.openFolder(folder.id, in: receiver.page)
        } else { destination = receiver.page }
        #expect(sourcePage.accountDisplayName != destination.accountDisplayName)
        #expect(sourcePage.folderNames == [Wire.folderName] && !sourcePage.canOfferFileCopies)

        let outcome = try await sender.owner.copyFile(id: item.id, in: sourcePage, named: Wire.filename,
            to: receiver.owner, destination: destination, history: history) { true }
        #expect(outcome == (losesReply ? .needsReview : .verified(localRecordRetained: false)))
        let (senderReads, nestedReads, senderWrites) = await (senderWire.originalReads, senderWire.nestedOriginalReads, senderWire.mutationAttempts)
        #expect(senderReads == 2 && nestedReads == 2 && senderWrites == 0)
        #expect(await senderWire.original == bytes)
        #expect(await receiverWire.stored == bytes)
        #expect(await receiverWire.posts == 1)
        #expect(await receiverWire.readbacks == (losesReply ? 0 : 1))

        if losesReply {
            await receiver.owner.disconnect()
            let cold = try await Self.open(receiverWire, writing: false)
            let pending = try await cold.owner.pendingFileCopies(in: cold.page, history: history)
            #expect(pending.map(\.name) == [Wire.filename])
            let review = try #require(pending.first)
            #expect(review.intent.version == (intoFolder ? 3 : 1))
            let senderRoot = try await sender.owner.openParent(in: sourcePage)
            #expect(try await sender.owner.pendingFileCopies(in: senderRoot, history: history).isEmpty)
            await #expect(throws: KoofrRESTFailure.changed) {
                try await sender.owner.checkFileCopy(review, in: senderRoot, history: history) { true }
            }
            #expect(try await cold.owner.checkFileCopy(review, in: cold.page, history: history) { true } == .matches)
        } else {
            #expect(try await receiver.owner.pendingFileCopies(in: destination, history: history).isEmpty)
        }
        #expect(await receiverWire.readbacks == 1)
        #expect(await receiverWire.mutationAttempts == 1)
    }

    enum PaneCopyRefusal: CaseIterable, Sendable {
        case cancelled, occupied, staleSenderPage, staleReceiverPage, changedSource, sameSession, noWriteConsent, nestedReceiver
    }

    @Test(arguments: PaneCopyRefusal.allCases)
    func refusesUnconfirmedOrChangedKoofrPaneCopiesBeforePublication(_ refusal: PaneCopyRefusal) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let bytes = Data([0, 127, 255, 7])
        let replacement = Data([0, 127, 255, 8])
        let senderWire = Wire(account: "generated-sender", original: bytes)
        let receiverWire = Wire(account: "generated-receiver", sending: bytes,
            nestedCreation: refusal == .nestedReceiver ? .verified : nil)
        let sender = try await Self.open(senderWire, writing: refusal == .sameSession)
        let receiver = try await Self.open(receiverWire, writing: refusal != .noWriteConsent, filesInFolders: refusal == .nestedReceiver)
        let item = try #require(sender.page.items.first { $0.name == Wire.originalName })

        let destination: KoofrRESTFolderPage
        if refusal == .nestedReceiver {
            let folder = try #require(receiver.page.items.first { $0.isFolder })
            destination = try await receiver.owner.openFolder(folder.id, in: receiver.page)
            #expect(destination.canOfferNewFile && !destination.canOfferFileCopies)
        } else {
            destination = refusal == .sameSession ? sender.page : receiver.page
        }
        let target = refusal == .sameSession ? sender.owner : receiver.owner
        if refusal == .occupied { await receiverWire.installOccupant() }
        if refusal == .staleSenderPage { _ = try await sender.owner.refresh(sender.page) }
        if refusal == .staleReceiverPage { _ = try await receiver.owner.refresh(receiver.page) }
        if refusal == .changedSource { await senderWire.changeOriginalAfterReadback(to: replacement) }
        let (senderBefore, receiverBefore) = await (senderWire.requests, receiverWire.requests)

        func copy() async throws -> KoofrRESTFileCopyOutcome {
            try await sender.owner.copyFile(id: item.id, in: sender.page, named: Wire.filename,
                to: target, destination: destination, history: history) { refusal != .cancelled }
        }
        switch refusal {
        case .sameSession, .noWriteConsent, .nestedReceiver:
            await #expect(throws: KoofrRESTFileCopyFailure.unavailable) { try await copy() }
        case .occupied:
            await #expect(throws: KoofrRESTFileCopyFailure.nameInUse) { try await copy() }
        case .cancelled, .staleSenderPage, .staleReceiverPage, .changedSource:
            await #expect(throws: KoofrRESTFailure.changed) { try await copy() }
        }
        let (senderWrites, receiverWrites) = await (senderWire.mutationAttempts, receiverWire.mutationAttempts)
        #expect(senderWrites == 0 && receiverWrites == 0)
        #expect(await senderWire.originalReads == (refusal == .changedSource ? 1 : 0))
        #expect(await senderWire.original == (refusal == .changedSource ? replacement : bytes))
        #expect(await receiverWire.stored == (refusal == .occupied ? Wire.occupant : nil))
        if refusal == .changedSource {
            #expect(try await receiver.owner.pendingFileCopies(in: receiver.page, history: history).isEmpty)
        }
        if refusal == .cancelled || refusal == .staleSenderPage || refusal == .staleReceiverPage || refusal == .sameSession {
            #expect(await senderWire.requests == senderBefore)
            #expect(await receiverWire.requests == receiverBefore)
        }
    }

    @Test func createsAnEmptyFileAtTheRootAndReadsItBack() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let wire = Wire()
        let session = try await Self.open(wire, writing: true)
        #expect(session.page.canOfferFileCopies)
        let outcome = try await session.owner.createEmptyFile(named: Wire.filename, in: session.page, history: history) { true }
        #expect(outcome == .verified(localRecordRetained: false))
        #expect(await wire.posts == 1)
        #expect(await wire.readbacks == 1)
        #expect(try await session.owner.pendingFileCopies(in: session.page, history: history).isEmpty)

        let reopened = try await session.owner.refresh(session.page)
        #expect(reopened.items.contains(where: { $0.name.utf8.elementsEqual(Wire.filename.utf8) && $0.byteCount == 0 }))
        await #expect(throws: KoofrRESTFileCopyFailure.nameInUse) {
            try await session.owner.createEmptyFile(named: Wire.filename.uppercased(), in: reopened, history: history) { true }
        }
        #expect(await wire.posts == 1)
    }

    @Test(arguments: [false, true])
    func requiresManualConsentAndPositiveWritePermission(grantsWrite: Bool) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let wire = Wire(hasWrite: grantsWrite)
        let session = try await Self.open(wire, writing: !grantsWrite)
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        #expect(!session.page.canOfferFileCopies)
        await #expect(throws: KoofrRESTFileCopyFailure.unavailable) {
            try await session.owner.createEmptyFile(named: Wire.filename, in: session.page, history: history) { true }
        }
        #expect(await wire.posts == 0)
    }

    enum FolderCreation: CaseIterable, Sendable { case verified, occupied, lost, populatedAfterCreate }

    @Test(arguments: FolderCreation.allCases)
    func createsAFreshRootFolderWithIndependentReadbackAndColdReview(_ mode: FolderCreation) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let wire = Wire(folderCreation: mode)
        let fileOnly = try await Self.open(wire, writing: true)
        #expect(fileOnly.page.canOfferFileCopies && !fileOnly.page.canOfferFolderCreation)
        await #expect(throws: KoofrRESTFileCopyFailure.unavailable) {
            try await fileOnly.owner.createFolder(named: Wire.folderName, in: fileOnly.page, history: history) { true }
        }
        let writer = try await Self.open(wire, writing: false, folders: true)
        #expect(writer.page.canOfferFolderCreation && !writer.page.canOfferFileCopies)
        await #expect(throws: KoofrRESTFailure.changed) {
            try await writer.owner.createFolder(named: Wire.folderName, in: writer.page, history: history) { false }
        }
        #expect(await wire.folderPosts == 0)
        let result = try await writer.owner.createFolder(named: Wire.folderName, in: writer.page, history: history) { true }
        let expected: KoofrRESTFileCopyOutcome = switch mode {
        case .verified: .verified(localRecordRetained: false)
        case .occupied: .nameInUse(localRecordRetained: false)
        case .lost, .populatedAfterCreate: .needsReview
        }
        #expect(result == expected)
        let counts = await (wire.folderPosts, wire.posts)
        #expect(counts == (1, 0))
        await writer.owner.disconnect()
        let cold = try await Self.open(wire, writing: false)
        let pending = try await cold.owner.pendingFileCopies(in: cold.page, history: history)
        if mode == .lost || mode == .populatedAfterCreate {
            let record = try #require(pending.first)
            #expect(record.name == Wire.folderName && record.createsFolder && !cold.page.canOfferFolderCreation)
            #expect(try await cold.owner.checkFileCopy(record, in: cold.page, history: history) { true } == .folderVisible)
            #expect(try await cold.owner.pendingFileCopies(in: cold.page, history: history).map(\.id) == [record.id])
        } else {
            #expect(pending.isEmpty)
        }
        #expect(await wire.folderPosts == 1)
    }

    enum NestedCreation: CaseIterable, Sendable { case verified, occupied, lost, changedFolder, missingPath }

    @Test(arguments: NestedCreation.allCases)
    func createsAnEmptyFileAtTheReviewedFolderPath(_ mode: NestedCreation) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let wire = Wire(nestedCreation: mode)
        let writer = try await Self.open(wire, writing: false, filesInFolders: true)
        let listed = try #require(writer.page.items.first)
        let child = try await writer.owner.openFolder(listed.id, in: writer.page)
        #expect(!writer.page.canOfferNewFile && !child.canOfferFileCopies && !child.canOfferFolderCreation)
        #expect(child.canOfferNewFile == (mode != .missingPath))
        if mode == .missingPath {
            await #expect(throws: KoofrRESTFileCopyFailure.unavailable) {
                try await writer.owner.createEmptyFile(named: Wire.filename, in: child, history: history) { true }
            }
        } else if mode == .changedFolder {
            await #expect(throws: KoofrRESTFailure.changed) {
                try await writer.owner.createEmptyFile(named: Wire.filename, in: child, history: history) { true }
            }
        } else {
            let result = try await writer.owner.createEmptyFile(named: Wire.filename, in: child, history: history) { true }
            #expect(result == (mode == .verified ? .verified(localRecordRetained: false)
                : (mode == .occupied ? .nameInUse(localRecordRetained: false) : .needsReview)))
        }
        let expectedPosts = mode == .changedFolder || mode == .missingPath ? 0 : 1
        #expect(await wire.posts == expectedPosts)
        #expect(await wire.readbacks == (mode == .verified ? 1 : 0))
        let folderRecords = try await writer.owner.pendingFileCopies(in: child, history: history)
        #expect(folderRecords.count == (mode == .lost ? 1 : 0))
        let reader = try await Self.open(wire, writing: false)
        let rootRecords = try await reader.owner.pendingFileCopies(in: reader.page, history: history)
        #expect(rootRecords.map(\.id) == folderRecords.map(\.id))
        if mode == .lost {
            let review = try #require(rootRecords.first)
            #expect(review.displayName == "/\(Wire.folderName)/\(Wire.filename)")
            #expect(try await reader.owner.checkFileCopy(review, in: reader.page, history: history) { true } == .matches)
            #expect(await wire.readbacks == 1 && expectedPosts == 1)
            try await reader.owner.clearFileCopyRecord(review, in: reader.page, history: history) { true }
            #expect(try await reader.owner.pendingFileCopies(in: reader.page, history: history).isEmpty)
        }
        #expect(await wire.posts == expectedPosts)
    }

    @Test func aRootWriteGrantDoesNotPermitNewFilesInsideFolders() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let wire = Wire(nestedCreation: .verified)
        let owner = try await Self.open(wire, writing: true)
        let listed = try #require(owner.page.items.first)
        let child = try await owner.owner.openFolder(listed.id, in: owner.page)
        #expect(owner.page.canOfferNewFile && !child.canOfferNewFile)
        await #expect(throws: KoofrRESTFileCopyFailure.unavailable) {
            try await owner.owner.createEmptyFile(named: Wire.filename, in: child, history: .init(stateDirectory: profile)) { true }
        }
        #expect(await wire.posts == 0)
    }

    @Test(arguments: NestedCreation.allCases)
    func uploadsOneNewKoofrFileInsideTheCheckedFolder(_ mode: NestedCreation) async throws {
        let profile = try LocalStorageTestFixtures.directory(), input = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile); try? FileManager.default.removeItem(at: input) }
        let bytes = Data([42, 0, 17, 255])
        let file = input.appendingPathComponent("Generated.bin")
        try bytes.write(to: file, options: .withoutOverwriting)
        let source = try await KoofrRESTUploadSelection.observe(file, excluding: [], retaining: "generated lifetime")
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let wire = Wire(sending: bytes, nestedCreation: mode)
        let writer = try await Self.open(wire, writing: false, copiesInFolders: true)
        let folder = try #require(writer.page.items.first)
        let child = try await writer.owner.openFolder(folder.id, in: writer.page)
        #expect(writer.page.maximumUploadFiles == 0 && !child.canOfferFolderCreation)
        #expect(child.maximumUploadFiles == (mode == .missingPath ? 0 : 1))
        await #expect(throws: KoofrRESTFileCopyFailure.unavailable) {
            try await writer.owner.uploadFileCopies([source, source], in: child, excluding: [], history: history,
                reporting: { _, _ in }, confirming: { true })
        }
        func upload() async throws -> KoofrRESTFileCopyOutcome {
            try await writer.owner.uploadFileCopy(source, named: Wire.filename, in: child, excluding: [], history: history) { true }
        }
        switch mode {
        case .missingPath:
            await #expect(throws: KoofrRESTFileCopyFailure.unavailable) { try await upload() }
        case .changedFolder:
            await #expect(throws: KoofrRESTFailure.changed) { try await upload() }
        case .occupied:
            #expect(try await upload() == .nameInUse(localRecordRetained: false))
            #expect(await wire.stored == Wire.occupant)
        case .verified:
            #expect(try await upload() == .verified(localRecordRetained: false))
            #expect(await wire.stored == bytes)
        case .lost:
            #expect(try await upload() == .needsReview)
            #expect(await wire.stored == bytes)
        }
        let childPending = try await writer.owner.pendingFileCopies(in: child, history: history)
        #expect(childPending.count == (mode == .lost ? 1 : 0))
        if mode == .lost {
            await writer.owner.disconnect()
            let reader = try await Self.open(wire, writing: false)
            let rootPending = try await reader.owner.pendingFileCopies(in: reader.page, history: history)
            let review = try #require(rootPending.first)
            #expect(rootPending.map(\.id) == childPending.map(\.id) && review.intent.version == 3)
            #expect(review.displayName == "/\(Wire.folderName)/\(Wire.filename)")
            #expect(try await reader.owner.checkFileCopy(review, in: reader.page, history: history) { true } == .matches)
        }
        #expect(await wire.posts == ([.missingPath, .changedFolder].contains(mode) ? 0 : 1))
        #expect(await wire.readbacks == ([.verified, .lost].contains(mode) ? 1 : 0))
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test func permitsReadOnlyColdReviewAfterAnAmbiguousUploadAndDoesNotReplay() async throws {
        let profile = try LocalStorageTestFixtures.directory(), input = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile); try? FileManager.default.removeItem(at: input) }
        let bytes = Data("Koofr generated source.\n".utf8)
        let file = input.appendingPathComponent("Generated.txt")
        try bytes.write(to: file, options: .withoutOverwriting)
        let source = try await KoofrRESTUploadSelection.observe(file, excluding: [], retaining: "generated lifetime")
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let wire = Wire(sending: bytes, failure: .lost)
        let writer = try await Self.open(wire, writing: true)
        let outcome = try await writer.owner.uploadFileCopy(source, named: Wire.filename, in: writer.page,
            excluding: [], history: history) { true }
        #expect(outcome == .needsReview && (try? Data(contentsOf: file)) == bytes)
        #expect(await wire.posts == 1)
        await writer.owner.disconnect()

        let cold = try await Self.open(wire, writing: false)
        let pending = try await cold.owner.pendingFileCopies(in: cold.page, history: history)
        let review = try #require(pending.first)
        #expect(pending.count == 1 && review.name == Wire.filename && !cold.page.canOfferFileCopies)
        #expect(try await cold.owner.checkFileCopy(review, in: cold.page, history: history) { true } == .matches)
        let foreignWire = Wire(account: "generated-second-user")
        let foreign = try await Self.open(foreignWire, writing: false)
        #expect(try await foreign.owner.pendingFileCopies(in: foreign.page, history: history).isEmpty)
        await #expect(throws: KoofrRESTFailure.changed) {
            try await foreign.owner.checkFileCopy(review, in: foreign.page, history: history) { true }
        }
        try await cold.owner.clearFileCopyRecord(review, in: cold.page, history: history) { true }
        #expect(try await cold.owner.pendingFileCopies(in: cold.page, history: history).isEmpty)
        #expect(await wire.posts == 1)
        #expect(await wire.readbacks == 1)
        #expect(await foreignWire.posts == 0)
    }

    @Test(arguments: Wire.Rejection.allCases)
    func distinguishesAnOccupiedNameFromAnUnknownResult(_ fault: Wire.Rejection) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let wire = Wire(failure: fault)
        let session = try await Self.open(wire, writing: true)
        await #expect(throws: KoofrRESTFailure.changed) {
            try await session.owner.createEmptyFile(named: Wire.filename, in: session.page, history: history) { false }
        }
        #expect(await wire.posts == 0)
        if fault == .revoked {
            await wire.revokeWriteAfterFirstVacancyCheck()
            await #expect(throws: KoofrRESTFileCopyFailure.unavailable) {
                try await session.owner.createEmptyFile(named: Wire.filename, in: session.page, history: history) { true }
            }
            #expect(await wire.posts == 0)
            #expect(try await session.owner.pendingFileCopies(in: session.page, history: history).isEmpty)
            return
        }
        let result = try await session.owner.createEmptyFile(named: Wire.filename, in: session.page, history: history) { true }
        #expect(result == (fault == .occupied ? .nameInUse(localRecordRetained: false) : .needsReview))
        #expect(await wire.posts == 1)
        #expect(await wire.readbacks == 0)
        if fault == .occupied { #expect(await wire.stored == Wire.occupant) }
        let pending = try await session.owner.pendingFileCopies(in: session.page, history: history)
        #expect(pending.count == (fault == .occupied ? 0 : 1))
    }

    @Test func publishesCheckedDraftBytesToAnUnusedNameAndKeepsTheOriginal() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let original = Data("Original checked draft.\n".utf8)
        let edited = Data("Edited draft ✓.\n".utf8)
        let wire = Wire(sending: edited, original: original)
        let session = try await Self.open(wire, writing: true)
        let row = try #require(session.page.items.first(where: { $0.name == Wire.originalName }))
        let draft = try await session.owner.readEditorDraft(id: row.id, in: session.page) { true }
        #expect(draft.name == Wire.originalName && draft.contents.encoded == original && session.page.showsOriginal(for: draft))
        let text = try TextDocumentValue.original(edited)
        await #expect(throws: KoofrRESTFileCopyFailure.invalidName) {
            try await session.owner.publishTextCopy(text, named: Wire.originalName.uppercased(), of: draft,
                in: session.page, history: history) { true }
        }
        #expect(await wire.posts == 0)
        let result = try await session.owner.publishTextCopy(text, named: Wire.filename, of: draft,
            in: session.page, history: history) { true }
        #expect(result == .verified(localRecordRetained: false))
        let (posts, readbacks) = await (wire.posts, wire.readbacks)
        let (sourceReads, source, saved) = await (wire.originalReads, wire.original, wire.stored)
        #expect(posts == 1 && readbacks == 1)
        #expect(sourceReads == 2 && source == original && saved == edited)
        let refreshed = try await session.owner.refresh(session.page)
        #expect(refreshed.showsOriginal(for: draft))
        #expect(try await session.owner.checkEditorOriginal(draft, in: refreshed) { true }.encoded == original)
    }

    @Test(arguments: [false, true])
    func savesANestedKoofrCopyOfTheCheckedOriginal(editedDraft: Bool) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let original = Data("Original Koofr file.\n".utf8)
        let output = editedDraft ? Data("Edited Koofr draft.\n".utf8) : original
        let wire = Wire(sending: output, original: original, nestedCreation: .verified)
        let writer = try await Self.open(wire, writing: false, copiesInFolders: true)
        let folder = try #require(writer.page.items.first { $0.isFolder })
        let child = try await writer.owner.openFolder(folder.id, in: writer.page)
        let file = try #require(child.items.first { !$0.isFolder })
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let outcome: KoofrRESTFileCopyOutcome
        if editedDraft {
            let draft = try await writer.owner.readEditorDraft(id: file.id, in: child) { true }
            #expect(draft.contents.encoded == original && !draft.canSaveOriginal)
            outcome = try await writer.owner.publishTextCopy(TextDocumentValue.original(output), named: Wire.filename,
                of: draft, in: child, history: history) { true }
        } else {
            #expect(child.canDuplicateFile(file.id))
            outcome = try await writer.owner.duplicateFile(id: file.id, named: Wire.filename, in: child, history: history) { true }
        }
        #expect(outcome == .verified(localRecordRetained: false))
        let (reads, writes, verifies) = await (wire.nestedOriginalReads, wire.posts, wire.readbacks)
        let (unchanged, copied) = await (wire.original, wire.stored)
        #expect(reads == 2 && writes == 1 && verifies == 1)
        #expect(unchanged == original && copied == output)
        #expect(try await writer.owner.pendingFileCopies(in: child, history: history).isEmpty)
    }

    @Test func refusesChangedDraftSourceBeforeAnyPostAndRequiresWriteConsent() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTFileCopyHistory(stateDirectory: profile)
        let original = Data("Original\n".utf8)
        let wire = Wire(original: original)
        let writer = try await Self.open(wire, writing: true)
        let selected = try #require(writer.page.items.first)
        let draft = try await writer.owner.readEditorDraft(id: selected.id, in: writer.page) { true }
        let reader = try await Self.open(wire, writing: false)
        let foreign = try await Self.open(Wire(account: "another-user", original: original), writing: true)
        let edited = try TextDocumentValue.original(Data())
        #expect(try await reader.owner.checkEditorOriginal(draft, in: reader.page) { true }.encoded == original)
        await #expect(throws: KoofrRESTFileCopyFailure.unavailable) {
            try await reader.owner.publishTextCopy(edited, named: Wire.filename, of: draft, in: reader.page, history: history) { true }
        }
        await #expect(throws: KoofrRESTFailure.changed) {
            try await foreign.owner.publishTextCopy(edited, named: Wire.filename, of: draft, in: foreign.page, history: history) { true }
        }
        await wire.changeOriginal(to: Data("Switched\n".utf8))
        await #expect(throws: KoofrRESTFailure.changed) {
            try await writer.owner.publishTextCopy(edited, named: Wire.filename, of: draft, in: writer.page, history: history) { true }
        }
        #expect(await wire.posts == 0)
        #expect(try await writer.owner.pendingFileCopies(in: writer.page, history: history).isEmpty)
    }

    @Test func keepsNestedDraftAndOriginalComparisonInTheSelectedFolder() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let bytes = Data("Nested original.\n".utf8)
        let wire = Wire(original: bytes, nestedCreation: .verified)
        let connection = try await Self.open(wire, writing: true, filesInFolders: true)
        let listedFolder = connection.page.items.first(where: \.isFolder)
        let folder = try #require(listedFolder)
        let child = try await connection.owner.openFolder(folder.id, in: connection.page)
        let file = try #require(child.items.first)
        #expect(child.canReadEditorDraft(file.id))
        let draft = try await connection.owner.readEditorDraft(id: file.id, in: child) { true }
        #expect(draft.contents.encoded == bytes && child.showsOriginal(for: draft))

        let refreshed = try await connection.owner.refresh(child)
        #expect(try await connection.owner.checkEditorOriginal(draft, in: refreshed) { true }.encoded == bytes)
        await #expect(throws: KoofrRESTFileCopyFailure.unavailable) {
            try await connection.owner.publishTextCopy(draft.contents, named: Wire.filename, of: draft, in: refreshed,
                history: .init(stateDirectory: profile)) { true }
        }
        let root = try await connection.owner.openParent(in: refreshed)
        #expect(root.items.contains { $0.name == file.name } && !root.showsOriginal(for: draft))
        await #expect(throws: KoofrRESTFailure.changed) {
            try await connection.owner.checkEditorOriginal(draft, in: root) { true }
        }
        let revisited = try await connection.owner.reopen([Wire.folderName], from: root)
        await wire.changeOriginal(to: Data("New provider revision.\n".utf8))
        await #expect(throws: KoofrRESTFailure.changed) {
            try await connection.owner.checkEditorOriginal(draft, in: revisited) { true }
        }
        let (reads, nestedReads, writes) = await (wire.originalReads, wire.nestedOriginalReads, wire.posts)
        #expect(reads == 2 && nestedReads == 2 && writes == 0)
    }

    private static func open(_ wire: Wire, writing: Bool, folders: Bool = false, filesInFolders: Bool = false,
                             copiesInFolders: Bool = false) async throws
        -> (owner: KoofrRESTSession, page: KoofrRESTFolderPage) {
        let session = try KoofrRESTSession(email: wire.email, appPassword: wire.password, permittingNewFiles: writing,
            permittingNewFolders: folders, permittingNewFilesInFolders: filesInFolders,
            permittingFileCopiesInFolders: copiesInFolders,
            generatedDownloadRequest: { try await wire.send($0, limit: $1) })
        return (session, try await session.openRoot())
    }

    actor Wire {
        enum Rejection: CaseIterable, Sendable { case occupied, wrongName, revoked, lost }
        static let filename = "New + Résumé.txt"
        static let route = "path=%2FNew%20%2B%20R%C3%A9sum%C3%A9.txt"
        static let occupant = Data("Existing item arrived during commit".utf8)
        static let originalName = "Original.txt"
        static let originalRoute = "path=%2FOriginal.txt"
        static let folderName = "New + Folder"
        static let folderRoute = "path=%2FNew%20%2B%20Folder"
        static let nestedOriginalRoute = folderRoute + "%2FOriginal.txt"
        static let folder = #"{"name":"\#(folderName)","type":"dir","path":"/\#(folderName)","modified":10002}"#
        nonisolated let email: String
        nonisolated let password: String
        let account: String
        private let mountID: String
        private var root: String { "/api/v2/mounts/" + mountID }
        let sending: Data
        let hasWrite: Bool
        let failure: Rejection?
        let folderCreation: FolderCreation?
        let nestedCreation: NestedCreation?
        let group: UploadGroup?
        let groupExpected: [String: Data]
        private var groupFiles: [String: Data]
        private(set) var groupPosts: [String] = []
        private(set) var stored: Data?
        private(set) var original: Data?
        private var writeChecksRemaining: Int?
        private var replacesOriginalBeforeSubmission = false
        private var originalReplacementAfterReadback: Data?
        private var changesUploadReadbackBytes = false
        private(set) var requests = 0
        private(set) var mutationAttempts = 0
        private(set) var posts = 0
        private(set) var readbacks = 0
        private var uploadReply: (@MainActor @Sendable () -> Void)?
        private(set) var originalReads = 0
        private(set) var nestedOriginalReads = 0
        private(set) var folderPosts = 0
        private var folderWasCreated = false
        private var folderInfoReads = 0
        private var uploadParent: String { nestedCreation == nil ? "" : "/" + Self.folderName }
        private var uploadRoute: String { nestedCreation == nil ? Self.route : Self.folderRoute + "%2F" + Self.route.dropFirst(8) }

        init(account: String = "generated-owner", hasWrite: Bool = true, sending: Data = Data(), failure: Rejection? = nil,
            original: Data? = nil, folderCreation: FolderCreation? = nil, nestedCreation: NestedCreation? = nil, group: UploadGroup? = nil,
            groupExpected: [String: Data] = [:]) {
            self.account = account
            email = "\(account)@example.test"
            password = "password-for-\(account)"
            mountID = "primary-for-\(account)"
            self.hasWrite = hasWrite
            self.sending = sending
            self.failure = failure
            self.original = original
            self.folderCreation = folderCreation
            self.nestedCreation = nestedCreation
            self.group = group
            self.groupExpected = groupExpected
            groupFiles = group == .occupied ? ["B.txt": Self.occupant] : [:]
        }

        func revokeWriteAfterFirstVacancyCheck() { writeChecksRemaining = 1 }
        func changeOriginal(to data: Data) { original = data }
        func changeOriginalBeforeSubmission() { replacesOriginalBeforeSubmission = true }
        func changeOriginalAfterReadback(to data: Data) { originalReplacementAfterReadback = data }
        func corruptUploadReadback() { changesUploadReadbackBytes = true }
        func installOccupant() { stored = Self.occupant }
        func beforeUploadReply(_ action: @escaping @MainActor @Sendable () -> Void) { uploadReply = action }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, [String: String], Data) {
            requests += 1
            if request.httpMethod != "GET" { mutationAttempts += 1 }
            let url = try #require(request.url)
            let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            try #require(parts.host == "app.koofr.net" && parts.scheme == "https")
            try #require(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data((email + ":" + password).utf8).base64EncodedString())
            if request.httpMethod == "POST", parts.path == root + "/files/folder" {
                let mode = try #require(folderCreation)
                try #require(parts.percentEncodedQuery == "path=%2F" && folderPosts == 0 && limit == 16 << 10)
                try #require(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
                let body = try #require(request.httpBody)
                try #require(JSONDecoder().decode([String: String].self, from: body) == ["name": Self.folderName])
                folderPosts += 1
                if mode == .occupied { return (409, [:], Data()) }
                folderWasCreated = true
                if mode == .lost { throw KoofrRESTFailure.unavailable }
                return (201, [:], Data())
            }
            if request.httpMethod == "POST" {
                try #require(parts.path == "/content" + root + "/files/put")
                if let group {
                    let name = try #require(groupExpected.keys.first { name in
                        parts.percentEncodedQuery == "path=%2F&filename=" + name + "&info=true&autorename=false"
                    })
                    let bytes = try #require(groupExpected[name])
                    try checkUploadBody(request, expecting: bytes, limit: limit)
                    try #require(groupFiles[name] == nil)
                    groupPosts.append(name)
                    groupFiles[name] = bytes
                    if group == .secondLost, name == "B.txt" { throw KoofrRESTFailure.unavailable }
                    await uploadReply?()
                    return reply(file(named: name, data: bytes))
                }
                let destination = nestedCreation == nil ? "path=%2F" : Self.folderRoute
                let noOverwrite = nestedCreation != nil && !sending.isEmpty ? "&overwrite=false" : ""
                try #require(parts.percentEncodedQuery == destination + "&filename=New%20%2B%20R%C3%A9sum%C3%A9.txt&info=true&autorename=false" + noOverwrite)
                try checkUploadBody(request, expecting: sending, limit: limit)
                try #require(posts == 0)
                posts += 1
                if failure == .occupied || nestedCreation == .occupied {
                    stored = Self.occupant
                    await uploadReply?()
                    return (409, [:], Data())
                }
                stored = sending
                if failure == .lost || nestedCreation == .lost { throw KoofrRESTFailure.unavailable }
                await uploadReply?()
                return reply(file(named: failure == .wrongName ? "Wrong Name.txt" : Self.filename, data: sending, parent: uploadParent))
            }
            try #require(request.httpMethod == "GET" && request.httpBody == nil)
            var canWrite = hasWrite
            if parts.path == root, let remaining = writeChecksRemaining {
                canWrite = remaining > 0
                writeChecksRemaining = max(0, remaining - 1)
            }
            let mount = #"{"id":"\#(mountID)","type":"device","origin":"generated-native","owner":{"id":"\#(account)"},"isPrimary":true,"online":true,"isShared":false,"permissions":{"READ":true,"OWNER":true,"WRITE":\#(canWrite)}}"#
            switch parts.path {
            case "/api/v2/user": return reply(#"{"id":"\#(account)","email":"\#(email)"}"#)
            case "/api/v2/mounts": return reply(#"{"mounts":[\#(mount)]}"#)
            case root: return reply(mount)
            case root + "/files/list":
                if parts.percentEncodedQuery == Self.folderRoute, nestedCreation != nil {
                    let children = [original.map { file(named: Self.originalName, data: $0, parent: uploadParent) },
                                    stored.map { file(named: Self.filename, data: $0, parent: uploadParent) }]
                        .compactMap { $0 }.joined(separator: ",")
                    return reply(#"{"files":[\#(children)]}"#)
                }
                if parts.percentEncodedQuery == Self.folderRoute, folderWasCreated {
                    let children = folderCreation == .populatedAfterCreate
                        ? file(named: "Child", data: Data(), parent: "/" + Self.folderName) : ""
                    return reply(#"{"files":[\#(children)]}"#)
                }
                try #require(parts.percentEncodedQuery == "path=%2F")
                if replacesOriginalBeforeSubmission, originalReads == 1 {
                    original = Data([1, 0, 255, 8])
                    replacesOriginalBeforeSubmission = false
                }
                let files = [original.map { file(named: Self.originalName, data: $0) },
                    nestedCreation == nil ? stored.map { file(named: Self.filename, data: $0) } : nil,
                    folderWasCreated || nestedCreation != nil ? Self.folder : nil].compactMap { $0 }
                    + groupFiles.keys.sorted().compactMap { name in groupFiles[name].map { file(named: name, data: $0) } }
                return reply(#"{"files":[\#(files.joined(separator: ","))]}"#)
            case root + "/files/info":
                if parts.percentEncodedQuery == Self.folderRoute, let nestedCreation {
                    folderInfoReads += 1
                    if nestedCreation == .missingPath && folderInfoReads.isMultiple(of: 2) {
                        return reply(#"{"name":"\#(Self.folderName)","type":"dir","modified":10002}"#)
                    }
                    let modified = (nestedCreation == .changedFolder && folderInfoReads > 4) || stored != nil ? 10003 : 10002
                    return reply(#"{"name":"\#(Self.folderName)","type":"dir","path":"/\#(Self.folderName)","modified":\#(modified)}"#)
                }
                if parts.percentEncodedQuery == Self.folderRoute, folderWasCreated { return reply(Self.folder) }
                if parts.percentEncodedQuery == Self.originalRoute {
                    return try originalInfo()
                }
                if parts.percentEncodedQuery == Self.nestedOriginalRoute, nestedCreation != nil {
                    return try originalInfo(parent: uploadParent)
                }
                if let (name, bytes) = groupFile(at: parts.percentEncodedQuery) { return reply(file(named: name, data: bytes)) }
                let data = try #require(stored)
                try #require(parts.percentEncodedQuery == uploadRoute)
                return reply(file(named: Self.filename, data: data, parent: uploadParent))
            case "/content" + root + "/files/get":
                let isNestedOriginal = parts.percentEncodedQuery == Self.nestedOriginalRoute && nestedCreation != nil
                if parts.percentEncodedQuery == Self.originalRoute || isNestedOriginal {
                    let data = try #require(original)
                    try #require(limit == data.count && request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                    originalReads += 1
                    if isNestedOriginal { nestedOriginalReads += 1 }
                    return (200, ["Content-Length": String(data.count)], data)
                }
                if let (_, bytes) = groupFile(at: parts.percentEncodedQuery) {
                    try #require(limit == bytes.count && request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                    readbacks += 1
                    return (200, ["Content-Length": String(bytes.count)], bytes)
                }
                let data = try #require(stored)
                try #require(parts.percentEncodedQuery == uploadRoute && limit == data.count)
                try #require(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                readbacks += 1
                let body = changesUploadReadbackBytes ? Data(repeating: 0, count: data.count) : data
                return (200, ["Content-Length": String(data.count)], body)
            default: throw KoofrRESTFailure.unexpectedReply
            }
        }

        private func originalInfo(parent: String = "") throws -> (Int, [String: String], Data) {
            let checked = file(named: Self.originalName, data: try #require(original), parent: parent)
            if originalReads == 1, let originalReplacementAfterReadback {
                original = originalReplacementAfterReadback
                self.originalReplacementAfterReadback = nil
            }
            return reply(checked)
        }

        private func groupFile(at query: String?) -> (String, Data)? {
            guard let name = groupFiles.keys.first(where: { query == "path=%2F" + $0 }),
                  let bytes = groupFiles[name] else { return nil }
            return (name, bytes)
        }

        private func checkUploadBody(_ request: URLRequest, expecting bytes: Data, limit: Int) throws {
            let mime = try #require(request.value(forHTTPHeaderField: "Content-Type"))
            let prefix = "multipart/form-data; boundary="
            try #require(mime.hasPrefix(prefix) && limit == 16 << 10)
            let boundary = mime.dropFirst(prefix.count)
            var form = Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"file\"\r\n"
                + "Content-Type: application/octet-stream\r\n\r\n").utf8)
            form.append(bytes)
            form.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
            try #require(request.httpBody == form)
        }

        private func file(named name: String, data: Data, parent: String = "") -> String {
            let md5 = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return #"{"name":"\#(name)","type":"file","path":"\#(parent)/\#(name)","modified":10000,"size":\#(data.count),"hash":"\#(md5)"}"#
        }

        private func reply(_ json: String) -> (Int, [String: String], Data) { (200, [:], Data(json.utf8)) }
    }
}
#endif
