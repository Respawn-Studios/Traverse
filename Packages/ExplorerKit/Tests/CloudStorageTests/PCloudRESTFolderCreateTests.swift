import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Synchronization
import Testing

#if DEBUG
@Suite struct PCloudRESTFolderCreateTests {
    @Test(arguments: [false, true])
    func oneCreateUsesExactParentNameAndReadbackBeforeCompletion(loseFocus: Bool) async throws {
        let focused = LockedBox(true)
        let fixture = try Fixture {
            if loseFocus { focused.withLock { $0 = false } }
        }
        defer { fixture.remove() }
        let (session, page, offer) = try await fixture.prepare()
        let result = try await session.createFolder(offer, in: page, history: fixture.history) { focused.withLock { $0 } }
        guard case .verified(let folder, let pending) = result else { Issue.record("The new folder was not verified"); return }
        #expect(pending == nil)
        #expect(folder.folderID == 47 && folder.parentFolderID == 30 && folder.name == Fixture.name)
        #expect(await fixture.wire.posts == 1)
        #expect(await fixture.wire.hadExactIntentAtPost)
        #expect(await fixture.wire.readReturnedID)
        #expect(try await session.pendingFolderCreations(in: page, history: fixture.history).isEmpty)
        await #expect(throws: PCloudRESTFolderCreateFailure.changed) {
            try await session.createFolder(offer, in: page, history: fixture.history) { true }
        }
        #expect(await fixture.wire.posts == 1)
    }

    @Test func aReadOnlyGrantAndVisibleCrossTypeConflictCannotPrepare() async throws {
        let fixture = try Fixture(mode: .existingFile)
        defer { fixture.remove() }
        let (reader, root) = try await fixture.connect(allowingCreation: false)
        await #expect(throws: PCloudRESTFolderCreateFailure.unavailable) {
            try await reader.prepareFolderCreation(named: Fixture.name, in: root)
        }
        let (writer, page) = try await fixture.openFolder()
        await #expect(throws: PCloudRESTFolderCreateFailure.invalidName) {
            try await writer.prepareFolderCreation(named: "invalid\\separator", in: page)
        }
        await #expect(throws: PCloudRESTFolderCreateFailure.nameInUse) {
            try await writer.prepareFolderCreation(named: Fixture.name, in: page)
        }
        #expect(await fixture.wire.posts == 0)
    }

    @Test func typedConflictIsAcknowledgedButGenericHTTPConflictIsNot() async throws {
        let fixture = try Fixture(mode: .conflict)
        defer { fixture.remove() }
        let (session, page, offer) = try await fixture.prepare()
        let result = try await session.createFolder(offer, in: page, history: fixture.history) { true }
        guard case .nameInUse(let pending) = result else { Issue.record("Typed conflict was not reported"); return }
        #expect(pending == nil)
        #expect(await fixture.wire.posts == 1)
        #expect(await fixture.wire.readReturnedID == false)
        #expect(try await session.pendingFolderCreations(in: page, history: fixture.history).isEmpty)
    }

    enum Mode: Equatable, Sendable {
        case normal, existingFile, conflict, ambiguousConflict, lateFile, wrongReturnedID, lost, stopBefore, stopAfter
    }

    @Test(arguments: [Mode.ambiguousConflict, .lateFile, .wrongReturnedID, .lost])
    func ambiguousCreationOnlyPermitsColdCurrentNameObservation(_ mode: Mode) async throws {
        let fixture = try Fixture(mode: mode)
        defer { fixture.remove() }
        let (writer, page, offer) = try await fixture.prepare()
        let result = try await writer.createFolder(offer, in: page, history: fixture.history) { true }
        guard case .needsReview(let warm) = result else { Issue.record("Uncertain result escaped review"); return }
        await writer.disconnect()
        let (reader, root) = try await fixture.connect(allowingCreation: false)
        let records = try await reader.pendingFolderCreations(in: root, history: fixture.history)
        let pending = try #require(records.first)
        #expect(records.map(\.id) == [warm.id])
        let state = try await reader.checkFolderCreation(pending, in: root, history: fixture.history)
        #expect(state == (mode == .ambiguousConflict ? .nameNotObserved : .namePresent))
        let (another, anotherRoot) = try await fixture.connect(allowingCreation: false, user: 8)
        #expect(try await another.pendingFolderCreations(in: anotherRoot, history: fixture.history).isEmpty)
        let beforeForget = await fixture.wire.requests
        await #expect(throws: PCloudRESTFolderCreateFailure.changed) {
            try await another.forgetFolderCreation(pending, in: anotherRoot, history: fixture.history) { true }
        }
        try await reader.forgetFolderCreation(pending, in: root, history: fixture.history) { true }
        #expect(await fixture.wire.requests == beforeForget)
        #expect(await fixture.wire.posts == 1)
    }

    @Test(arguments: [Mode.stopBefore, .stopAfter])
    func stopDrainsAcrossSubmissionAndColdReviewNeverRepeatsIt(_ mode: Mode) async throws {
        let fixture = try Fixture(mode: mode)
        defer { fixture.remove() }
        let (writer, page, offer) = try await fixture.prepare()
        let worker = Task {
            try await writer.createFolder(offer, in: page, history: fixture.history) { true }
        }
        do {
            try await fixture.waitForHold()
            worker.cancel()
            switch (mode, try await worker.value) {
            case (.stopBefore, .notSubmitted), (.stopAfter, .needsReview): break
            default: Issue.record("Stop reported the wrong creation state")
            }
        } catch {
            worker.cancel()
            _ = await worker.result
            throw error
        }
        let (cold, root) = try await fixture.connect(allowingCreation: false)
        let records = try await cold.pendingFolderCreations(in: root, history: fixture.history)
        if mode == .stopBefore {
            #expect(records.isEmpty)
        } else {
            let record = try #require(records.first)
            #expect(try await cold.checkFolderCreation(record, in: root, history: fixture.history) == .namePresent)
        }
        #expect(await fixture.wire.posts == (mode == .stopBefore ? 0 : 1))
    }

    @Test func anUnsettledNameStopsASecondSubmissionEvenIfStillAbsent() async throws {
        let fixture = try Fixture(mode: .ambiguousConflict)
        defer { fixture.remove() }
        let (first, page, offer) = try await fixture.prepare()
        guard case .needsReview = try await first.createFolder(offer, in: page, history: fixture.history, confirming: { true })
        else { Issue.record("The first attempt should have left an intent"); return }
        let (other, refreshed, next) = try await fixture.prepare()
        await #expect(throws: PCloudRESTFolderCreateFailure.awaitingReview) {
            try await other.createFolder(next, in: refreshed, history: fixture.history) { true }
        }
        #expect(await fixture.wire.posts == 1)
    }
}

