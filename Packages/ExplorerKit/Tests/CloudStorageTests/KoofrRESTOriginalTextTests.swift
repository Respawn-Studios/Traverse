import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Synchronization
import Testing

#if DEBUG
@Suite struct KoofrRESTOriginalTextTests {
    @Test(arguments: [Wire.Disposition.verified, .conflict, .lostReply])
    func savesTheCheckedRevisionOnceAndRetainsOnlyUncertainty(_ disposition: Wire.Disposition) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let wire = Wire(disposition, profile: profile)
        let session = try Self.session(wire)
        let shown = try await session.openRoot()
        let draft = try await Self.openDraft(in: session, page: shown)
        #expect(shown.canOfferOriginalTextSave && draft.canSaveOriginal && !shown.canOfferFileCopies)

        let contents = try TextDocumentValue.original(Wire.edited)
        let result = try await session.saveOriginalText(contents, of: draft, in: shown, history: history) { true }
        #expect(result == disposition.expected)
        let (submissions, backedUp) = await (wire.submissions, wire.backupExistedAtSubmission)
        #expect(submissions == 1 && backedUp)
        let entries = try await session.pendingOriginalTextSaves(in: shown, history: history)
        if disposition == .conflict {
            #expect(await wire.currentBytes == Wire.competing && entries.isEmpty)
        } else {
            #expect(await wire.currentBytes == Wire.edited)
        }
        if disposition != .lostReply {
            #expect(entries.isEmpty)
        } else {
            let review = try #require(entries.first)
            let refreshed = try await session.refresh(shown)
            let newDraft = try await Self.openDraft(in: session, page: refreshed)
            await #expect(throws: KoofrRESTOriginalTextFailure.awaitingReview) {
                try await session.saveOriginalText(try TextDocumentValue.original(Wire.competing), of: newDraft,
                    in: refreshed, history: history) { true }
            }
            await session.disconnect()
            try await verifyColdReview(review, wire: wire, profile: profile)
        }
        #expect(await wire.submissions == 1)
    }

    private func verifyColdReview(_ review: KoofrRESTOriginalTextReview, wire: Wire, profile: URL) async throws {
        let store = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let otherWire = Wire(.verified, profile: profile, account: "another-user")
        let other = try Self.session(otherWire, allowingSave: false)
        let otherPage = try await other.openRoot()
        #expect(try await other.pendingOriginalTextSaves(in: otherPage, history: store).isEmpty)
        await #expect(throws: KoofrRESTOriginalTextFailure.changed) {
            try await other.originalTextBackup(review, in: otherPage, history: store)
        }
        await #expect(throws: KoofrRESTOriginalTextFailure.changed) {
            try await other.clearOriginalTextSave(review, in: otherPage, history: store) { true }
        }
        let (otherSubmissions, otherReads) = await (otherWire.submissions, otherWire.bodyReads)
        #expect(otherSubmissions == 0 && otherReads == 0)

        let reopened = try Self.session(wire, allowingSave: false)
        let page = try await reopened.openRoot()
        #expect(try await reopened.pendingOriginalTextSaves(in: page, history: store).map(\.id) == [review.id])
        #expect(try await reopened.originalTextBackup(review, in: page, history: store).encoded == Wire.original)
        #expect(try await reopened.checkOriginalTextSave(review, in: page, history: store) { true } == .matchesSavedText)
        try await reopened.clearOriginalTextSave(review, in: page, history: store) { true }
        #expect(try await reopened.pendingOriginalTextSaves(in: page, history: store).isEmpty)
    }

    @Test func aBrowseOnlyConnectionAndAnUnboundPathCannotSave() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let store = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let wire = Wire(.verified, profile: profile)
        let contents = try TextDocumentValue.original(Wire.edited)
        let readOnly = try Self.session(wire, allowingSave: false)
        let page = try await readOnly.openRoot()
        let readOnlyDraft = try await Self.openDraft(in: readOnly, page: page)
        #expect(!page.canOfferOriginalTextSave && !readOnlyDraft.canSaveOriginal)
        await #expect(throws: KoofrRESTOriginalTextFailure.unavailable) {
            try await readOnly.saveOriginalText(contents, of: readOnlyDraft, in: page, history: store) { true }
        }

        let writable = try Self.session(wire)
        let writablePage = try await writable.openRoot()
        let draft = try await Self.openDraft(in: writable, page: writablePage)
        await wire.omitNativePath()
        let before = await wire.bodyReads
        await #expect(throws: KoofrRESTFailure.changed) {
            try await writable.saveOriginalText(contents, of: draft, in: writablePage, history: store) { true }
        }
        let (submissions, bodyReads) = await (wire.submissions, wire.bodyReads)
        #expect(submissions == 0 && bodyReads == before)
        #expect(try await writable.pendingOriginalTextSaves(in: writablePage, history: store).isEmpty)
    }

    @Test func staleApprovalAndConsumedDraftNeverSubmit() async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let wire = Wire(.verified, profile: profile)
        let session = try Self.session(wire)
        let shown = try await session.openRoot()
        let draft = try await Self.openDraft(in: session, page: shown)
        let edited = try TextDocumentValue.original(Wire.edited)
        await #expect(throws: KoofrRESTFailure.changed) {
            try await session.saveOriginalText(edited, of: draft, in: shown, history: history) { false }
        }
        await #expect(throws: KoofrRESTOriginalTextFailure.changed) {
            try await session.saveOriginalText(edited, of: draft, in: shown, history: history) { true }
        }
        #expect(await wire.submissions == 0)
    }

    @Test(arguments: [false, true])
    func restoresSaveOnlyFromTheIndependentlyVerifiedRevision(_ competingRefresh: Bool) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let wire = Wire(.verified, profile: profile, allowingSecondSave: true, competingRefresh: competingRefresh)
        let session = try Self.session(wire)
        let shown = try await session.openRoot()
        let original = try await Self.openDraft(in: session, page: shown)
        let edited = try TextDocumentValue.original(Wire.edited)
        let saved = try await session.saveOriginalTextAdvancingDraft(edited, of: original, in: shown, history: history) { true }
        let refreshed = try #require(saved.refreshedPage)
        #expect(saved.outcome == .verified(localBackupRetained: false) && refreshed.id != shown.id)
        #expect(await wire.submissions == 1)
        #expect(try await session.pendingOriginalTextSaves(in: refreshed, history: history).isEmpty)

        let nextEdit = try TextDocumentValue.original(Wire.editedAgain)
        await #expect(throws: KoofrRESTOriginalTextFailure.changed) {
            try await session.saveOriginalTextAdvancingDraft(nextEdit, of: original, in: refreshed, history: history) { true }
        }
        if competingRefresh {
            let current = await wire.currentBytes
            #expect(saved.nextDraft == nil && current == Wire.competing)
            return
        }
        let draft = try #require(saved.nextDraft)
        #expect(draft.canSaveOriginal && refreshed.showsOriginal(for: draft) && draft.contents.encoded == Wire.edited)
        let resaved = try await session.saveOriginalTextAdvancingDraft(nextEdit, of: draft, in: refreshed, history: history) { true }
        #expect(resaved.outcome == .verified(localBackupRetained: false))
        #expect(resaved.nextDraft?.contents.encoded == Wire.editedAgain)
        let (writes, bytes) = await (wire.submissions, wire.currentBytes)
        #expect(writes == 2 && bytes == Wire.editedAgain)
    }

    enum ConcurrentDrafts: CaseIterable, Sendable {
        case root, unchangedFolder, changedSecondRevision, changedFolder

        var inFolder: Bool { self == .unchangedFolder || self == .changedFolder }
        var maySaveSecond: Bool { self == .root || self == .unchangedFolder }
    }

    @Test(arguments: ConcurrentDrafts.allCases)
    func eachOpenDraftKeepsItsOwnCheckedRevision(_ mode: ConcurrentDrafts) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let wire = Wire(.verified, profile: profile, inFolder: mode.inFolder, concurrentDrafts: mode)
        let session = try Self.session(wire, allowingFolderSave: mode.inFolder)
        let root = try await session.openRoot()
        let shown: KoofrRESTFolderPage
        if mode.inFolder {
            let folder = try #require(root.items.first { $0.isFolder })
            shown = try await session.openFolder(folder.id, in: root)
        } else { shown = root }
        let first = try #require(shown.items.first { $0.name == Wire.fileName })
        let other = try #require(shown.items.first { $0.name == Wire.secondName })
        let replaced = try await session.readEditorDraft(id: first.id, in: shown) { true }
        let second = try await session.readEditorDraft(id: other.id, in: shown) { true }
        try await session.validateOriginalTextDraftForSave(replaced, in: shown)
        try await session.validateOriginalTextDraftForSave(second, in: shown)
        let latest = try await session.readEditorDraft(id: first.id, in: shown) { true }
        await #expect(throws: KoofrRESTOriginalTextFailure.changed) {
            try await session.validateOriginalTextDraftForSave(replaced, in: shown)
        }
        try await session.validateOriginalTextDraftForSave(second, in: shown)

        let edit = try TextDocumentValue.original(Wire.edited)
        let firstSave = try await session.saveOriginalTextAdvancingDraft(edit, of: latest, in: shown, history: history) { true }
        let fresh = try #require(firstSave.refreshedPage)
        let successor = try #require(firstSave.nextDraft)
        #expect(fresh.id != shown.id && fresh.canSaveOriginal(from: successor) && !fresh.canSaveOriginal(from: latest))
        #expect(fresh.canSaveOriginal(from: second) == mode.maySaveSecond)
        if mode.maySaveSecond {
            try await session.validateOriginalTextDraftForSave(second, in: fresh)
            let otherText = try TextDocumentValue.original(Wire.secondEdited)
            let secondSave = try await session.saveOriginalTextAdvancingDraft(otherText, of: second, in: fresh, history: history) { true }
            let afterBoth = try #require(secondSave.refreshedPage)
            let secondSuccessor = try #require(secondSave.nextDraft)
            #expect(secondSave.outcome == .verified(localBackupRetained: false))
            #expect(afterBoth.canSaveOriginal(from: successor) && afterBoth.canSaveOriginal(from: secondSuccessor))
            try await session.validateOriginalTextDraftForSave(successor, in: afterBoth)
            let ordinaryRefresh = try await session.refresh(afterBoth)
            #expect(!ordinaryRefresh.canSaveOriginal(from: successor) && ordinaryRefresh.showsOriginal(for: successor))
            await #expect(throws: KoofrRESTOriginalTextFailure.changed) {
                try await session.validateOriginalTextDraftForSave(successor, in: ordinaryRefresh)
            }
        } else {
            let reads = await wire.bodyReads
            await #expect(throws: KoofrRESTOriginalTextFailure.changed) {
                try await session.saveOriginalTextAdvancingDraft(edit, of: second, in: fresh, history: history) { true }
            }
            #expect(await wire.bodyReads == reads)
        }
        #expect(await wire.submissions == (mode.maySaveSecond ? 2 : 1))
        #expect(await wire.currentBytes == Wire.edited)
        #expect(await wire.secondBytes == (mode.maySaveSecond ? Wire.secondEdited : Wire.secondOriginal))
    }

    enum SubmittedSave: CaseIterable, Sendable { case inactive, changed, stopped }

    @Test(arguments: SubmittedSave.allCases)
    func verifiesAnAcknowledgedSaveWithoutAdvancingAnInactiveDraft(_ state: SubmittedSave) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let active = LockedBox(true)
        let wire = Wire(.verified, profile: profile, changingBeforeReadback: state == .changed, afterAccepting: {
            active.withLock { $0 = false }
            if state == .stopped { try await Task.sleep(for: .seconds(10)) }
        })
        let session = try Self.session(wire)
        let shown = try await session.openRoot()
        let draft = try await Self.openDraft(in: session, page: shown)
        let contents = try TextDocumentValue.original(Wire.edited)
        let task = Task {
            try await session.saveOriginalTextAdvancingDraft(contents, of: draft, in: shown, history: history) { active.withLock { $0 } }
        }
        if state == .stopped {
            do { try await wire.waitForSubmission() }
            catch { task.cancel(); _ = await task.result; throw error }
            task.cancel()
        }
        let result = try await task.value
        let (writes, reads, backup) = await (wire.submissions, wire.bodyReads, wire.backupExistedAtSubmission)
        #expect(writes == 1 && reads == (state == .inactive ? 3 : 2) && backup)
        #expect(result.nextDraft == nil && result.refreshedPage == nil)
        #expect(result.outcome == (state == .inactive ? .verified(localBackupRetained: false) : .needsReview))
        let reviews = try await session.pendingOriginalTextSaves(in: shown, history: history)
        if state == .inactive {
            #expect(reviews.isEmpty)
        } else {
            let review = try #require(reviews.first)
            #expect(try await session.originalTextBackup(review, in: shown, history: history).encoded == Wire.original)
            let current = try await session.checkOriginalTextSave(review, in: shown, history: history) { true }
            #expect(current == (state == .changed ? .different : .matchesSavedText))
        }
        #expect(await wire.submissions == 1)
    }

    @Test(arguments: [Wire.Disposition.verified, .lostReply])
    func checksTheExactNestedOriginalAndKeepsItsOwnColdRecord(_ disposition: Wire.Disposition) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let wire = Wire(disposition, profile: profile, inFolder: true)
        let session = try Self.session(wire, allowingSave: false, allowingFolderSave: true)
        let root = try await session.openRoot()
        let folder = try #require(root.items.first { $0.isFolder })
        #expect(!root.canOfferOriginalTextSave)
        let child = try await session.openFolder(folder.id, in: root)
        let draft = try await Self.openDraft(in: session, page: child)
        #expect(child.canOfferOriginalTextSave && draft.canSaveOriginal && !child.canOfferNewFile)
        let result = try await session.saveOriginalTextAdvancingDraft(try TextDocumentValue.original(Wire.edited),
            of: draft, in: child, history: history) { true }
        #expect(result.outcome == disposition.expected && result.refreshedPage?.folderNames == (disposition == .verified ? [Wire.folderName] : nil))
        if disposition == .verified {
            #expect(result.nextDraft?.contents.encoded == Wire.edited)
        }

        let readOnly = try Self.session(wire, allowingSave: false)
        let reopened = try await readOnly.openRoot()
        let rootFile = try #require(reopened.items.first { !$0.isFolder })
        #expect(try await readOnly.readEditorDraft(id: rootFile.id, in: reopened) { true }.contents.encoded == Wire.shadow)
        let entries = try await readOnly.pendingOriginalTextSaves(in: reopened, history: history)
        if disposition == .lostReply {
            let review = try #require(entries.first)
            #expect(entries.count == 1 && review.intent.version == 2 && review.displayName.hasPrefix(Wire.folderName + " › "))
            #expect(try await readOnly.checkOriginalTextSave(review, in: reopened, history: history) { true } == .matchesSavedText)
            #expect(try await readOnly.originalTextBackup(review, in: reopened, history: history).encoded == Wire.original)
        } else { #expect(entries.isEmpty) }
        #expect(await wire.submissions == 1)
    }

    enum FolderSaveRefusal: CaseIterable, Sendable { case rootConsentOnly, pathMissing, changedParent }

    @Test(arguments: FolderSaveRefusal.allCases)
    func nestedSaveRequiresItsOwnConsentAndAnUnchangedCheckedParent(_ refusal: FolderSaveRefusal) async throws {
        let profile = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: profile) }
        let history = KoofrRESTOriginalTextHistory(stateDirectory: profile)
        let wire = Wire(.verified, profile: profile, inFolder: true)
        if refusal == .pathMissing { await wire.omitDirectoryPath() }
        let session = try Self.session(wire, allowingSave: true, allowingFolderSave: refusal != .rootConsentOnly)
        let root = try await session.openRoot()
        let folder = try #require(root.items.first { $0.isFolder })
        let page = try await session.openFolder(folder.id, in: root)
        let draft = try await Self.openDraft(in: session, page: page)
        let changedParent = refusal == .changedParent
        #expect(root.canOfferOriginalTextSave && draft.canSaveOriginal == changedParent)
        if changedParent { await wire.replaceDirectoryStamp() }
        await #expect(throws: changedParent ? KoofrRESTOriginalTextFailure.changed : .unavailable) {
            try await session.saveOriginalText(try TextDocumentValue.original(Wire.edited), of: draft, in: page, history: history) { true }
        }
        #expect(await wire.submissions == 0)
        #expect(try await session.pendingOriginalTextSaves(in: page, history: history).isEmpty)
    }

    private static func session(_ wire: Wire, allowingSave: Bool = true, allowingFolderSave: Bool = false) throws -> KoofrRESTSession {
        try KoofrRESTSession(email: Wire.email, appPassword: "generated-password", permittingOriginalTextSave: allowingSave,
            permittingOriginalTextSaveInFolders: allowingFolderSave,
            generatedDownloadRequest: { try await wire.send($0, limit: $1) })
    }

    private static func openDraft(in session: KoofrRESTSession, page: KoofrRESTFolderPage) async throws -> KoofrRESTEditorDraft {
        let item = try #require(page.items.first)
        return try await session.readEditorDraft(id: item.id, in: page) { true }
    }

    actor Wire {
        enum Disposition: Sendable {
            case verified, conflict, lostReply

            var expected: KoofrRESTOriginalTextOutcome {
                switch self {
                case .verified: .verified(localBackupRetained: false)
                case .conflict: .conflict(localBackupRetained: false)
                case .lostReply: .needsReview
                }
            }
        }

        static let email = "generated@example.test"
        static let original = Data("Checked initial text.\n".utf8)
        static let edited = Data("Generated edited text.\n".utf8)
        static let editedAgain = Data("The second edit from the same draft.\n".utf8)
        static let competing = Data("A different generated change.\n".utf8)
        static let shadow = Data("Same name at the storage root.\n".utf8)
        static let folderName = "Projects + 50%"
        static let fileName = "Original + Notes.txt"
        static let secondName = "Another file.txt"
        static let secondOriginal = Data("Independent original.\n".utf8)
        static let secondEdited = Data("Independent checked edit.\n".utf8)
        private static let root = "/api/v2/mounts/generated-primary"
        private let disposition: Disposition
        private let profile: URL
        private let account: String
        private let allowingSecondSave: Bool
        private let inFolder: Bool
        private let concurrentDrafts: ConcurrentDrafts?
        private let changingBeforeReadback: Bool
        private let afterAccepting: (@Sendable () async throws -> Void)?
        private var competingRefresh: Bool
        private var includePath = true
        private var includeDirectoryPath = true
        private var revision: Int64 = 10_000
        private var secondRevision: Int64 = 30_000
        private var folderStamp: Int64 = 20_000
        private(set) var currentBytes = original
        private(set) var secondBytes = secondOriginal
        private(set) var submissions = 0
        private(set) var bodyReads = 0
        private(set) var backupExistedAtSubmission = false

        init(_ disposition: Disposition, profile: URL, account: String = "generated-owner",
             allowingSecondSave: Bool = false, competingRefresh: Bool = false, inFolder: Bool = false,
             changingBeforeReadback: Bool = false, concurrentDrafts: ConcurrentDrafts? = nil,
             afterAccepting: (@Sendable () async throws -> Void)? = nil) {
            self.disposition = disposition
            self.profile = profile
            self.account = account
            self.allowingSecondSave = allowingSecondSave
            self.competingRefresh = competingRefresh
            self.inFolder = inFolder
            self.concurrentDrafts = concurrentDrafts
            self.changingBeforeReadback = changingBeforeReadback
            self.afterAccepting = afterAccepting
        }

        func omitNativePath() { includePath = false }
        func omitDirectoryPath() { includeDirectoryPath = false }
        func replaceDirectoryStamp() { folderStamp += 1 }

        func waitForSubmission() async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while submissions == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            guard submissions == 1 else { throw KoofrRESTFailure.unavailable }
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, [String: String], Data) {
            guard let url = request.url, url.scheme == "https", url.host == "app.koofr.net",
                  let address = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw KoofrRESTFailure.unexpectedReply }
            let query = address.queryItems ?? []
            if request.httpMethod == "POST" {
                let encodedPath = inFolder ? "%2FProjects%20%2B%2050%25" : "%2F"
                guard address.percentEncodedQuery?.hasPrefix("path=" + encodedPath + "&") == true
                else { throw KoofrRESTFailure.unexpectedReply }
                return try await submit(request, route: url.path, query: query, limit: limit)
            }
            guard request.httpMethod == "GET" else { throw KoofrRESTFailure.unexpectedReply }
            let mount = #"{"id":"generated-primary","type":"device","origin":"generated-native","owner":{"id":"\#(account)"},"isPrimary":true,"online":true,"isShared":false,"permissions":{"READ":true,"OWNER":true,"WRITE":true}}"#
            let path = query.first(where: { $0.name == "path" })?.value
            switch url.path {
            case "/api/v2/user" where query.isEmpty:
                return try reply(Data(#"{"id":"\#(account)","email":"\#(Self.email)"}"#.utf8), limit: limit)
            case "/api/v2/mounts" where query.isEmpty:
                return try reply(Data(#"{"mounts":[\#(mount)]}"#.utf8), limit: limit)
            case Self.root where query.isEmpty: return try reply(Data(mount.utf8), limit: limit)
            case Self.root + "/files/list" where inFolder && path == "/":
                return try reply(Data(#"{"files":[\#(folderMetadata),\#(shadowMetadata)]}"#.utf8), limit: limit)
            case Self.root + "/files/info" where inFolder && path == folderPath:
                return try reply(Data(folderMetadata.utf8), limit: limit)
            case Self.root + "/files/info" where inFolder && path == "/" + Self.fileName:
                return try reply(Data(shadowMetadata.utf8), limit: limit)
            case "/content" + Self.root + "/files/get" where inFolder && path == "/" + Self.fileName:
                bodyReads += 1
                return try reply(Self.shadow, limit: limit)
            case Self.root + "/files/list" where path == folderPath:
                if competingRefresh && submissions == 1 {
                    competingRefresh = false
                    revision += 1
                    currentBytes = Self.competing
                }
                let children = concurrentDrafts == nil ? metadata : metadata + "," + secondMetadata
                return try reply(Data(#"{"files":[\#(children)]}"#.utf8), limit: limit)
            case Self.root + "/files/info" where path == filePath:
                return try reply(Data(metadata.utf8), limit: limit)
            case Self.root + "/files/info" where concurrentDrafts != nil && path == secondPath:
                return try reply(Data(secondMetadata.utf8), limit: limit)
            case "/content" + Self.root + "/files/get" where path == filePath:
                bodyReads += 1
                return try reply(currentBytes, limit: limit)
            case "/content" + Self.root + "/files/get" where concurrentDrafts != nil && path == secondPath:
                bodyReads += 1
                return try reply(secondBytes, limit: limit)
            default: throw KoofrRESTFailure.unexpectedReply
            }
        }

        private var folderPath: String { inFolder ? "/" + Self.folderName : "/" }
        private var filePath: String { KoofrRESTPath.absolute(inFolder ? [Self.folderName, Self.fileName] : [Self.fileName]) }
        private var secondPath: String { KoofrRESTPath.absolute(inFolder ? [Self.folderName, Self.secondName] : [Self.secondName]) }
        private var folderMetadata: String {
            let location = includeDirectoryPath ? #","path":"\#(folderPath)""# : ""
            return #"{"name":"\#(Self.folderName)","type":"dir","modified":\#(folderStamp)\#(location)}"#
        }
        private var shadowMetadata: String { fileMetadata(Self.shadow, revision: 99, path: "/" + Self.fileName) }
        private var metadata: String {
            fileMetadata(currentBytes, revision: revision, path: includePath ? filePath : nil)
        }
        private var secondMetadata: String {
            fileMetadata(secondBytes, revision: secondRevision, path: secondPath, name: Self.secondName)
        }

        private func fileMetadata(_ data: Data, revision: Int64, path: String?, name: String = Wire.fileName) -> String {
            let location = path.map { #","path":"\#($0)""# } ?? ""
            return #"{"name":"\#(name)","type":"file","size":\#(data.count),"modified":\#(revision),"hash":"\#(KoofrRESTTextRevision.md5(of: data))"\#(location)}"#
        }

        private func submit(_ request: URLRequest, route: String, query: [URLQueryItem], limit: Int) async throws
            -> (Int, [String: String], Data) {
            let second = submissions == 1 && concurrentDrafts?.maySaveSecond == true
            guard submissions == 0 || allowingSecondSave && submissions == 1 || second else { throw KoofrRESTFailure.unexpectedReply }
            let edited = second ? Self.secondEdited : submissions == 0 ? Self.edited : Self.editedAgain
            let oldBytes = second ? secondBytes : currentBytes
            let oldRevision = second ? secondRevision : revision
            let name = second ? Self.secondName : Self.fileName
            let expected = ["path": folderPath, "filename": name, "autorename": "false", "overwrite": "false", "info": "true",
                "size": String(edited.count), "overwriteIfSize": String(oldBytes.count),
                "overwriteIfModified": String(oldRevision), "overwriteIfHash": KoofrRESTTextRevision.md5(of: oldBytes)]
            guard route == "/content/api/v2.1/mounts/generated-primary/files/put", query.count == expected.count,
                  query.allSatisfy({ expected[$0.name] == $0.value && expected[$0.name] != nil }),
                  Set(query.map(\.name)) == Set(expected.keys), request.httpBody == edited,
                  request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream"
            else { throw KoofrRESTFailure.unexpectedReply }
            let records = try FileManager.default.contentsOfDirectory(atPath: profile.appendingPathComponent("koofr-text-saves").path)
            backupExistedAtSubmission = records.contains { $0.hasPrefix("save-text-") && $0.hasSuffix(".json") }
            submissions += 1
            if second {
                secondBytes = edited
                secondRevision += 1
                return try reply(Data(secondMetadata.utf8), limit: limit)
            }
            revision += 1
            if inFolder, concurrentDrafts != .unchangedFolder { folderStamp += 1 }
            if concurrentDrafts == .changedSecondRevision { secondRevision += 1 }
            if disposition == .conflict {
                currentBytes = Self.competing
                return (409, [:], Data())
            }
            currentBytes = edited
            if disposition == .lostReply { throw KoofrRESTFailure.unavailable }
            let response = try reply(Data(metadata.utf8), limit: limit)
            if changingBeforeReadback {
                currentBytes = Self.competing
                revision += 1
            }
            try await afterAccepting?()
            return response
        }

        private func reply(_ data: Data, limit: Int) throws -> (Int, [String: String], Data) {
            guard data.count <= limit else { throw KoofrRESTFailure.responseLimit }
            return (200, ["Content-Length": String(data.count)], data)
        }
    }
}
#endif
