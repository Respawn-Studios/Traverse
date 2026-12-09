import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct PCloudRESTReadTests {
    enum NextcloudCopySource: CaseIterable, Sendable { case exact, changedBeforeRead, changedBeforePublication, reopened, stopped }
    enum FolderDownload: CaseIterable, Sendable { case exact, shared, ambiguousNames, occupied, changedBeforeBody, changedAfterBody, stopped }

    @MainActor
    @Test(arguments: FolderDownload.allCases)
    func publishesTheCheckedPCloudFolderOrLeavesTheLocalDestinationAlone(_ mode: FolderDownload) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager().removeItem(at: root) }
        let bytes = Data([0x50, 0x43, 0, 255])
        let file = Self.nestedFile.replacingOccurrences(of: #""size":12"#, with: #""size":4"#)
        let changed = file.replacingOccurrences(of: "10681749967730527559", with: "9")
        let shared = file.replacingOccurrences(of: #""isshared":false"#, with: #""isshared":true"#)
        let colliding = file.replacingOccurrences(of: #""fileid":51,"id":"f51","parentfolderid":40,"name":"Note.txt""#,
            with: #""fileid":53,"id":"f53","parentfolderid":40,"name":"NOTE.txt""#)
        let rootVisit = [Self.profile, Self.folder(0, Self.root, children: Self.child)]
        func snapshot(children: String) -> [Step] {
            [Self.profile, Self.folder(30, Self.child, children: Self.nested, ownedOnly: false),
             Self.folder(40, Self.nested, children: children, ownedOnly: false)]
        }
        let stable = snapshot(children: file) + [Self.profile]
        let changedSnapshot = snapshot(children: changed) + [Self.profile]
        let sha1 = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let sha256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let check = Step("/checksumfile", #"{"result":0,"metadata":\#(file),"sha1":"\#(sha1)","sha256":"\#(sha256)"}"#,
            query: [.init(name: "fileid", value: "51")])
        let route = [Self.profile, Self.folder(30, Self.child, children: Self.nested, foldersOnly: true),
                     Self.folder(40, Self.nested, children: "", foldersOnly: true)]
        let link = Step("/getfilelink",
            #"{"result":0,"hosts":["c63.pcloud.com"],"path":"/fixture/folder-member","expires":"Thu, 05 Oct 2090 09:00:00 +0000"}"#,
            query: [.init(name: "fileid", value: "51"), .init(name: "forcedownload", value: "1"), .init(name: "skipfilename", value: "1")])
        let read = route + [check, link, .init("/fixture/folder-member", bytes, contentHost: "c63.pcloud.com")] + route + [check]
        let script: [Step] = switch mode {
        case .exact: stable + stable + read + stable
        case .shared: snapshot(children: shared)
        case .ambiguousNames: snapshot(children: file + "," + colliding) + [Self.profile]
        case .occupied: stable
        case .changedBeforeBody: stable + changedSnapshot
        case .changedAfterBody: stable + stable + read + changedSnapshot
        case .stopped: stable + stable + read
        }
        let wire = Wire(rootVisit + script)
        let session = try Self.session(wire)
        let page = try await session.openRoot()
        #expect(page.canDownloadLocalFolder("d30") && !page.canDownloadLocalFolder("f51"))
        if mode == .shared || mode == .ambiguousNames {
            await #expect(throws: PCloudRESTFailure.folderDownloadUnavailable) {
                try await session.inspectFolderDownload("d30", in: page) { true }
            }
            #expect(await wire.remaining == 0)
            return
        }
        let reviewed = try await session.inspectFolderDownload("d30", in: page) { true }
        #expect(reviewed.name == "Notes" && reviewed.fileCount == 1 && reviewed.folderCount == 1 && reviewed.logicalBytes == 4)
        let target = root.appendingPathComponent("A Local Copy", isDirectory: true)
        let journal = root.appendingPathComponent("history", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let occupant = target.appendingPathComponent("Existing")
        let marker = Data("Existing local file".utf8)
        var progress: [Int] = []
        func prepare() async throws -> ReceivedDirectoryPlan {
            try await session.prepareFolderDownload(reviewed, in: page, to: target, using: operations,
                chosenCloudRoots: [], retaining: true, progress: { progress.append($0) },
                confirming: { mode != .stopped || progress.isEmpty })
        }
        if mode == .occupied {
            try FileManager().createDirectory(at: target, withIntermediateDirectories: false)
            try marker.write(to: occupant, options: .withoutOverwriting)
            await #expect(throws: FileOperationFailure.conflict) { try await prepare() }
            #expect(try Data(contentsOf: occupant) == marker && progress.isEmpty)
        } else if mode != .exact {
            await #expect(throws: PCloudRESTFailure.changed) { try await prepare() }
            #expect(!FileManager().fileExists(atPath: target.path))
            #expect(progress == (mode == .changedBeforeBody ? [] : [1]))
            #expect(try await operations.inspectExistingHistory().records.isEmpty)
        } else {
            let result = await operations.performReceivedDirectory(try await prepare())
            #expect(result.result.disposition == .succeeded && progress == [1])
            let nested = target.appendingPathComponent("Subfolder", isDirectory: true)
            let delivered = nested.appendingPathComponent("Note.txt")
            #expect(try Data(contentsOf: delivered) == bytes)
            for node in [target, nested, delivered] {
                #expect(try node.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
            }
            let cold = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
            let undo = await cold.undo(recordID: try #require(result.recordID))
            #expect(undo.result.disposition == .succeeded && !FileManager().fileExists(atPath: target.path))
        }
        #expect(await wire.remaining == 0)
        await session.disconnect()
    }

    @Test(arguments: NextcloudCopySource.allCases)
    func aPaneCopyPinsThePCloudChecksumBeforeBodyAndBeforeDestinationPublication(_ mode: NextcloudCopySource) async throws {
        let bytes = Data([0, 255, 2, 3])
        let changed = Data([0, 255, 2, 4])
        let file = Self.file.replacingOccurrences(of: #""parentfolderid":30"#, with: #""parentfolderid":0"#)
            .replacingOccurrences(of: #""size":12"#, with: #""size":4"#)
        let row = Self.folder(0, Self.root, children: file)
        func check(_ data: Data) -> Step {
            let sha1 = Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let sha256 = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return .init("/checksumfile", #"{"result":0,"metadata":\#(file),"sha1":"\#(sha1)","sha256":"\#(sha256)"}"#,
                query: [.init(name: "fileid", value: "51")])
        }
        let link = Step("/getfilelink",
            #"{"result":0,"hosts":["c63.pcloud.com"],"path":"/fixture/checked-copy","expires":"Thu, 05 Oct 2090 09:00:00 +0000"}"#,
            query: [.init(name: "fileid", value: "51"), .init(name: "forcedownload", value: "1"), .init(name: "skipfilename", value: "1")])
        let body = Step("/fixture/checked-copy", bytes, contentHost: "c63.pcloud.com")
        let bind = [Self.profile, row, Self.profile, check(bytes)]
        let read = [Self.profile, check(bytes), link, body, Self.profile, check(bytes)]
        let remaining: [Step] = switch mode {
        case .exact: read + [Self.profile, check(bytes)]
        case .changedBeforeRead: [Self.profile, check(changed)]
        case .changedBeforePublication: read + [Self.profile, check(changed)]
        case .reopened: [Self.profile, row]
        case .stopped: []
        }
        let wire = Wire(bind + remaining)
        let session = try Self.session(wire)
        let page = try await session.openRoot()
        let source = try await session.copySource(id: "f51", in: page) { true }
        #expect(page.canCopyFileToNextcloud("f51") && !page.canCopyFileToNextcloud("d0"))
        switch mode {
        case .exact:
            #expect(try await source.read(confirming: { true }) == bytes)
            try await source.revalidate(confirming: { true })
        case .changedBeforePublication:
            #expect(try await source.read(confirming: { true }) == bytes)
            await #expect(throws: PCloudRESTFailure.changed) { try await source.revalidate(confirming: { true }) }
        case .changedBeforeRead:
            await #expect(throws: PCloudRESTFailure.changed) { try await source.read(confirming: { true }) }
        case .reopened:
            _ = try await session.reopen(page.location, from: page)
            await #expect(throws: PCloudRESTFailure.changed) { try await source.read(confirming: { true }) }
        case .stopped:
            await #expect(throws: PCloudRESTFailure.changed) { try await source.read(confirming: { false }) }
        }
        #expect(await wire.remaining == 0)
        await session.disconnect()
    }

    @Test func accountSummaryUsesOptionalReportedStorageWithoutWeakeningIdentity() async throws {
        let complete = Step("/userinfo", #"{"result":0,"userid":7,"email":"fixture@example.test","quota":100,"usedquota":106}"#)
        let partial = Step("/userinfo", #"{"result":0,"userid":7,"email":"Control\u000A@example.test","quota":"unknown","usedquota":8}"#)
        let wire = Wire([complete, Self.folder(0, Self.root, children: Self.child),
                         partial, Self.folder(0, Self.root, children: Self.child)])
        let session = try Self.session(wire)
        let root = try await session.openRoot()
        #expect(root.account?.email == "fixture@example.test" && root.account?.usedStorage == 106 && root.account?.storageLimit == 100)
        let account = try #require(root.account)
        #expect(Mirror(reflecting: account).children.isEmpty)
        let refreshed = try await session.reopen(root.location, from: root)
        #expect(refreshed.account?.email == nil && refreshed.account?.usedStorage == 8 && refreshed.account?.storageLimit == nil)
        #expect(await wire.remaining == 0)
    }

    @Test func checksTheRegionalAccountAndExactNativeFile() async throws {
        let wire = Wire([
            Self.profile, Self.folder(0, Self.root, children: Self.child),
            Self.profile, Self.folder(30, Self.child, children: Self.file),
            Self.profile, Self.folder(30, Self.child, children: Self.file), Self.stat(Self.file)
        ])
        let session = try Self.session(wire)
        let root = try await session.openRoot()
        #expect(root.folder.id == "d0" && root.items.map(\.id) == ["d30"])
        let child = try await session.openFolder("d30", in: root)
        #expect(child.folder.parentFolderID == 0 && child.items.map(\.id) == ["f51"])
        await #expect(throws: PCloudRESTFailure.changed) { try await session.checkFile("f51", in: root) }
        let file = try await session.checkFile("f51", in: child)
        #expect(file.contentHash == UInt64(10681749967730527559) && file.fileID == 51 && file.byteCount == 12)
        await session.disconnect()
        await #expect(throws: PCloudRESTFailure.closed) { try await session.openRoot() }
        #expect(await wire.remaining == 0)
    }

    @Test func refusesAMisboundCallbackAndWrongAuthenticatedUser() async throws {
        #expect(throws: PCloudRESTFailure.invalidGrant) {
            try PCloudRESTRegion(locationID: 2, hostname: "api.pcloud.com")
        }
        #expect(throws: PCloudRESTFailure.invalidGrant) {
            try PCloudRESTRegion(locationID: 1, hostname: "api.pcloud.com.example.test")
        }
        let wire = Wire([.init("/userinfo", #"{"result":0,"userid":8}"#)], host: "api.pcloud.com")
        let session = try Self.session(wire, region: .unitedStates)
        await #expect(throws: PCloudRESTFailure.changed) { try await session.openRoot() }
        #expect(await wire.remaining == 0)
    }

    @Test func readsPrivateTrashAndChecksWhereTheSelectedFileWouldBeRestored() async throws {
        let deleted = Self.deletedFile
        let hidden = deleted.replacingOccurrences(of: #""fileid":51,"id":"f51""#, with: #""fileid":52,"id":"f52""#)
            .replacingOccurrences(of: #""isshared":false"#, with: #""isshared":true"#)
        let list = Self.trashRows(deleted + "," + hidden)
        let renamed = deleted.replacingOccurrences(of: #""name":"Note.txt""#, with: #""name":"Note (2).txt""#)
        let proposal = Self.restoreProposal(renamed, parent: Self.root)
        let wire = Wire([Self.profile, Self.folder(0, Self.root, children: Self.child),
            Self.profile, list, Self.profile, Self.profile, list, proposal, list, Self.profile])
        let session = try Self.session(wire)
        let page = try await session.openRoot()
        let trash = try await session.trash(in: page) { true }
        #expect(trash.items.map(\.name) == ["Note.txt"] && trash.withheldItems == 1)
        #expect(trash.items.first?.byteCount == 12 && trash.items.first?.isFolder == false)
        await #expect(throws: PCloudRESTFailure.changed) {
            try await session.checkTrashDestination("f52", from: trash, in: page) { true }
        }
        let destination = try await session.checkTrashDestination("f51", from: trash, in: page) { true }
        #expect(destination.name == "Note (2).txt" && destination.folderName == "/" && destination.isOriginalFolder == false)
        #expect(await wire.remaining == 0)
    }

    @Test func aRemovedTrashRowAndAnUnboundRestoreDestinationAreWithheld() async throws {
        let list = Self.trashRows(Self.deletedFile)
        let stale = Wire([Self.profile, Self.folder(0, Self.root, children: Self.child),
            Self.profile, list, Self.profile, Self.profile, Self.trashRows("")])
        let staleSession = try Self.session(stale)
        let stalePage = try await staleSession.openRoot()
        let staleReport = try await staleSession.trash(in: stalePage) { true }
        await #expect(throws: PCloudRESTFailure.changed) {
            try await staleSession.checkTrashDestination("f51", from: staleReport, in: stalePage) { true }
        }
        #expect(await stale.remaining == 0)

        let misbound = Wire([Self.profile, Self.folder(0, Self.root, children: Self.child), Self.profile, list, Self.profile,
            Self.profile, list, Self.restoreProposal(Self.deletedFile, parent: Self.child)])
        let session = try Self.session(misbound)
        let page = try await session.openRoot()
        let report = try await session.trash(in: page) { true }
        await #expect(throws: PCloudRESTFailure.changed) {
            try await session.checkTrashDestination("f51", from: report, in: page) { true }
        }
        #expect(await misbound.remaining == 0)
    }

    @Test func doesNotAdoptAChangedFileOrFollowARedirection() async throws {
        let changed = Self.file.replacingOccurrences(of: #""fileid":51,"id":"f51""#, with: #""fileid":52,"id":"f52""#)
        let wire = Wire([
            Self.profile, Self.folder(0, Self.root, children: Self.child),
            Self.profile, Self.folder(30, Self.child, children: Self.file),
            Self.profile, Self.folder(30, Self.child, children: Self.file), Self.stat(changed),
            .init("/userinfo", "", status: 302)
        ])
        let session = try Self.session(wire)
        let root = try await session.openRoot()
        let child = try await session.openFolder("d30", in: root)
        await #expect(throws: PCloudRESTFailure.changed) { try await session.checkFile("f51", in: child) }
        await #expect(throws: PCloudRESTFailure.unexpectedReply) { try await session.openRoot() }
        #expect(await wire.remaining == 0)
    }

    @Test func oversizedListingRefusesWithoutPublishingAPartialFolder() async throws {
        let body = String(repeating: "x", count: (192 << 10) + 1)
        let wire = Wire([Self.profile, .init("/listfolder", body, query: [.init(name: "folderid", value: "0"),
                                                                         .init(name: "noshares", value: "1")])])
        let session = try Self.session(wire)
        await #expect(throws: PCloudRESTFailure.responseLimit) { try await session.openRoot() }
        #expect(await wire.remaining == 0)
    }

    @Test func nestedBrowsingAndHistoryRecheckTheObservedAncestor() async throws {
        let nested = #"{"folderid":40,"id":"d40","parentfolderid":30,"name":"Subfolder","isfolder":true,"ismine":true,"isshared":false,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
        let reparented = Self.child.replacingOccurrences(of: #""parentfolderid":0"#, with: #""parentfolderid":91"#)
        let wire = Wire([
            Self.profile, Self.folder(0, Self.root, children: Self.child),
            Self.profile, Self.folder(30, Self.child, children: nested),
            Self.profile, Self.folder(40, nested, children: ""), Self.folder(30, reparented, children: nested, foldersOnly: true),
            Self.profile, Self.folder(40, nested, children: ""), Self.folder(30, Self.child, children: nested, foldersOnly: true),
            Self.profile, Self.folder(30, Self.child, children: nested)
        ])
        let session = try Self.session(wire)
        let root = try await session.openRoot()
        let child = try await session.openFolder("d30", in: root)
        await #expect(throws: PCloudRESTFailure.changed) { try await session.openFolder("d40", in: child) }
        let nestedPage = try await session.openFolder("d40", in: child)
        #expect(nestedPage.location.trail.map(\.id) == [0, 30, 40] && !nestedPage.canOfferFolderCreation)
        let unbound = PCloudFolderLocation(connectionID: UUID(), trail: nestedPage.location.trail)
        await #expect(throws: PCloudRESTFailure.changed) { try await session.reopen(unbound, from: nestedPage) }
        let parent = try #require(nestedPage.location.parent)
        let reopened = try await session.reopen(parent, from: nestedPage)
        let remaining = await wire.remaining
        #expect(reopened.location == child.location && reopened.id != child.id && remaining == 0)
    }

    @Test func checkedRevisionHistoryBindsTheFileAndExactSelectedRevision() async throws {
        let first = Self.revisions([Self.oldRevision, Self.newRevision])
        let reordered = Self.revisions([Self.newRevision, Self.oldRevisionAsNumber])
        let wire = Wire(Self.revisionVisit + Self.historyRead(first) + Self.historyRead(reordered))
        let session = try Self.session(wire)
        let visit = try await Self.openRevisionVisit(session)
        let history = try await session.revisionHistory(for: "f51", in: visit)
        #expect(history.fileName == "Note.txt" && history.revisions.map(\.id) == [91, 94])
        #expect(history.revisions.map(\.byteCount) == [4, 7])
        #expect(history.revisions.first?.contentHash == UInt64.max)
        let witness = try await session.checkRevision(91, from: history, in: visit)
        #expect(witness.fileID == 51 && witness.revision.id == 91 && witness.revision.byteCount == 4)
        #expect(witness.revision.contentHash == UInt64.max && witness.revision.created == "Wed, 18 Sep 2013 07:31:46 +0000")
        #expect(await wire.remaining == 0)
    }

    @Test func revisionHistoryRefusesAChangedFileAccountOrAncestorAroundTheCatalogue() async throws {
        let movedFile = Self.nestedFile.replacingOccurrences(of: #""parentfolderid":40"#, with: #""parentfolderid":41"#)
        let movedAncestor = Self.child.replacingOccurrences(of: #""parentfolderid":0"#, with: #""parentfolderid":31"#)
        let result = Self.revisions([Self.oldRevision])
        let wrongAccount = Step("/userinfo", #"{"result":0,"userid":8}"#)
        let movedAncestorStep = Self.folder(30, movedAncestor, children: Self.nested, foldersOnly: true)
        let movedFileStep = Array(Self.revisionBoundary.dropLast()) + [Self.stat(movedFile)]
        let responses = [
            [Self.revisions([Self.oldRevision], metadata: movedFile)],
            [result, wrongAccount],
            [result, Self.profile, movedAncestorStep],
            [result] + movedFileStep
        ]
        let wire = Wire(Self.revisionVisit + responses.flatMap { Self.revisionBoundary + $0 })
        let session = try Self.session(wire)
        let visit = try await Self.openRevisionVisit(session)
        for _ in 0..<4 {
            await #expect(throws: PCloudRESTFailure.changed) { try await session.revisionHistory(for: "f51", in: visit) }
        }
        #expect(await wire.remaining == 0)
    }

    @Test func revisionSelectionRefusesReusedRevisionIDsAndRetiredOrOtherAccountPages() async throws {
        let original = Self.revisions([Self.oldRevision])
        let changed = Self.revisions([Self.oldRevision.replacingOccurrences(of: #""size":4"#, with: #""size":5"#)])
        let reopen = [
            Self.profile, Self.folder(40, Self.nested, children: Self.nestedFile),
            Self.folder(30, Self.child, children: Self.nested, foldersOnly: true)
        ]
        let wire = Wire(Self.revisionVisit + Self.historyRead(original) + Self.historyRead(changed) + reopen)
        let session = try Self.session(wire)
        let visit = try await Self.openRevisionVisit(session)
        let history = try await session.revisionHistory(for: "f51", in: visit)
        await #expect(throws: PCloudRESTFailure.changed) { try await session.checkRevision(91, from: history, in: visit) }

        let current = try await session.reopen(visit.location, from: visit)
        #expect(current.location == visit.location && current.id != visit.id)
        await #expect(throws: PCloudRESTFailure.changed) { try await session.checkRevision(91, from: history, in: current) }
        #expect(await wire.remaining == 0)

        let otherWire = Wire([
            .init("/userinfo", #"{"result":0,"userid":8}"#), Self.folder(0, Self.root, children: Self.child)
        ], host: "api.pcloud.com")
        let otherSession = try Self.session(otherWire, region: .unitedStates, userID: 8)
        let otherPage = try await otherSession.openRoot()
        await #expect(throws: PCloudRESTFailure.changed) { try await otherSession.checkRevision(91, from: history, in: otherPage) }
        #expect(await otherWire.remaining == 0)
    }

    enum RevisionBytes: CaseIterable, Sendable { case verified, latestBytes, checksumOnlyForCurrent, changedChecksum }

    @Test(arguments: RevisionBytes.allCases)
    func earlierTextRequiresTheExactRevisionRowAndIndependentlyCheckedBytes(_ result: RevisionBytes) async throws {
        let original = Self.revisions([Self.oldRevision, Self.newRevision])
        let selected = Self.revisionSHA1(Self.oldSHA1)
        let script: [Step] = switch result {
        case .verified:
            Self.historyRead(selected) + [Self.revisionLink, Self.revisionBody("old\n")] + Self.historyRead(selected)
        case .latestBytes:
            Self.historyRead(selected) + [Self.revisionLink, Self.revisionBody("new\n")]
        case .checksumOnlyForCurrent:
            Self.historyRead(Self.revisionSHA1(nil))
        case .changedChecksum:
            Self.historyRead(selected) + [Self.revisionLink, Self.revisionBody("old\n")]
                + Self.historyRead(Self.revisionSHA1("389cc6b7ae5a659383eab5dfc253764eccf84732"))
        }
        let wire = Wire(Self.revisionVisit + Self.historyRead(original) + script)
        let session = try Self.session(wire)
        let visited = try await Self.openRevisionVisit(session)
        let history = try await session.revisionHistory(for: "f51", in: visited)
        await #expect(throws: PCloudRESTFailure.changed) {
            try await session.readRevisionText(91, from: history, in: visited) { false }
        }
        switch result {
        case .verified:
            let text = try await session.readRevisionText(91, from: history, in: visited) { true }
            #expect(text.encoded == Data("old\n".utf8))
        case .latestBytes:
            await #expect(throws: PCloudRESTFailure.unexpectedReply) {
                try await session.readRevisionText(91, from: history, in: visited) { true }
            }
        case .checksumOnlyForCurrent:
            await #expect(throws: PCloudRESTRevisionTextFailure.checksumUnavailable) {
                try await session.readRevisionText(91, from: history, in: visited) { true }
            }
        case .changedChecksum:
            await #expect(throws: PCloudRESTFailure.changed) {
                try await session.readRevisionText(91, from: history, in: visited) { true }
            }
        }
        #expect(await wire.remaining == 0)
    }

    @Test func earlierDownloadPublishesCheckedBinaryBytesAndSupportsColdUndo() async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let target = area.appendingPathComponent("Earlier.bin")
        let journal = area.appendingPathComponent("history", isDirectory: true)
        let operations = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let bytes = Data([0, 255, 1, 2])
        let checksum = Insecure.SHA1.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let catalogue = Self.revisionSHA1(checksum)
        let body = Step("/fixture/revision", bytes, contentHost: "c63.pcloud.com")
        let wire = Wire(Self.revisionVisit + Self.historyRead(Self.revisions([Self.oldRevision]))
            + Self.historyRead(catalogue) + [Self.revisionLink, body] + Self.historyRead(catalogue))
        let session = try Self.session(wire)
        let page = try await Self.openRevisionVisit(session)
        let history = try await session.revisionHistory(for: "f51", in: page)
        await #expect(throws: PCloudRESTFailure.changed) {
            try await session.prepareRevisionDownload(91, from: history, in: page, to: target,
                using: operations, chosenCloudRoots: [], retaining: true) { false }
        }
        let occupied = area.appendingPathComponent("Occupied.bin")
        let occupant = Data("Generated occupant".utf8)
        try occupant.write(to: occupied, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareRevisionDownload(91, from: history, in: page, to: occupied,
                using: operations, chosenCloudRoots: [], retaining: true) { true }
        }
        let plan = try await session.prepareRevisionDownload(91, from: history, in: page, to: target,
            using: operations, chosenCloudRoots: [], retaining: true) { true }
        let retained = try Data(contentsOf: occupied)
        #expect(!FileManager.default.fileExists(atPath: target.path) && retained == occupant)
        let result = await operations.performReceivedFile(plan)
        let published = try Data(contentsOf: target)
        #expect(result.result.disposition == .succeeded && published == bytes)
        #expect(try target.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let record = try #require(result.recordID)
        #expect(await cold.undo(recordID: record).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(await wire.remaining == 0)
    }

    @Test func revisionHistoryRejectsMalformedOrOversizedResponses() async throws {
        let malformed = [
            Self.historyStep(#"{"result":0,"revisions":[]}"#),
            Self.historyStep(#"{"result":0,"metadata":\#(Self.nestedFile)}"#),
            Self.revisions([Self.oldRevision, Self.oldRevision]),
            Self.revisions([Self.oldRevision.replacingOccurrences(of: #""revisionid":91"#, with: #""revisionid":0"#)]),
            Self.revisions([Self.oldRevision.replacingOccurrences(of: "18446744073709551615", with: "18446744073709551616")]),
            Self.revisions([Self.oldRevision.replacingOccurrences(of: "18446744073709551615", with: "007")]),
            Self.revisions([Self.oldRevision.replacingOccurrences(of: "Wed, 18 Sep 2013 07:31:46 +0000", with: #"\n"#)])
        ]
        let tooMany = Self.revisions(Array(repeating: Self.oldRevision, count: 129))
        let tooLong = Self.historyStep(String(repeating: "x", count: (192 << 10) + 1))
        let wire = Wire(Self.revisionVisit + (malformed + [tooMany, tooLong]).flatMap { Self.revisionBoundary + [$0] })
        let session = try Self.session(wire)
        let visit = try await Self.openRevisionVisit(session)
        for _ in malformed {
            await #expect(throws: PCloudRESTFailure.unexpectedReply) {
                try await session.revisionHistory(for: "f51", in: visit)
            }
        }
        for _ in 0..<2 {
            await #expect(throws: PCloudRESTFailure.responseLimit) { try await session.revisionHistory(for: "f51", in: visit) }
        }
        #expect(await wire.remaining == 0)
    }

    @Test func revisionHistoryDistinguishesAnEmptyCatalogueFromAccessDenial() async throws {
        let denied = Self.historyStep(#"{"result":2003}"#)
        let wire = Wire(Self.revisionVisit + Self.historyRead(Self.revisions([])) + Self.revisionBoundary + [denied])
        let session = try Self.session(wire)
        let visit = try await Self.openRevisionVisit(session)
        let history = try await session.revisionHistory(for: "f51", in: visit)
        #expect(history.revisions.isEmpty)
        await #expect(throws: PCloudRESTFailure.changed) { try await session.checkRevision(91, from: history, in: visit) }
        await #expect(throws: PCloudRESTFailure.accessDenied) { try await session.revisionHistory(for: "f51", in: visit) }
        #expect(await wire.remaining == 0)
    }
}

private extension PCloudRESTReadTests {
    static let token = "generated-pcloud-metadata-token"
    static let profile = Step("/userinfo", #"{"result":0,"userid":7}"#)
    static let root = #"{"folderid":0,"id":"d0","name":"/","isfolder":true,"ismine":true,"isshared":false,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
    static let child = #"{"folderid":30,"id":"d30","parentfolderid":0,"name":"Notes","isfolder":true,"ismine":true,"isshared":false,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
    static let file = #"{"fileid":51,"id":"f51","parentfolderid":30,"name":"Note.txt","isfolder":false,"ismine":true,"isshared":false,"size":12,"hash":10681749967730527559,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
    private static let deletedFile = file.replacingOccurrences(of: #""parentfolderid":30"#,
        with: #""parentfolderid":0,"origparentfolderid":30,"isdeleted":true"#)

    private static func trashRows(_ rows: String) -> Step {
        let metadata = String(root.dropLast()) + #","isdeleted":true,"contents":[\#(rows)]}"#
        return .init("/trash_list", #"{"result":0,"metadata":\#(metadata)}"#, query: [.init(name: "folderid", value: "0")])
    }

    private static func restoreProposal(_ row: String, parent: String) -> Step {
        .init("/trash_restorepath", #"{"result":0,"metadata":\#(row),"destination":\#(parent)}"#,
            query: [.init(name: "fileid", value: "51")])
    }


    static let nested = #"{"folderid":40,"id":"d40","parentfolderid":30,"name":"Subfolder","isfolder":true,"ismine":true,"isshared":false,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
    static let nestedFile = file.replacingOccurrences(of: #""parentfolderid":30"#, with: #""parentfolderid":40"#)
    static let oldRevision = #"{"revisionid":91,"size":4,"hash":"18446744073709551615","created":"Wed, 18 Sep 2013 07:31:46 +0000"}"#
    static let oldRevisionAsNumber = oldRevision.replacingOccurrences(of: #""18446744073709551615""#, with: "18446744073709551615")
    static let newRevision = #"{"revisionid":94,"size":7,"hash":10681749967730527559,"created":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
    static let oldSHA1 = "281bac2b704617e807850e07e54bae3469f6a2e7"
    static let revisionLink = Step("/getfilelink",
        #"{"result":0,"hosts":["c63.pcloud.com"],"path":"/fixture/revision","expires":"Thu, 05 Oct 2090 09:00:00 +0000"}"#,
        query: [.init(name: "fileid", value: "51"), .init(name: "revisionid", value: "91"),
                .init(name: "forcedownload", value: "1"), .init(name: "skipfilename", value: "1")])
    static let revisionVisit = [
        profile, folder(0, root, children: child),
        profile, folder(30, child, children: nested),
        profile, folder(40, nested, children: nestedFile), folder(30, child, children: nested, foldersOnly: true)
    ]
    static let revisionBoundary = [
        profile, folder(30, child, children: nested, foldersOnly: true),
        folder(40, nested, children: nestedFile), stat(nestedFile)
    ]

    static func revisions(_ rows: [String], metadata: String = nestedFile) -> Step {
        historyStep(#"{"result":0,"metadata":\#(metadata),"revisions":[\#(rows.joined(separator: ","))]}"#)
    }

    static func historyStep(_ body: String) -> Step {
        .init("/listrevisions", body, query: [.init(name: "fileid", value: "51")])
    }

    static func revisionSHA1(_ checksum: String?) -> Step {
        let row = checksum.map { String(oldRevision.dropLast()) + #","sha1":"\#($0)"}"# } ?? oldRevision
        return .init("/listrevisions", #"{"result":0,"metadata":\#(nestedFile),"sha1":"\#(oldSHA1)","revisions":[\#(row),\#(newRevision)]}"#,
                     query: [.init(name: "fileid", value: "51"), .init(name: "showchecksums", value: "1")])
    }

    static func revisionBody(_ body: String) -> Step {
        .init("/fixture/revision", body, contentHost: "c63.pcloud.com")
    }

    static func historyRead(_ catalogue: Step) -> [Step] {
        revisionBoundary + [catalogue] + revisionBoundary
    }

    static func openRevisionVisit(_ session: PCloudRESTSession) async throws -> PCloudRESTFolderPage {
        let root = try await session.openRoot()
        let parent = try await session.openFolder("d30", in: root)
        return try await session.openFolder("d40", in: parent)
    }

    static func folder(_ id: UInt64, _ metadata: String, children: String, foldersOnly: Bool = false, ownedOnly: Bool = true) -> Step {
        let body = String(metadata.dropLast()) + #","contents":[\#(children)]}"#
        var query = [URLQueryItem(name: "folderid", value: String(id))]
        if ownedOnly { query.append(.init(name: "noshares", value: "1")) }
        if foldersOnly { query.append(.init(name: "nofiles", value: "1")) }
        return .init("/listfolder", #"{"result":0,"metadata":\#(body)}"#, query: query)
    }

    static func stat(_ item: String) -> Step {
        .init("/stat", #"{"result":0,"metadata":\#(item)}"#, query: [.init(name: "fileid", value: "51")])
    }

    static func session(_ wire: Wire, region: PCloudRESTRegion = .europe, userID: UInt64 = 7) throws -> PCloudRESTSession {
        try PCloudRESTSession(region: region, oauthUserID: userID, accessToken: token,
                                 generatedRequest: { try await wire.send($0, limit: $1) })
    }

    struct Step: Sendable {
        let path: String
        let body: Data
        let query: [URLQueryItem]
        let status: Int
        let contentHost: String?

        init(_ path: String, _ body: String, query: [URLQueryItem] = [], status: Int = 200, contentHost: String? = nil) {
            self.init(path, Data(body.utf8), query: query, status: status, contentHost: contentHost)
        }

        init(_ path: String, _ body: Data, query: [URLQueryItem] = [], status: Int = 200, contentHost: String? = nil) {
            self.path = path
            self.body = body
            self.query = query
            self.status = status
            self.contentHost = contentHost
        }
    }

    actor Wire {
        private var steps: [Step]
        private let host: String
        var remaining: Int { steps.count }

        init(_ steps: [Step], host: String = "eapi.pcloud.com") {
            self.steps = steps
            self.host = host
        }

        func send(_ request: URLRequest, limit: Int) throws -> (Int, Data) {
            let next = try #require(steps.first)
            steps.removeFirst()
            let address = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            #expect(address.scheme == "https" && address.host == (next.contentHost ?? host) && address.path == next.path)
            #expect((address.queryItems ?? []) == next.query)
            #expect(request.httpMethod == "GET" && request.httpBody == nil && limit > 0)
            if next.path == "/listrevisions" {
                #expect(limit == (192 << 10))
            }
            if next.contentHost != nil {
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil && request.value(forHTTPHeaderField: "Cookie") == nil)
                #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" && limit == 4)
            } else {
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + PCloudRESTReadTests.token)
            }
            return (next.status, next.body)
        }
    }
}
#endif
