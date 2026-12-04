import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @testable import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct PCloudRESTFileDeliveryTests {
    @Test(arguments: [PCloudRESTRegion.europe, .unitedStates], [false, true])
    func publishesCheckedBytesAndUndoSurvivesReopen(_ region: PCloudRESTRegion, staged: Bool) async throws {
        let body = staged ? Wire.stagedBody : Wire.body
        let fixture = try Fixture(region: region, body: body)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.session.openRoot()
        let progress = DownloadProgress()
        #expect(page.canDownloadLocalFile("f18"))
        #expect(page.canCopyFileToNextcloud("f18") == !staged)
        let plan = try await fixture.prepare(page, progress: {
            #expect($1 == body.count)
            await progress.record($0)
        })
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        let result = await fixture.operations.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(try Data(contentsOf: fixture.output) == body)
        #expect(try fixture.output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        let record = try #require(result.recordID)
        let cold = RecoverableFileOperations(journalDirectory: fixture.journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        #expect(await fixture.wire.contentReads == 1)
        #expect(await fixture.wire.streamRequests == (staged ? 1 : 0))
        #expect(await progress.counts == (staged ? [1 << 20, 2 << 20, 3 << 20, 4 << 20, body.count] : []))
        if staged { try fixture.expectPrivateInfrastructureOnly() }
    }

    @Test(arguments: [false, true])
    func refusesOccupiedDestinationAndCancelledSelectionBeforeCheckingProviderBytes(_ staged: Bool) async throws {
        let fixture = try Fixture(body: staged ? Wire.stagedBody : Wire.body)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.session.openRoot()
        await #expect(throws: PCloudRESTFailure.changed) { try await fixture.prepare(page, current: { false }) }
        let occupant = Data("Existing destination".utf8)
        try occupant.write(to: fixture.output, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) { try await fixture.prepare(page) }
        let checksumReads = await fixture.wire.checksumReads, contentReads = await fixture.wire.contentReads
        #expect(checksumReads == 0 && contentReads == 0)
        #expect(try Data(contentsOf: fixture.output) == occupant)
    }

    @Test(arguments: [PCloudRESTRegion.europe, .unitedStates])
    func streamsOneCheckedEarlierVersionAndRetainsColdLocalUndo(_ region: PCloudRESTRegion) async throws {
        let fixture = try Fixture(region: region, body: Wire.stagedBody, earlier: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.session.openRoot()
        let history = try await fixture.session.revisionHistory(for: "f18", in: page)
        #expect(history.revisions.first?.canDownload == true && history.revisions.first?.byteCount == UInt64(Wire.stagedBody.count))
        let progress = DownloadProgress()
        let plan = try await fixture.prepareEarlier(history, in: page, progress: { received, total in
            #expect(total == Wire.stagedBody.count)
            await progress.record(received)
        })
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        let applied = await fixture.operations.performReceivedFile(plan)
        #expect(applied.result.disposition == .succeeded)
        #expect(try Data(contentsOf: fixture.output) == Wire.stagedBody)
        #expect(try fixture.output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        #expect(await progress.counts == [1 << 20, 2 << 20, 3 << 20, 4 << 20, Wire.stagedBody.count])
        let record = try #require(applied.recordID)
        let cold = RecoverableFileOperations(journalDirectory: fixture.journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        #expect(await fixture.wire.revisionChecksums == 2)
        #expect(await fixture.wire.checksumReads == 0)
        let (streams, bodies) = await (fixture.wire.streamRequests, fixture.wire.contentReads)
        #expect(streams == 1 && bodies == 1)
        try fixture.expectPrivateInfrastructureOnly()
    }

    @Test(arguments: [PCloudRESTRegion.europe, .unitedStates])
    func comparesOneEarlierVersionWithTheCheckedCurrentText(_ region: PCloudRESTRegion) async throws {
        let fixture = try Fixture(region: region, body: Wire.earlierText, earlier: true, comparison: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.session.openRoot()
        let history = try await fixture.session.revisionHistory(for: "f18", in: page)
        #expect(history.canReadCurrentText)
        let pair = try await fixture.session.compareRevisionText(27, from: history, in: page, confirming: { true })
        #expect(pair.left.encoded == Wire.earlierText && pair.right.encoded == Wire.body)
        #expect(await fixture.wire.contentReads == 2)
        #expect(await fixture.wire.revisionChecksums == 2)
        #expect(await fixture.wire.checksumReads == 2)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test(arguments: [Wire.Variant.badEarlierChecksum, .wrongBytes, .changedFinalFile, .changedFinalDigest, .changedComparisonCurrent])
    func discardsBothSnapshotsWhenEitherRevisionCannotBeRechecked(_ variant: Wire.Variant) async throws {
        let fixture = try Fixture(variant: variant, body: Wire.earlierText, earlier: true, comparison: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.session.openRoot()
        let history = try await fixture.session.revisionHistory(for: "f18", in: page)
        switch variant {
        case .badEarlierChecksum:
            await #expect(throws: PCloudRESTRevisionTextFailure.checksumUnavailable) {
                try await fixture.session.compareRevisionText(27, from: history, in: page, confirming: { true })
            }
        default:
            let failure: PCloudRESTFailure = variant == .wrongBytes ? .unexpectedReply : .changed
            await #expect(throws: failure) {
                try await fixture.session.compareRevisionText(27, from: history, in: page, confirming: { true })
            }
        }
        let count = variant == .badEarlierChecksum ? 0 : variant == .wrongBytes ? 1 : 2
        #expect(await fixture.wire.contentReads == count)
        #expect(!FileManager.default.fileExists(atPath: fixture.journal.path))
    }

    @Test func comparisonRefusesAnOversizedCurrentOrEarlierFileBeforeBodyReads() async throws {
        for sourceIsLarge in [true, false] {
            let fixture = try Fixture(variant: sourceIsLarge ? .largeComparisonCurrent : .ordinary,
                body: Wire.earlierText, reportedSize: sourceIsLarge ? nil : PCloudRESTSession.maximumEditorDraftBytes + 1,
                earlier: true, comparison: true)
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let page = try await fixture.session.openRoot()
            let history = try await fixture.session.revisionHistory(for: "f18", in: page)
            #expect(history.canReadCurrentText == !sourceIsLarge)
            await #expect(throws: PCloudRESTFailure.responseLimit) {
                try await fixture.session.compareRevisionText(27, from: history, in: page, confirming: { true })
            }
            #expect(await fixture.wire.contentReads == 0)
        }
    }

    @Test(arguments: [Wire.Variant.badEarlierChecksum, .changedFinalDigest, .changedFinalFile, .wrongBytes, .range])
    func refusesAnEarlierStreamWithoutItsExactContentOrSource(_ variant: Wire.Variant) async throws {
        let fixture = try Fixture(variant: variant, body: Wire.stagedBody, earlier: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.session.openRoot()
        let history = try await fixture.session.revisionHistory(for: "f18", in: page)
        if variant == .badEarlierChecksum {
            await #expect(throws: PCloudRESTRevisionTextFailure.checksumUnavailable) { try await fixture.prepareEarlier(history, in: page) }
        } else {
            let expected: PCloudRESTFailure = variant == .changedFinalDigest || variant == .changedFinalFile ? .changed : .unexpectedReply
            await #expect(throws: expected) { try await fixture.prepareEarlier(history, in: page) }
            try fixture.expectPrivateInfrastructureOnly()
        }
        #expect(await fixture.wire.streamRequests == (variant == .badEarlierChecksum ? 0 : 1))
        #expect(await fixture.wire.checksumReads == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
    }

    @Test func refusesAnEarlierStreamBeforeRequestWhenLocalStorageCannotPublish() async throws {
        let fixture = try Fixture(body: Wire.stagedBody, earlier: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.session.openRoot()
        let history = try await fixture.session.revisionHistory(for: "f18", in: page)
        await #expect(throws: PCloudRESTFailure.downloadStagingUnavailable) {
            try await fixture.prepareEarlier(history, in: page, staging: false)
        }
        let occupant = Data("Existing local file".utf8)
        try occupant.write(to: fixture.output, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) { try await fixture.prepareEarlier(history, in: page) }
        let (checksums, bodies) = await (fixture.wire.revisionChecksums, fixture.wire.contentReads)
        #expect(checksums == 0 && bodies == 0)
        #expect(try Data(contentsOf: fixture.output) == occupant)

        let oversized = try Fixture(body: Wire.stagedBody, reportedSize: PCloudRESTSession.maximumSingleDownloadBytes + 1, earlier: true)
        defer { try? FileManager.default.removeItem(at: oversized.root) }
        let oversizedPage = try await oversized.session.openRoot()
        let oversizedHistory = try await oversized.session.revisionHistory(for: "f18", in: oversizedPage)
        #expect(oversizedHistory.revisions.first?.canDownload == false)
        await #expect(throws: PCloudRESTFailure.responseLimit) { try await oversized.prepareEarlier(oversizedHistory, in: oversizedPage) }
        #expect(await oversized.wire.streamRequests == 0)
    }

    @Test(arguments: [Wire.Variant.outsideHost, .wrongBytes, .wrongStrongDigest, .changedFinalFile, .changedFinalDigest,
                      .missingEuropeanDigest, .encoded, .range, .wrongLength, .short])
    func stagedReadsRejectBadDeliveryBeforePublication(_ variant: Wire.Variant) async throws {
        let fixture = try Fixture(variant: variant, body: Wire.stagedBody)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.session.openRoot()
        let replacement = variant == .changedFinalFile || variant == .changedFinalDigest
        await #expect(throws: replacement ? PCloudRESTFailure.changed : .unexpectedReply) { try await fixture.prepare(page) }
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        let expectsStream = variant != .outsideHost && variant != .missingEuropeanDigest
        #expect(await fixture.wire.streamRequests == (expectsStream ? 1 : 0))
        if expectsStream { try fixture.expectPrivateInfrastructureOnly() }
    }

    @Test(arguments: [false, true])
    func stagedReadsDiscardUnpublishedBodyWhenStoppedOrVisitRetires(_ stop: Bool) async throws {
        let fixture = try Fixture(body: Wire.stagedBody)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.session.openRoot()
        let current = DownloadVisit()
        let progress = DownloadProgress()
        let task = Task {
            try await fixture.prepare(page, progress: { received, _ in
                await progress.record(received)
                if stop { withUnsafeCurrentTask { $0?.cancel() } }
                else { await current.retire() }
            }, current: { current.isCurrent })
        }
        if stop { await #expect(throws: CancellationError.self) { try await task.value } }
        else { await #expect(throws: PCloudRESTFailure.changed) { try await task.value } }
        #expect(await progress.counts == [1 << 20])
        #expect(await fixture.wire.checksumReads == 1)
        #expect(await fixture.wire.streamRequests == 1)
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        try fixture.expectPrivateInfrastructureOnly()
        #expect(try await fixture.session.openRoot().canDownloadLocalFile("f18"))
    }

    @Test func oversizedAndMissingStorageDownloadsReadNoContentLinkOrBytes() async throws {
        let large = try Fixture(body: Wire.stagedBody, reportedSize: PCloudRESTSession.maximumSingleDownloadBytes + 1)
        defer { try? FileManager.default.removeItem(at: large.root) }
        let page = try await large.session.openRoot()
        #expect(!page.canDownloadLocalFile("f18"))
        await #expect(throws: PCloudRESTFailure.changed) { try await large.prepare(page) }
        let fixture = try Fixture(body: Wire.stagedBody)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let staged = try await fixture.session.openRoot()
        await #expect(throws: PCloudRESTFailure.downloadStagingUnavailable) {
            try await fixture.prepare(staged, staging: false)
        }
        #expect(await large.wire.checksumReads == 0)
        #expect(await large.wire.contentReads == 0)
        #expect(await fixture.wire.checksumReads == 0)
        #expect(await fixture.wire.contentReads == 0)
    }

    private actor DownloadProgress {
        private(set) var counts: [Int] = []
        func record(_ received: Int) { counts.append(received) }
    }

    @MainActor private final class DownloadVisit {
        private(set) var isCurrent = true
        func retire() { isCurrent = false }
    }

    @Test(arguments: [Wire.Variant.outsideHost, .wrongBytes, .changedFinalFile, .missingEuropeanDigest])
    func refusesInvalidLinkOrChangedBytesBeforePublication(_ variant: Wire.Variant) async throws {
        let fixture = try Fixture(variant: variant)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let page = try await fixture.session.openRoot()
        let expected: PCloudRESTFailure = variant == .changedFinalFile ? .changed : .unexpectedReply
        await #expect(throws: expected) { try await fixture.prepare(page) }
        #expect(!FileManager.default.fileExists(atPath: fixture.output.path))
        let expectsBodyRead = variant == .wrongBytes || variant == .changedFinalFile
        #expect(await fixture.wire.contentReads == (expectsBodyRead ? 1 : 0))
    }

    @Test(arguments: ["//host/path", "/a/%2e%2e/secret", "/b/%2Fhost", "/first?header=1", "/a/%0aentry", "/x#y"])
    func refusesAmbiguousContentPaths(_ path: String) {
        let link = PCloudContentLink(hosts: ["c63.pcloud.com"], path: path, expires: "Thu, 05 Oct 2090 09:00:00 +0000")
        #expect(throws: PCloudRESTFailure.unexpectedReply) { try link.address() }
    }

    enum GroupUpload: CaseIterable, Sendable { case complete, occupied, lostSecond, renamedSecond, focusMovedAfterFirst }

    @MainActor
    @Test(arguments: GroupUpload.allCases, [false, true])
    func groupedUploadsStopAfterTheFirstUnconfirmedOrRenamedFile(_ mode: GroupUpload, nested: Bool) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = PCloudRESTFileUploadHistory(stateDirectory: root)
        let visit = DownloadVisit()
        let wire = GroupUploadWire(mode, nested: nested, afterFirstUpload: {
            if mode == .focusMovedAfterFirst { visit.retire() }
        })
        func connect(writing: Bool) throws -> PCloudRESTSession {
            try PCloudRESTSession(region: .europe, oauthUserID: 7, accessToken: Wire.token, allowingFileUpload: writing,
                allowingNestedLocalUploads: writing && nested,
                generatedRequest: { try await wire.receive($0, limit: $1) })
        }
        func openDestination(_ session: PCloudRESTSession, from root: PCloudRESTFolderPage) async throws -> PCloudRESTFolderPage {
            guard nested else { return root }
            let child = try await session.openFolder("d30", in: root)
            return try await session.openFolder("d31", in: child)
        }
        let session = try connect(writing: true)
        let page = try await openDestination(session, from: session.openRoot())
        let files = GroupUploadWire.inputs
        var selections: [PCloudRESTFileUploadSelection] = []
        for file in files {
            let url = root.appendingPathComponent(file.name)
            try file.bytes.write(to: url, options: .withoutOverwriting)
            selections.append(try await .observe(url, excluding: [], retaining: true))
        }
        var progress: [Int] = []
        let report = try await session.uploadFiles(selections, in: page, excluding: [], history: history, reporting: { completed, total in
            #expect(total == files.count)
            progress.append(completed)
        }, confirming: { visit.isCurrent })
        #expect(report.total == files.count)
        let (attempts, names, readbackIDs) = await (wire.mutationAttempts, wire.submitted, wire.readbackIDs)
        #expect(attempts == names.count)
        switch (mode, report.stop) {
        case (.complete, nil):
            #expect(report.verified == 3 && names == files.map(\.name) && readbackIDs == files.map(\.id) && progress == [0, 1, 2])
        case (.occupied, .refused(let name, _)):
            #expect(name == files[1].name && report.verified == 0 && names.isEmpty && readbackIDs.isEmpty && progress.isEmpty)
        case (.lostSecond, .unconfirmed(let name)):
            #expect(name == files[1].name && report.verified == 1 && names == files.prefix(2).map(\.name))
            #expect(readbackIDs == [files[0].id] && progress == [0, 1])
        case (.renamedSecond, .savedUnderDifferentName(let requested, let actual, let retained)):
            #expect(requested == files[1].name && actual == GroupUploadWire.alternate && !retained && report.verified == 2)
            #expect(names == files.prefix(2).map(\.name) && readbackIDs == files.prefix(2).map(\.id) && progress == [0, 1])
        case (.focusMovedAfterFirst, .refused(let name, _)):
            #expect(name == files[1].name && report.verified == 1 && names == [files[0].name])
            #expect(readbackIDs == [files[0].id] && progress == [0, 1])
        default:
            Issue.record("The pCloud group stopped with an unexpected result: \(String(describing: report.stop))")
        }

        await session.disconnect()
        let cold = try connect(writing: false)
        let reopened = try await cold.openRoot()
        let activity = try await cold.fileUploadActivity(in: reopened, history: history)
        if mode == .lostSecond {
            #expect(activity.entries.map(\.name) == [files[1].name])
            let review = try #require(activity.entries.first)
            #expect(try await cold.checkFileUpload(review, in: reopened, history: history) { true } == .matchingCurrentFile(name: files[1].name))
            #expect(try await cold.fileUploadActivity(in: reopened, history: history).entries.map(\.id) == [review.id])
            let listed = try await openDestination(cold, from: reopened)
            #expect(listed.items.map(\.name) == files.prefix(2).map(\.name))
        } else {
            #expect(activity.entries.isEmpty)
            let listed = try await openDestination(cold, from: reopened)
            if mode == .occupied { #expect(listed.items.map(\.name) == ["SECOND.TXT"]) }
            if mode == .renamedSecond {
                #expect(listed.items.map(\.name) == [files[0].name, files[1].name, GroupUploadWire.alternate])
            }
        }
        #expect(await wire.mutationAttempts == attempts)
        #expect(await wire.readbackIDs == (mode == .lostSecond ? [files[0].id, files[1].id] : readbackIDs))
        for file in files { #expect(try Data(contentsOf: root.appendingPathComponent(file.name)) == file.bytes) }
    }

    enum FolderUpload: CaseIterable, Sendable {
        case complete, empty, unavailable, occupied, lostFolder, foreignChild, lostSecond, renamedSecond, stopAfterFirst
    }

    @MainActor
    @Test(arguments: FolderUpload.allCases)
    func uploadsOneCheckedLocalFolderAndOnlyItsUncontestedChildren(_ mode: FolderUpload) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let local = root.appendingPathComponent("Local Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        let files = mode == .empty ? [] : GroupUploadWire.inputs
        for file in files {
            try file.bytes.write(to: local.appendingPathComponent(file.name), options: .withoutOverwriting)
        }
        let folderHistory = PCloudRESTFolderCreateHistory(stateDirectory: root)
        let fileHistory = PCloudRESTFileUploadHistory(stateDirectory: root)
        let wire = GroupUploadWire(mode)
        func connect(writing: Bool) throws -> PCloudRESTSession {
            try PCloudRESTSession(region: .europe, oauthUserID: 7, accessToken: Wire.token,
                allowingFolderCreation: writing, allowingFileUpload: writing,
                allowingNestedLocalUploads: writing && mode != .unavailable,
                generatedRequest: { try await wire.receive($0, limit: $1) })
        }
        let session = try connect(writing: true)
        let page = try await session.openFolder("d30", in: session.openRoot())
        let folder = try await PCloudRESTUploadFolder.observe(local, excluding: [], retaining: true)
        #expect(folder.fileNames == files.map(\.name))
        #expect(page.canUploadLocalFolder == (mode != .unavailable))
        if mode == .unavailable || mode == .occupied {
            if mode == .unavailable {
                await #expect(throws: PCloudRESTFileUploadFailure.unavailable) {
                    try await session.uploadLocalFolder(folder, named: GroupUploadWire.newFolder, in: page, excluding: [],
                        folderHistory: folderHistory, fileHistory: fileHistory, reporting: { _, _ in }, confirming: { true })
                }
            } else {
                await #expect(throws: PCloudRESTFolderCreateFailure.nameInUse) {
                    try await session.uploadLocalFolder(folder, named: GroupUploadWire.newFolder, in: page, excluding: [],
                        folderHistory: folderHistory, fileHistory: fileHistory, reporting: { _, _ in }, confirming: { true })
                }
            }
            #expect(await wire.mutationAttempts == 0)
            return
        }
        var progress: [Int] = []
        let report = try await session.uploadLocalFolder(folder, named: GroupUploadWire.newFolder, in: page, excluding: [],
            folderHistory: folderHistory, fileHistory: fileHistory, reporting: { completed, total in
                #expect(total == files.count)
                progress.append(completed)
                if mode == .stopAfterFirst && completed == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }, confirming: { true })
        #expect(await wire.folderPosts == 1)
        let named = await wire.submitted
        if mode == .lostFolder {
            guard case .needsReview(let recorded) = report.folder else { Issue.record("Lost folder must remain in Activity"); return }
            #expect(report.files == nil && named.isEmpty && progress.isEmpty)
            #expect(try await session.pendingFolderCreations(in: page, history: folderHistory).map(\.id) == [recorded.id])
            return
        }
        guard case .verified(let created, pendingReview: nil) = report.folder else { Issue.record("Folder was not verified"); return }
        #expect(created.folderID == 31 && created.parentFolderID == 30 && created.name == GroupUploadWire.newFolder)
        #expect(try await session.pendingFolderCreations(in: page, history: folderHistory).isEmpty)
        if mode == .empty {
            #expect(report.files == nil && named.isEmpty && progress.isEmpty)
            return
        }
        let group = try #require(report.files)
        #expect(group.total == files.count)
        switch (mode, group.stop) {
        case (.complete, nil):
            #expect(group.verified == 3 && named == files.map(\.name))
            #expect(await wire.readbackIDs == files.map(\.id) && progress == [0, 1, 2])
        case (.foreignChild, .refused):
            #expect(group.verified == 0 && named.isEmpty && progress.isEmpty)
        case (.lostSecond, .unconfirmed(let name)):
            #expect(group.verified == 1 && name == files[1].name && named == files.prefix(2).map(\.name))
        case (.renamedSecond, .savedUnderDifferentName(let wanted, let actual, let retained)):
            #expect(group.verified == 2 && wanted == files[1].name && actual == GroupUploadWire.alternate && !retained)
            #expect(named == files.prefix(2).map(\.name))
        case (.stopAfterFirst, .cancelled):
            #expect(group.verified == 1 && named == [files[0].name] && progress == [0, 1])
        default:
            Issue.record("Unexpected outcome after creating the pCloud folder")
        }
        let reader = try connect(writing: false)
        let reopened = try await reader.openRoot()
        let activity = try await reader.fileUploadActivity(in: reopened, history: fileHistory)
        if mode == .lostSecond {
            let entry = try #require(activity.entries.first)
            #expect(activity.entries.map(\.name) == [files[1].name])
            #expect(try await reader.checkFileUpload(entry, in: reopened, history: fileHistory) { true }
                == .matchingCurrentFile(name: files[1].name))
        } else { #expect(activity.entries.isEmpty) }
        #expect(await wire.mutationAttempts == named.count + 1)
        for file in files { #expect(try Data(contentsOf: local.appendingPathComponent(file.name)) == file.bytes) }
    }

    private actor GroupUploadWire {
        struct File: Sendable {
            let id: Int
            let name: String
            let bytes: Data

            func metadata(in folder: Int) -> String {
                #"{"fileid":\#(id),"id":"f\#(id)","name":"\#(name)","isfolder":false,"ismine":true,"isshared":false,"parentfolderid":\#(folder),"size":\#(bytes.count),"hash":\#(321 + id),"modified":"Tue, 14 Nov 2023 10:00:00 +0000"}"#
            }
        }

        static let inputs = [File(id: 81, name: "First.txt", bytes: Data([0, 127, 255])),
                             File(id: 82, name: "Second.txt", bytes: Data("Checked second.\n".utf8)),
                             File(id: 83, name: "Third.txt", bytes: Data())]
        static let alternate = "Second (2).txt"
        static let newFolder = "New Folder"
        private let mode: GroupUpload
        private let destination: Int
        private let folderMode: FolderUpload?
        private let afterFirstUpload: (@MainActor @Sendable () -> Void)?
        private var folderCreated = false
        private var files: [File] = []
        private(set) var mutationAttempts = 0
        private(set) var folderPosts = 0
        private(set) var submitted: [String] = []
        private(set) var readbackIDs: [Int] = []

        init(_ mode: GroupUpload, nested: Bool, afterFirstUpload: @escaping @MainActor @Sendable () -> Void) {
            self.mode = mode
            destination = nested ? 31 : 0
            folderMode = nil
            self.afterFirstUpload = afterFirstUpload
            if mode == .occupied { files = [.init(id: 30, name: "SECOND.TXT", bytes: Data([20]))] }
        }

        init(_ mode: FolderUpload) {
            folderMode = mode
            afterFirstUpload = nil
            destination = 31
            self.mode = switch mode {
            case .lostSecond: .lostSecond
            case .renamedSecond: .renamedSecond
            default: .complete
            }
            if mode == .occupied { folderCreated = true }
        }

        func receive(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            if request.httpMethod != "GET" { mutationAttempts += 1 }
            let url = try #require(request.url)
            let authorization = request.value(forHTTPHeaderField: "Authorization")
            try #require(url.scheme == "https" && url.port == nil && url.user == nil && url.password == nil)
            if url.host == "c63.pcloud.com" {
                let file = try #require(files.first { url.path == "/group/\($0.id)" })
                try #require(request.httpMethod == "GET" && authorization == nil && url.query == nil && limit == file.bytes.count)
                try #require(request.value(forHTTPHeaderField: "Cookie") == nil)
                readbackIDs.append(file.id)
                return (200, file.bytes)
            }
            try #require(url.host == "eapi.pcloud.com" && authorization == "Bearer " + Wire.token)
            let json: String
            if request.httpMethod == "POST" {
                try #require(url.query == nil)
                if url.path == "/createfolder", let folderMode {
                    try #require(!folderCreated && request.httpBody == Data("folderid=30&name=New%20Folder".utf8))
                    folderPosts += 1
                    folderCreated = true
                    if folderMode == .lostFolder { throw PCloudRESTFailure.unavailable }
                    json = #"{"result":0,"metadata":\#(directory(31))}"#
                } else {
                    try #require(url.path == "/uploadfile" && (folderMode == nil || folderCreated))
                    json = try upload(request)
                    if submitted.count == 1 { await afterFirstUpload?() }
                }
            } else {
                try #require(request.httpMethod == "GET" && request.httpBody == nil)
                switch url.path {
                case "/userinfo":
                    try #require(url.query == nil)
                    json = #"{"result":0,"userid":7}"#
                case "/listfolder":
                    let query = try #require(url.query)
                    let folder = try #require([0, 30, 31].first { query == "folderid=\($0)" || query.hasPrefix("folderid=\($0)&") })
                    let ordinaryQueries = ["folderid=\(folder)&noshares=1", "folderid=\(folder)&noshares=1&nofiles=1",
                                           "folderid=\(folder)&showdeleted=1"]
                    try #require(ordinaryQueries.contains(query) || (folderMode != nil && query == "folderid=\(folder)"))
                    let rows: [String]
                    if folder == destination {
                        try #require(folderMode == nil || folderCreated)
                        if folderMode == .foreignChild && query == "folderid=31" {
                            rows = [#"{"fileid":99,"id":"f99","name":"Someone Else.txt","isfolder":false,"ismine":false,"isshared":true,"parentfolderid":31,"size":1}"#]
                        } else {
                            rows = query.hasSuffix("nofiles=1") ? [] : files.map { $0.metadata(in: destination) }
                        }
                    } else if folder == 0 { rows = [directory(30)] }
                    else if folder == 30 { rows = folderMode == nil || folderCreated ? [directory(31)] : [] }
                    else { rows = [] }
                    json = #"{"result":0,"metadata":\#(directory(folder).dropLast()),"contents":[\#(rows.joined(separator: ","))]}}"#
                case "/stat", "/checksumfile":
                    let file = try #require(files.first { url.query == "fileid=\($0.id)" })
                    if url.path == "/stat" {
                        json = #"{"result":0,"metadata":\#(file.metadata(in: destination))}"#
                    } else {
                        let sha1 = Insecure.SHA1.hash(data: file.bytes).map { String(format: "%02x", $0) }.joined()
                        let sha256 = SHA256.hash(data: file.bytes).map { String(format: "%02x", $0) }.joined()
                        json = #"{"result":0,"metadata":\#(file.metadata(in: destination)),"sha1":"\#(sha1)","sha256":"\#(sha256)"}"#
                    }
                case "/getfilelink":
                    let file = try #require(files.first { url.query == "fileid=\($0.id)&forcedownload=1&skipfilename=1" })
                    json = #"{"result":0,"hosts":["c63.pcloud.com"],"path":"/group/\#(file.id)","expires":"Thu, 05 Oct 2090 09:00:00 +0000"}"#
                default:
                    throw PCloudRESTFailure.unexpectedReply
                }
            }
            let encoded = Data(json.utf8)
            try #require(encoded.count <= limit)
            return (200, encoded)
        }

        private func upload(_ request: URLRequest) throws -> String {
            let index = submitted.count
            try #require(Self.inputs.indices.contains(index))
            let requested = Self.inputs[index]
            let type = try #require(request.value(forHTTPHeaderField: "Content-Type"))
            let prefix = "multipart/form-data; boundary="
            try #require(type.hasPrefix(prefix + "Traverse-"))
            let boundary = type.dropFirst(prefix.count)
            var expected = Data(("--\(boundary)\r\nContent-Disposition: form-data; name=\"folderid\"\r\n\r\n\(destination)\r\n"
                + "--\(boundary)\r\nContent-Disposition: form-data; name=\"nopartial\"\r\n\r\n1\r\n"
                + "--\(boundary)\r\nContent-Disposition: form-data; name=\"renameifexists\"\r\n\r\n1\r\n"
                + "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(requested.name)\"\r\n"
                + "Content-Type: application/octet-stream\r\n\r\n").utf8)
            expected.append(requested.bytes)
            expected.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
            try #require(request.httpBody == expected)
            submitted.append(requested.name)
            let accepted: File
            if mode == .renamedSecond && index == 1 {
                files.append(.init(id: 30, name: requested.name, bytes: Data([20])))
                accepted = .init(id: requested.id, name: Self.alternate, bytes: requested.bytes)
            } else {
                accepted = requested
            }
            files.append(accepted)
            if mode == .lostSecond && index == 1 { throw PCloudRESTFailure.unavailable }
            return #"{"result":0,"fileids":[\#(accepted.id)],"metadata":[\#(accepted.metadata(in: destination))]}"#
        }

        private func directory(_ id: Int) -> String {
            let name = switch id {
            case 0: "/"
            case 30: "Work"
            default: folderMode == nil ? "Nested" : Self.newFolder
            }
            return #"{"folderid":\#(id),"parentfolderid":\#(id == 31 ? 30 : 0),"id":"d\#(id)","name":"\#(name)","isfolder":true,"ismine":true,"isshared":false,"cancreate":true,"modified":"Tue, 14 Nov 2023 10:00:00 +0000"}"#
        }
    }

    struct Fixture {
        let root: URL
        let journal: URL
        let output: URL
        let wire: Wire
        let session: PCloudRESTSession
        let operations: RecoverableFileOperations

        init(region: PCloudRESTRegion = .europe, variant: Wire.Variant = .ordinary,
             body: Data = Wire.body, reportedSize: Int? = nil, earlier: Bool = false, comparison: Bool = false) throws {
            root = try LocalStorageTestFixtures.directory()
            journal = root.appendingPathComponent("history", isDirectory: true)
            output = root.appendingPathComponent("Published File.txt")
            operations = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            let wire = Wire(region: region, variant: variant, body: body, reportedSize: reportedSize, earlier: earlier, comparison: comparison)
            self.wire = wire
            session = try PCloudRESTSession(region: region, oauthUserID: 7, accessToken: Wire.token,
                generatedContent: { request, limit in try await wire.stream(request, limit: limit) },
                generatedRequest: { request, limit in try await wire.receive(request, limit: limit) })
        }

        func prepare(_ page: PCloudRESTFolderPage, staging: Bool = true, progress: (@Sendable (Int, Int) async -> Void)? = nil,
            current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
            try await session.prepareFileDownload(id: "f18", in: page, to: output, using: operations,
                chosenCloudRoots: [], retaining: true, stagingIn: staging ? root : nil, receivedBytes: progress, confirming: current)
        }

        func prepareEarlier(_ history: PCloudRESTRevisionHistory, in page: PCloudRESTFolderPage, staging: Bool = true,
            progress: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> ReceivedFilePlan {
            try await session.prepareRevisionDownload(27, from: history, in: page, to: output, using: operations,
                chosenCloudRoots: [], retaining: true, stagingIn: staging ? root : nil, receivedBytes: progress, confirming: { true })
        }

        func expectPrivateInfrastructureOnly() throws {
            let privateDirectory = root.appendingPathComponent("pcloud-download-staging", isDirectory: true)
            let names = try FileManager.default.contentsOfDirectory(atPath: privateDirectory.path)
            #expect(Set(names) == [".traverse-pcloud-download-v1", ".record-lock"])
        }
    }

    actor Wire {
        enum Variant: Sendable {
            case ordinary, outsideHost, wrongBytes, wrongStrongDigest, changedFinalFile, changedFinalDigest
            case missingEuropeanDigest, encoded, range, wrongLength, short, badEarlierChecksum
            case changedComparisonCurrent, largeComparisonCurrent
        }
        static let token = "generated-pcloud-download-token"
        static let body = Data("Verified provider text.\n".utf8)
        static let earlierText = Data("Earlier provider text.\n".utf8)
        static let stagedBody = Data(repeating: 0x37, count: (4 << 20) + 29)
        let region: PCloudRESTRegion
        let variant: Variant
        let bytes: Data
        let reportedSize: Int
        let earlier: Bool
        let comparison: Bool
        private(set) var checksumReads = 0
        private(set) var contentReads = 0
        private(set) var revisionChecksums = 0
        private(set) var streamRequests = 0

        init(region: PCloudRESTRegion, variant: Variant, body: Data, reportedSize: Int?, earlier: Bool, comparison: Bool) {
            self.region = region
            self.variant = variant
            bytes = body
            self.reportedSize = reportedSize ?? body.count
            self.earlier = earlier
            self.comparison = comparison
        }

        func stream(_ request: URLRequest, limit: Int) throws -> (Int, Data, [String: String]) {
            streamRequests += 1
            let (status, received) = try receive(request, limit: limit)
            let headers: [String: String] = switch variant {
            case .encoded: ["Content-Encoding": "gzip"]
            case .range: ["Content-Range": "bytes 0-4/5"]
            case .wrongLength: ["Content-Length": String(limit + 1)]
            default: ["Content-Length": String(limit)]
            }
            return (status, received, headers)
        }

        func receive(_ request: URLRequest, limit: Int) throws -> (Int, Data) {
            guard let url = request.url, url.scheme == "https", request.httpMethod == "GET", request.httpBody == nil,
                  url.user == nil, url.password == nil else { throw PCloudRESTFailure.unexpectedReply }
            if url.host == "c63.pcloud.com" {
                let current = url.path == "/content/key"
                let expected = comparison && current ? Self.body : bytes
                let exactSize = comparison && current ? Self.body.count : reportedSize
                guard (url.path == (earlier ? "/content/revision" : "/content/key") || comparison && current),
                      url.query == nil, limit == exactSize,
                      request.value(forHTTPHeaderField: "Cookie") == nil,
                      request.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
                      request.value(forHTTPHeaderField: "Authorization") == nil else { throw PCloudRESTFailure.unexpectedReply }
                contentReads += 1
                let delivered: Data = switch variant {
                case .wrongBytes: Data(repeating: 1, count: expected.count)
                case .short: Data(expected.dropLast())
                default: expected
                }
                return (200, delivered)
            }
            let host = region == .europe ? "eapi.pcloud.com" : "api.pcloud.com"
            guard url.host == host, request.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.token else {
                throw PCloudRESTFailure.unexpectedReply
            }
            func file(_ name: String) -> String {
                let length = earlier ? Self.body.count : reportedSize
                let size = variant == .largeComparisonCurrent ? PCloudRESTSession.maximumEditorDraftBytes + 1 : length
                return #"{"fileid":18,"id":"f18","name":"\#(name)","isfolder":false,"ismine":true,"isshared":false,"parentfolderid":0,"size":\#(size),"hash":321,"modified":"Tue, 14 Nov 2023 10:00:00 +0000"}"#
            }
            let body: String
            switch url.path {
            case "/userinfo":
                body = #"{"result":0,"userid":7}"#
            case "/listfolder":
                guard url.query == "folderid=0&noshares=1" else { throw PCloudRESTFailure.unexpectedReply }
                body = #"{"result":0,"metadata":{"folderid":0,"id":"d0","name":"/","isfolder":true,"ismine":true,"isshared":false,"modified":"Tue, 14 Nov 2023 10:00:00 +0000","contents":[\#(file("Checked.txt"))]}}"#
            case "/checksumfile":
                guard !earlier || comparison, url.query == "fileid=18" else { throw PCloudRESTFailure.unexpectedReply }
                checksumReads += 1
                let name = checksumReads > 1 && variant == .changedFinalFile ? "Other.txt" : "Checked.txt"
                let current = comparison ? Self.body : bytes
                let changed = checksumReads > 1 && (variant == .changedFinalDigest || variant == .changedComparisonCurrent)
                let sha1 = changed ? String(repeating: "0", count: 40)
                    : Insecure.SHA1.hash(data: current).map { String(format: "%02x", $0) }.joined()
                let sha256 = variant == .wrongStrongDigest ? String(repeating: "0", count: 64)
                    : SHA256.hash(data: current).map { String(format: "%02x", $0) }.joined()
                let strong = region == .europe && variant != .missingEuropeanDigest ? #", "sha256":"\#(sha256)""# : ""
                body = #"{"result":0,"metadata":\#(file(name)),"sha1":"\#(sha1)"\#(strong)}"#
            case "/stat":
                guard earlier, url.query == "fileid=18" else { throw PCloudRESTFailure.unexpectedReply }
                body = #"{"result":0,"metadata":\#(file("Checked.txt"))}"#
            case "/listrevisions":
                guard earlier else { throw PCloudRESTFailure.unexpectedReply }
                let checksum: String
                switch url.query {
                case "fileid=18": checksum = ""
                case "fileid=18&showchecksums=1":
                    revisionChecksums += 1
                    let value = switch variant {
                    case .badEarlierChecksum: "unavailable"
                    case .changedFinalDigest where revisionChecksums > 1: String(repeating: "0", count: 40)
                    default: Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                    }
                    checksum = #","sha1":"\#(value)""#
                default: throw PCloudRESTFailure.unexpectedReply
                }
                let name = revisionChecksums > 1 && variant == .changedFinalFile ? "Other.txt" : "Checked.txt"
                body = #"{"result":0,"metadata":\#(file(name)),"revisions":[{"revisionid":27,"size":\#(reportedSize),"hash":"329","created":"Mon, 13 Nov 2023 10:00:00 +0000"\#(checksum)}]}"#
            case "/getfilelink":
                let usesEarlier = earlier && (!comparison || url.query?.contains("&revisionid=27&") == true)
                let revision = usesEarlier ? "&revisionid=27" : ""
                guard url.query == "fileid=18" + revision + "&forcedownload=1&skipfilename=1" else { throw PCloudRESTFailure.unexpectedReply }
                let linkHost = variant == .outsideHost ? "capture.example.test" : "c63.pcloud.com"
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
                let expires = formatter.string(from: .now.addingTimeInterval(600))
                body = #"{"result":0,"hosts":["\#(linkHost)"],"path":"/content/\#(usesEarlier ? "revision" : "key")","expires":"\#(expires)"}"#
            default:
                throw PCloudRESTFailure.unexpectedReply
            }
            let encoded = Data(body.utf8)
            guard encoded.count <= limit else { throw PCloudRESTFailure.responseLimit }
            return (200, encoded)
        }
    }
}
#endif
