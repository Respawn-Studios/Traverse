import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Testing

#if DEBUG
@Suite struct KDriveRESTFileTrashTests {
    enum Scenario: CaseIterable, Sendable {
        case verified, browseOnly, denied, changedTag, retired, lost, wrongTrashParent, wrongTrashRevision, replyLostBeforeChange
        case stopBeforeSubmit, stopAfterSubmit
    }

    @Test(arguments: Scenario.allCases)
    func checksOneFileAndNeverResubmitsTrash(_ scenario: Scenario) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = KDriveRESTFileTrashHistory(stateDirectory: state)
        let wire = Wire(scenario, state: state)
        let (session, page) = try await connect(wire, permitting: scenario != .browseOnly)
        #expect(page.canOfferFileTrash == (scenario != .browseOnly))
        #expect(!page.canOfferFileRename && !page.canOfferNewFiles && !page.canOfferOriginalTextDraft)
        if [.browseOnly, .denied].contains(scenario) {
            await #expect(throws: KDriveRESTFileTrashFailure.unavailable) {
                try await session.prepareFileTrash(51, in: page, history: history) { true }
            }
            #expect(await wire.deletes == 0)
            if scenario == .browseOnly { #expect(await wire.fileChecks == 0) }
            return
        }
        let offer = try await session.prepareFileTrash(51, in: page, history: history) { true }
        #expect(offer.name == "Note.txt")
        if scenario == .changedTag {
            await #expect(throws: KDriveRESTFailure.changed) {
                try await session.moveFileToTrash(offer, in: page, history: history) { true }
            }
            #expect(await wire.deletes == 0)
            #expect(try await session.pendingFileTrash(in: page, history: history).isEmpty)
            return
        }
        let work = Task { try await session.moveFileToTrash(offer, in: page, history: history) { scenario != .retired } }
        if [.stopBeforeSubmit, .stopAfterSubmit].contains(scenario) {
            do { try await wire.waitUntilHolding() }
            catch { work.cancel(); _ = await work.result; throw error }
            work.cancel()
        }
        let outcome = try await work.value
        await #expect(throws: KDriveRESTFailure.changed) {
            try await session.moveFileToTrash(offer, in: page, history: history) { true }
        }
        let pending = try await session.pendingFileTrash(in: page, history: history)
        switch scenario {
        case .verified:
            #expect(outcome == .moved(localRecordRetained: false) && pending.isEmpty)
            #expect(await wire.deletes == 1)
            #expect(await wire.trashChecks == 1)
        case .retired, .stopBeforeSubmit:
            #expect(outcome == .notSubmitted(localRecordRetained: false) && pending.isEmpty)
            #expect(await wire.deletes == 0)
            #expect(await wire.trashChecks == 0)
        default:
            #expect(outcome == .needsReview && pending.count == 1)
            let record = try #require(pending.first)
            let (reader, otherVisit) = try await connect(wire, openingFolder: false)
            let (outsider, wrongAccount) = try await connect(wire, token: Wire.otherToken)
            let calls = await wire.calls
            #expect(try await reader.pendingFileTrash(in: otherVisit, history: history).map(\.id) == [record.id])
            #expect(try await outsider.pendingFileTrash(in: wrongAccount, history: history).isEmpty)
            await #expect(throws: KDriveRESTFailure.changed) {
                try await outsider.checkFileTrash(record, in: wrongAccount, history: history) { true }
            }
            #expect(await wire.calls == calls)
            let status = try await reader.checkFileTrash(record, in: otherVisit, history: history) { true }
            if scenario == .lost || scenario == .stopAfterSubmit {
                #expect(status == .inTrash)
                #expect(try await reader.pendingFileTrash(in: otherVisit, history: history).isEmpty)
            } else {
                #expect(status == (scenario == .replyLostBeforeChange ? .inOriginalFolder : .unconfirmed))
                let beforeClear = await wire.calls
                try await reader.clearFileTrash(record, in: otherVisit, history: history) { true }
                #expect(await wire.calls == beforeClear)
            }
            #expect(await wire.deletes == 1)
        }
    }

    @Test func activeRenamePreventsTrashOfTheSameFile() async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = KDriveRESTFileTrashHistory(stateDirectory: state)
        let wire = Wire(.verified, state: state)
        let (session, page) = try await connect(wire, permitting: true)
        let offer = try await session.prepareFileTrash(51, in: page, history: history) { true }
        let renameHistory = KDriveRESTRenameHistory(stateDirectory: state)
        let item = try #require(page.items.first)
        let rename = KDriveRESTRenameIntent(account: page.account, trail: page.trail, item: item, name: "Renamed.txt",
            witness: .file(offer.intent.revision.content))
        let heldRename = try await renameHistory.add(rename)
        await #expect(throws: KDriveRESTFileTrashFailure.awaitingReview) {
            try await session.moveFileToTrash(offer, in: page, history: history) { true }
        }
        #expect(await wire.deletes == 0)
        #expect(try await session.pendingFileTrash(in: page, history: history).isEmpty)
        try await renameHistory.revalidate(heldRename)
        try await renameHistory.retire(heldRename)
    }

    private func connect(_ wire: Wire, token: String = Wire.token, permitting: Bool = false, openingFolder: Bool = true)
        async throws -> (KDriveRESTSession, KDriveRESTPage) {
        let session = KDriveRESTSession(generatedRequest: { try await wire.send($0, limit: $1) })
        let root = try await session.connect(token: token, driveID: 88, permittingFileTrash: permitting)
        let page = openingFolder ? try await session.openFolder(40, in: root) : root
        return (session, page)
    }

    private actor Wire {
        static let token = "generated-kdrive-trash-owner-token"
        static let otherToken = "generated-kdrive-trash-other-token"
        let scenario: Scenario
        let state: URL
        private var moved = false
        private var holding = false
        private(set) var calls = 0
        private(set) var deletes = 0
        private(set) var trashChecks = 0
        private(set) var fileChecks = 0

        init(_ scenario: Scenario, state: URL) { self.scenario = scenario; self.state = state }

        func waitUntilHolding() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !holding {
                guard ContinuousClock.now < deadline else { throw KDriveRESTFailure.unexpectedReply }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            let url = try #require(request.url)
            let auth = request.value(forHTTPHeaderField: "Authorization")
            #expect(url.scheme == "https" && url.host == "api.infomaniak.com")
            #expect(auth == "Bearer " + Self.token || auth == "Bearer " + Self.otherToken)
            #expect(request.httpBody == nil && request.value(forHTTPHeaderField: "If-Match") == nil)
            calls += 1
            if request.httpMethod == "DELETE" {
                try #require(url.path == "/2/drive/88/files/51" && url.query == nil && auth == "Bearer " + Self.token)
                let custody = state.appendingPathComponent("kdrive-file-trash", isDirectory: true)
                let files = try FileManager.default.contentsOfDirectory(at: custody, includingPropertiesForKeys: nil)
                let record = try #require(files.first { $0.pathExtension == "json" })
                let intent = try JSONDecoder().decode(KDriveFileTrashIntent.self, from: Data(contentsOf: record))
                #expect(intent.name == "Note.txt" && intent.fileID == 51 && intent.parentID == 40)
                #expect(intent.revision.creation.createdBy == 17 && intent.revision.content.byteCount == 12)
                deletes += 1
                if scenario == .replyLostBeforeChange { throw KDriveRESTFailure.unavailable }
                moved = true
                if scenario == .stopAfterSubmit {
                    holding = true
                    try await Task.sleep(for: .seconds(10))
                }
                if scenario == .lost { throw KDriveRESTFailure.unavailable }
                return (200, Data(packet(#"{"cancel_id":"generated-trash-receipt","valid_until":1795000000}"#).utf8))
            }
            try #require(request.httpMethod == "GET")
            let root = #"{"id":1,"drive_id":88,"parent_id":0,"name":"Root","type":"dir","status":null,"visibility":"is_root","capabilities":{"can_read":true}}"#
            let folder = #"{"id":40,"drive_id":88,"parent_id":1,"name":"Personal","type":"dir","status":"ok","visibility":"is_private_space","capabilities":{"can_read":true}}"#
            let payload: String
            switch url.path {
            case "/2/profile": payload = packet(#"{"id":\#(auth == "Bearer " + Self.token ? 17 : 19)}"#)
            case "/2/drive/88": payload = packet(#"{"id":88,"name":"Generated kDrive","account_id":27,"in_maintenance":false,"is_locked":false}"#)
            case "/3/drive/88/files/1": payload = packet(root)
            case "/3/drive/88/files/40": payload = packet(folder)
            case "/3/drive/88/files/1/files": payload = listing(folder)
            case "/3/drive/88/files/40/files": payload = listing(moved ? "" : file())
            case "/3/drive/88/files/51":
                #expect(url.query == "with=capabilities,etag,lock,hash")
                fileChecks += 1
                if scenario == .stopBeforeSubmit && fileChecks == 2 {
                    holding = true
                    try await Task.sleep(for: .seconds(10))
                }
                payload = packet(file())
            case "/3/drive/88/trash/51":
                #expect(url.query == nil)
                trashChecks += 1
                guard moved else { return (404, Data()) }
                payload = packet(file(inTrash: true))
            default: throw KDriveRESTFailure.unexpectedReply
            }
            let bytes = Data(payload.utf8)
            #expect(bytes.count <= limit)
            return (200, bytes)
        }

        private func packet(_ value: String) -> String { #"{"result":"success","data":\#(value)}"# }
        private func listing(_ value: String) -> String {
            #"{"result":"success","data":[\#(value)],"cursor":null,"has_more":false,"response_at":1795000000}"#
        }

        private func file(inTrash: Bool = false) -> String {
            let parent = inTrash && scenario == .wrongTrashParent ? 41 : 40
            let revised = inTrash && scenario == .wrongTrashRevision ? 1794999001 : 1794999000
            let tag = scenario == .changedTag && fileChecks > 1 ? "23456789abcdef01" : "0123456789abcdef"
            let status = inTrash ? "trashed" : "ok"
            return #"{"id":51,"drive_id":88,"parent_id":\#(parent),"name":"Note.txt","type":"file","status":"\#(status)","visibility":"is_in_private_space","size":12,"created_by":17,"created_at":1794900000,"revised_at":\#(revised),"deleted_at":1795000000,"lock":null,"etag":"\#(tag)","hash":"xxh3:0123456789abcdef","capabilities":{"can_read":true,"can_delete":\#(scenario != .denied)}}"#
        }
    }
}
#endif