private extension PCloudRESTFolderCreateTests {
    struct Fixture {
        static let name = "Q+R & Notes"
        static let token = "generated-pcloud-create-token"
        static let otherToken = "generated-pcloud-other-token"
        let directory: URL
        let history: PCloudRESTFolderCreateHistory
        let wire: Wire

        init(mode: Mode = .normal, onAcknowledgement: (@Sendable () -> Void)? = nil) throws {
            let root = try LocalStorageTestFixtures.directory()
            directory = root
            history = .init(stateDirectory: root)
            wire = .init(directory: root, mode: mode, onAcknowledgement: onAcknowledgement)
        }

        func remove() { try? FileManager.default.removeItem(at: directory) }

        func connect(allowingCreation: Bool = true, user: UInt64 = 7) async throws
            -> (PCloudRESTSession, PCloudRESTFolderPage) {
            let session = try PCloudRESTSession(region: .europe, oauthUserID: user,
                accessToken: user == 7 ? Self.token : Self.otherToken, allowingFolderCreation: allowingCreation,
                generatedRequest: { [wire] in try await wire.send($0, limit: $1) })
            return (session, try await session.openRoot())
        }

        func openFolder() async throws -> (PCloudRESTSession, PCloudRESTFolderPage) {
            let (session, root) = try await connect()
            return (session, try await session.openFolder("d30", in: root))
        }

        func prepare() async throws -> (PCloudRESTSession, PCloudRESTFolderPage, PCloudRESTFolderCreateOffer) {
            let (session, page) = try await openFolder()
            return (session, page, try await session.prepareFolderCreation(named: Self.name, in: page))
        }

