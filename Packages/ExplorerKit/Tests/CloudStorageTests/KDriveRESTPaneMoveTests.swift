import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Synchronization
import Testing

#if DEBUG
@Suite struct KDriveRESTPaneMoveTests {
    enum Scenario: CaseIterable, Sendable {
        case verified, occupied, conflict, noMoveRight, noCreateRight, changedHead, changedParent
        case lostReply, asynchronous, changedReadback, stopBeforeSend, stopAfterSend
    }

    @Test(arguments: Scenario.allCases)
    func checkedSameAccountMoveUsesOneConflictRefusingRequest(_ scenario: Scenario) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = KDriveRESTRenameHistory(stateDirectory: state)
        let focused = LockedBox(true)
        let wire = Wire(scenario, state: state) { focused.withLock { $0 = false } }
        let (sender, source) = try await open(wire, folder: 41, moving: true)
        let (receiver, target) = try await open(wire, folder: 42, creating: true)
        #expect(target.canReceiveFileMove(from: source))
        let work = Task {
            try await sender.moveFileToPane(51, in: source, to: receiver, in: target, history: history) { focused.withLock { $0 } }
        }
        if scenario == .stopBeforeSend || scenario == .stopAfterSend {
            do { try await wire.waitForHold() }
            catch { work.cancel(); _ = await work.result; throw error }
            work.cancel()
        }
        switch scenario {
        case .noMoveRight, .noCreateRight:
            await #expect(throws: KDriveRESTFailure.accessDenied) { try await work.value }
        case .changedHead, .changedParent:
            await #expect(throws: KDriveRESTFailure.changed) { try await work.value }
        default:
            let outcome = try await work.value
            switch scenario {
            case .verified: #expect(outcome == .verified(localRecordRetained: false))
            case .occupied, .conflict: #expect(outcome == .nameInUse(localRecordRetained: false))
            case .stopBeforeSend: #expect(outcome == .notSubmitted(localRecordRetained: false))
            default: #expect(outcome == .needsReview)
            }
        }

        let submitted = [.verified, .conflict, .lostReply, .asynchronous, .changedReadback, .stopAfterSend].contains(scenario)
        #expect(await wire.posts == (submitted ? 1 : 0))
        let pending = try await receiver.pendingRenames(in: target, history: history)
        guard [.lostReply, .asynchronous, .changedReadback, .stopAfterSend].contains(scenario) else {
            #expect(pending.isEmpty)
            return
        }
        let record = try #require(pending.first)
        #expect(pending.count == 1 && record.oldName == Wire.name && record.newName == Wire.name)
        #expect(record.folderName == "Source" && record.destinationFolderName == "Destination")
        if scenario == .asynchronous {
            await #expect(throws: KDriveRESTRenameFailure.awaitingReview) {
                try await sender.moveFileToPane(51, in: source, to: receiver, in: target, history: history) { true }
            }
            await #expect(throws: KDriveRESTRenameFailure.awaitingReview) {
                try await receiver.createEmptyFile(named: Wire.name, in: target, history: .init(stateDirectory: state)) { true }
            }
        }
        let (fresh, page) = try await open(wire, folder: 42)
        #expect(!page.canOfferFileMove && record.canCheck(in: page))
        let reviewed = try await fresh.checkRename(record, in: page, history: history) { true }
        let expected: KDriveRESTRenameState = switch scenario {
        case .asynchronous: .originalFolder
        case .changedReadback: .different
        default: .destinationFolder
        }
        #expect(reviewed == expected)
        #expect(try await fresh.pendingRenames(in: page, history: history).count == (expected == .destinationFolder ? 0 : 1))
        #expect(await wire.posts == 1)
    }

    @Test func refusesSameFolderWrongAccountAndUnpermittedSourceBeforeProviderWork() async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let wire = Wire(.verified, state: state) {}
        let history = KDriveRESTRenameHistory(stateDirectory: state)
        let (sender, source) = try await open(wire, folder: 41, moving: true)
        let (wrong, wrongFolder) = try await open(wire, folder: 42, token: Wire.otherToken, creating: true)
        let (same, sameFolder) = try await open(wire, folder: 41, creating: true)
        let (receiver, target) = try await open(wire, folder: 42, creating: true)
        let (disabled, disabledPage) = try await open(wire, folder: 41)
        #expect(!wrongFolder.canReceiveFileMove(from: source) && !sameFolder.canReceiveFileMove(from: source))
        #expect(!target.canReceiveFileMove(from: disabledPage))
        let before = await wire.requests
        for (session, page) in [(wrong, wrongFolder), (same, sameFolder)] {
            await #expect(throws: KDriveRESTFailure.unavailable) {
                try await sender.moveFileToPane(51, in: source, to: session, in: page, history: history) { true }
            }
        }
        await #expect(throws: KDriveRESTFailure.unavailable) {
            try await disabled.moveFileToPane(51, in: disabledPage, to: receiver, in: target, history: history) { true }
        }
        #expect(await wire.requests == before)
        #expect(try await sender.pendingRenames(in: source, history: history).isEmpty)
    }

    @Test func openingAnotherTabKeepsTheSourceAndPreviouslyGrantedRights() async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let wire = Wire(.verified, state: state) {}
        let (sender, home) = try await open(wire, folder: 40, moving: true, creating: true)
        let branch = try await sender.openFolderInNewTab(42, in: home) { true }
        #expect(branch.matches(folder: 42, from: home) && !branch.matches(folder: 41, from: home))
        #expect(branch.page.trail.map(\.id) == [1, 40, 42] && branch.page.canOfferNewFiles && branch.page.canOfferFileMove)
        let source = try await sender.openFolder(41, in: home)
        #expect(source.trail.map(\.id) == [1, 40, 41] && branch.page.canReceiveFileMove(from: source))
        await sender.disconnect()
        let reopened = try await branch.session.refresh(branch.page)
        #expect(reopened.connectionID == branch.page.connectionID && reopened.trail == branch.page.trail)
        #expect(await wire.posts == 0)
        await branch.session.disconnect()
    }

    @Test func newTabRefusesStaleSelectionChangedFolderAndAnUngrantableFile() async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let wire = Wire(.verified, state: state) {}
        let (sender, home) = try await open(wire, folder: 40)
        let confirmationChecks = LockedBox(0)
        await #expect(throws: KDriveRESTFailure.changed) {
            try await sender.openFolderInNewTab(42, in: home) { confirmationChecks.withLock { $0 += 1; return $0 == 1 } }
        }
        #expect(confirmationChecks.withLock { $0 } == 2)
        await wire.renameDestination()
        await #expect(throws: KDriveRESTFailure.changed) {
            try await sender.openFolderInNewTab(42, in: home) { true }
        }
        let source = try await sender.openFolder(41, in: home)
        let before = await wire.requests
        await #expect(throws: KDriveRESTFailure.changed) {
            try await sender.openFolderInNewTab(51, in: source) { true }
        }
        #expect(await wire.requests == before)
        #expect(await wire.posts == 0)
    }

    private func open(_ wire: Wire, folder: Int64, token: String = Wire.token, moving: Bool = false, creating: Bool = false) async throws
        -> (KDriveRESTSession, KDriveRESTPage) {
        let session = KDriveRESTSession(generatedRequest: { try await wire.send($0, limit: $1) })
        let root = try await session.connect(token: token, driveID: 88, permittingFileCopies: creating, permittingFileMoves: moving)
        let home = try await session.openFolder(40, in: root)
        return (session, folder == 40 ? home : try await session.openFolder(folder, in: home))
    }

    private actor Wire {
        static let token = "generated-kdrive-pane-move-token"
        static let otherToken = "generated-kdrive-pane-move-other"
        static let name = "Quarterly.bin"
        let scenario: Scenario
        let state: URL
        let loseFocus: @Sendable () -> Void
        private var moved = false
        private var destinationRenamed = false
        private var heads = 0
        private var targetChecks = 0
        private var holding = false
        private(set) var requests = 0
        private(set) var posts = 0

        init(_ scenario: Scenario, state: URL, loseFocus: @escaping @Sendable () -> Void) {
            self.scenario = scenario; self.state = state; self.loseFocus = loseFocus
        }

        func renameDestination() { destinationRenamed = true }

        func waitForHold() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !holding {
                guard ContinuousClock.now < deadline else { throw KDriveRESTFailure.unexpectedReply }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            let url = try #require(request.url)
            let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
            #expect(url.scheme == "https" && url.host == "api.infomaniak.com")
            requests += 1
            if request.httpMethod == "POST" { return try await submit(request, path: url.path, query: url.query) }
            #expect(request.httpMethod == "GET" && request.httpBody == nil)
            let body: String
            switch url.path {
            case "/2/profile": body = packet(#"{"id":\#(auth == "Bearer " + Self.otherToken ? 19 : 17)}"#)
            case "/2/drive/88": body = packet(#"{"id":88,"name":"Generated kDrive","account_id":27,"in_maintenance":false,"is_locked":false}"#)
            case "/3/drive/88/files/1": body = packet(folder(1, beneath: 0, named: "Root", visibility: "is_root"))
            case "/3/drive/88/files/40": body = packet(folder(40, beneath: 1, named: "Personal", visibility: "is_private_space"))
            case "/3/drive/88/files/41": body = packet(folder(41, beneath: 40, named: "Source"))
            case "/3/drive/88/files/42":
                if heads > 0 { targetChecks += 1 }
                body = packet(folder(42, beneath: 40, named: destinationRenamed ? "Renamed Destination" : "Destination"))
            case "/3/drive/88/files/1/files": body = listing([folder(40, beneath: 1, named: "Personal", visibility: "is_private_space")])
            case "/3/drive/88/files/40/files": body = listing([folder(41, beneath: 40, named: "Source"), folder(42, beneath: 40, named: "Destination")])
            case "/3/drive/88/files/41/files": body = listing(moved ? [] : [file()])
            case "/3/drive/88/files/42/files":
                let occupied = scenario == .occupied || (scenario == .conflict && posts > 0)
                body = listing(moved ? [file()] : (occupied ? [file(id: 72, parent: 42, name: Self.name.uppercased())] : []))
            case "/3/drive/88/files/51":
                #expect(url.query == "with=capabilities,etag,lock,hash")
                heads += 1
                if scenario == .stopBeforeSend && heads == 2 { try await hold() }
                body = packet(file())
            default: throw KDriveRESTFailure.unexpectedReply
            }
            let bytes = Data(body.utf8)
            #expect(bytes.count <= limit)
            return (200, bytes)
        }

        private func submit(_ request: URLRequest, path: String, query: String?) async throws -> (Int, Data) {
            guard path == "/3/drive/88/files/51/move/42", query == nil, let bytes = request.httpBody else {
                Issue.record("Unexpected provider submission")
                throw KDriveRESTFailure.unexpectedReply
            }
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
            #expect(try JSONDecoder().decode([String: String].self, from: bytes) == ["conflict": "error"])
            let directory = state.appendingPathComponent("kdrive-file-renames", isDirectory: true)
            let paths = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let record = try #require(paths.first { $0.pathExtension == "json" })
            let intent = try JSONDecoder().decode(KDriveRESTRenameIntent.self, from: Data(contentsOf: record))
            #expect(intent.fileID == 51 && intent.oldName == Self.name && intent.newName == Self.name
                && intent.parentID == 41 && intent.move?.destination.last?.id == 42)
            posts += 1
            if scenario == .conflict { return (409, Data(#"{"result":"error","error":{"code":"conflict_error"}}"#.utf8)) }
            if scenario == .asynchronous { return (200, Data(#"{"result":"asynchronous","data":null}"#.utf8)) }
            moved = true
            if scenario == .stopAfterSend { try await hold() }
            if scenario == .lostReply { throw KDriveRESTFailure.unavailable }
            loseFocus()
            return (200, Data(packet(#"{"cancel_id":"checked-move","valid_until":1795000000}"#).utf8))
        }

        private func hold() async throws {
            holding = true
            try await Task.sleep(for: .seconds(10))
        }

        private func packet(_ data: String) -> String { #"{"result":"success","data":\#(data)}"# }
        private func listing(_ items: [String]) -> String {
            #"{"result":"success","data":[\#(items.joined(separator: ","))],"cursor":null,"has_more":false,"response_at":1795000000}"#
        }

        private func folder(_ id: Int, beneath parent: Int, named name: String, visibility: String = "is_in_private_space") -> String {
            let created = id == 42 && scenario == .changedParent && targetChecks > 2 ? 1794000001 : 1794000000
            return #"{"id":\#(id),"drive_id":88,"parent_id":\#(parent),"name":"\#(name)","type":"dir","status":"ok","visibility":"\#(visibility)","created_at":\#(created),"created_by":17,"capabilities":{"can_read":true,"can_write":true,"can_create_file":\#(scenario != .noCreateRight),"can_upload":true}}"#
        }

        private func file(id: Int = 51, parent: Int? = nil, name: String = Wire.name) -> String {
            let changed = scenario == .changedReadback && moved
            let tag = moved || (heads > 1 && scenario == .changedHead) ? "234567890abcdef1" : "1234567890abcdef"
            let hash = changed ? "xxh3:2222333344445555" : "xxh3:1111222233334444"
            return #"{"id":\#(id),"drive_id":88,"parent_id":\#(parent ?? (moved ? 42 : 41)),"name":"\#(name)","type":"file","status":"ok","visibility":"is_in_private_space","size":5242880,"created_at":1794000000,"created_by":17,"revised_at":1794000000,"lock":null,"etag":"\#(tag)","hash":"\#(hash)","capabilities":{"can_read":true,"can_move":\#(scenario != .noMoveRight)}}"#
        }
    }
}
#endif