        func waitForHold() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !(await wire.holding) {
                guard ContinuousClock.now < deadline else { throw PCloudRESTFailure.unexpectedReply }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    actor Wire {
        let directory: URL
        let mode: Mode
        private let onAcknowledgement: (@Sendable () -> Void)?
        private var created = false
        private var parentChecks = 0
        private(set) var requests = 0, posts = 0
        private(set) var holding = false, hadExactIntentAtPost = false, readReturnedID = false

        init(directory: URL, mode: Mode, onAcknowledgement: (@Sendable () -> Void)?) {
            self.directory = directory
            self.mode = mode
            self.onAcknowledgement = onAcknowledgement
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            let address = try #require(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
            let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
            #expect(address.scheme == "https" && address.host == "eapi.pcloud.com")
            #expect(auth == "Bearer " + Fixture.token || auth == "Bearer " + Fixture.otherToken)
            requests += 1
            if request.httpMethod == "POST" { return try await post(request, address: address, limit: limit) }
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            if address.path == "/userinfo" {
                let user = auth == "Bearer " + Fixture.token ? 7 : 8
                return (200, Data(#"{"result":0,"userid":\#(user)}"#.utf8))
            }
            guard address.path == "/listfolder" else { throw PCloudRESTFailure.unexpectedReply }
            let arguments = address.queryItems ?? []
            let folderID = try #require(arguments.first(where: { $0.name == "folderid" })?.value)
            let ownedOnly = arguments.contains(.init(name: "noshares", value: "1"))
            #expect(arguments.count == (ownedOnly ? 2 : 1))
            switch folderID {
            case "0": return folder(Self.root, children: [Self.parent])
            case "30":
                if !ownedOnly {
                    parentChecks += 1
                    if mode == .stopBefore && parentChecks == 2 { try await hold() }
                }
                var rows: [String] = created ? [Self.createdFolder] : []
                if mode == .existingFile || (mode == .lateFile && created) { rows.append(Self.collidingFile) }
                return folder(Self.parent, children: rows)
            case "47":
                guard created else { throw PCloudRESTFailure.changed }
                readReturnedID = true
                return folder(Self.createdFolder, children: [])
            case "48":
                return folder(Self.createdFolder, children: [])
            default: throw PCloudRESTFailure.unexpectedReply
            }
        }

        private func post(_ request: URLRequest, address: URLComponents, limit: Int) async throws -> (Int, Data) {
            #expect(address.path == "/createfolder" && address.queryItems == nil && limit == (32 << 10))
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
            #expect(request.httpBody == Data("folderid=30&name=Q%2BR%20%26%20Notes".utf8))
            let custody = directory.appendingPathComponent("pcloud-folder-creates", isDirectory: true)
            let records = try FileManager.default.contentsOfDirectory(at: custody, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasSuffix(".json") }
            #expect(records.count == 1)
            let receipt = try #require(records.first)
            let intent = try JSONDecoder().decode(PCloudFolderCreateIntent.self, from: Data(contentsOf: receipt))
            hadExactIntentAtPost = intent.parent.id == 30 && intent.parent.parentID == 0 && intent.name == Fixture.name
                && intent.account == PCloudFolderCreationRules.account(region: .europe, userID: 7)
            posts += 1
            if mode == .conflict { return (200, Data(#"{"result":2004,"error":"name in use"}"#.utf8)) }
            if mode == .ambiguousConflict { return (409, Data(#"{"result":5000}"#.utf8)) }
            created = true
            if mode == .lost { throw PCloudRESTFailure.unavailable }
            if mode == .stopAfter { try await hold() }
            let item = mode == .wrongReturnedID
                ? Self.createdFolder.replacingOccurrences(of: #""folderid":47,"id":"d47""#, with: #""folderid":48,"id":"d48""#)
                : Self.createdFolder
            onAcknowledgement?()
            return packet(item)
        }

        private static let root = #"{"folderid":0,"id":"d0","name":"/","isfolder":true,"ismine":true,"isshared":false,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
        private static let parent = #"{"folderid":30,"id":"d30","parentfolderid":0,"name":"Private","isfolder":true,"ismine":true,"isshared":false,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
        private static let createdFolder = #"{"folderid":47,"id":"d47","parentfolderid":30,"name":"Q+R & Notes","isfolder":true,"ismine":true,"isshared":false,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#
        private static let collidingFile = #"{"fileid":79,"id":"f79","parentfolderid":30,"name":"Q+R & Notes","isfolder":false,"ismine":true,"isshared":false,"size":12,"hash":197,"modified":"Thu, 19 Sep 2013 07:31:46 +0000"}"#

        private func folder(_ metadata: String, children: [String]) -> (Int, Data) {
            let rows = children.joined(separator: ",")
            return packet(String(metadata.dropLast()) + #","contents":[\#(rows)]}"#)
        }

        private func packet(_ metadata: String) -> (Int, Data) {
            (200, Data(#"{"result":0,"metadata":\#(metadata)}"#.utf8))
        }

        private func hold() async throws {
            holding = true
            try await Task.sleep(for: .seconds(10))
        }
    }
}
#endif
