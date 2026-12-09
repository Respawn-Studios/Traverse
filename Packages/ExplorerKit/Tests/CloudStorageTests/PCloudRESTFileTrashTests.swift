#if DEBUG
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Synchronization
import Testing

@Suite struct PCloudRESTFileTrashTests {
    enum Scenario: CaseIterable, Sendable {
        case moved, declined, changedBeforeSubmission, lostReply, lostReplyOriginalStillVisible, changedInTrash, stopBefore, stopAfter
        case nestedFileMoved, ancestorMovedDuringTrashRead, acknowledgedInBackground

        var nestedFile: Bool { self == .nestedFileMoved || self == .ancestorMovedDuringTrashRead }
    }

    @Test(arguments: Scenario.allCases)
    func movesOneCheckedFileAndRetainsUncertainSubmission(_ scenario: Scenario) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = PCloudRESTFileTrashHistory(stateDirectory: state)
        let focused = LockedBox(true)
        let wire = Wire(state: state, scenario: scenario) {
            if scenario == .acknowledgedInBackground { focused.withLock { $0 = false } }
        }
        let (session, root) = try await connect(wire, writing: true)
        let page: PCloudRESTFolderPage
        if scenario.nestedFile {
            let parent = try await session.openFolder("d3", in: root)
            page = try await session.openFolder("d4", in: parent)
        } else { page = root }
        #expect(page.canMoveFileToTrash("f15"))
        #expect(!page.canMoveFileToTrash("d3") && !page.canMoveFileToTrash("f16"))
        let offer = try await session.prepareFileTrash("f15", in: page, history: history) { true }
        #expect(offer.name == "Generated File.txt")
        #expect(await wire.submissions == 0)

        let changedBeforeSubmission = scenario == .changedBeforeSubmission || scenario == .ancestorMovedDuringTrashRead
        if changedBeforeSubmission {
            await #expect(throws: PCloudRESTFailure.changed) {
                try await session.moveFileToTrash(offer, in: page, history: history) { true }
            }
        } else {
            let work = Task { try await session.moveFileToTrash(offer, in: page, history: history) { focused.withLock { $0 } } }
            if scenario == .stopBefore || scenario == .stopAfter {
                do { try await wire.waitForStop() }
                catch { work.cancel(); _ = await work.result; throw error }
                work.cancel()
            }
            switch (scenario, try await work.value) {
            case (.moved, .moved(nil)), (.nestedFileMoved, .moved(nil)), (.acknowledgedInBackground, .moved(nil)):
                #expect(await wire.verifiedByIndependentReads)
            case (.declined, .declined(nil)), (.stopBefore, .notSubmitted(nil)):
                #expect(await !wire.isTrashed)
            case (.lostReply, .needsReview), (.lostReplyOriginalStillVisible, .needsReview), (.changedInTrash, .needsReview),
                 (.stopAfter, .needsReview): break
            default: Issue.record("Unexpected pCloud move to Trash outcome")
            }
        }
        await #expect(throws: PCloudRESTFailure.changed) {
            try await session.moveFileToTrash(offer, in: page, history: history) { true }
        }
        let sent = !changedBeforeSubmission && scenario != .stopBefore
        #expect(await wire.submissions == (sent ? 1 : 0))
        if sent { #expect(await wire.sawDurableIntent) }

        await session.disconnect()
        let (cold, current) = try await connect(wire, writing: false)
        #expect(!current.canMoveFileToTrash("f15"))
        let records = try await cold.pendingFileTrash(in: current, history: history)
        let uncertain: [Scenario] = [.lostReply, .lostReplyOriginalStillVisible, .changedInTrash, .stopAfter]
        if uncertain.contains(scenario) {
            let record = try #require(records.first)
            #expect(records.count == 1 && record.name == offer.name)
            let (foreign, foreignPage) = try await connect(wire, writing: false, user: 19)
            #expect(try await foreign.pendingFileTrash(in: foreignPage, history: history).isEmpty)
            let requestCount = await wire.requests
            await #expect(throws: PCloudRESTFailure.changed) {
                try await foreign.checkFileTrash(record, in: foreignPage, history: history) { true }
            }
            await #expect(throws: PCloudRESTFailure.changed) {
                try await foreign.forgetFileTrash(record, in: foreignPage, history: history) { true }
            }
            #expect(await wire.requests == requestCount)
            if scenario == .lostReplyOriginalStillVisible {
                let (retry, retryPage) = try await connect(wire, writing: true)
                await #expect(throws: PCloudRESTFileTrashFailure.awaitingReview) {
                    try await retry.prepareFileTrash("f15", in: retryPage, history: history) { true }
                }
            }
            let status = try await cold.checkFileTrash(record, in: current, history: history) { true }
            switch scenario {
            case .changedInTrash: #expect(status == .unconfirmed)
            case .lostReplyOriginalStillVisible: #expect(status == .inOriginalFolder)
            default: #expect(status == .inTrash)
            }
            try await cold.forgetFileTrash(record, in: current, history: history) { true }
        } else {
            #expect(records.isEmpty)
        }
        #expect(try await cold.pendingFileTrash(in: current, history: history).isEmpty)
        #expect(await wire.submissions == (sent ? 1 : 0))
    }

    @Test func oldVisitAndCancelledConfirmationNeverSubmit() async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = PCloudRESTFileTrashHistory(stateDirectory: state)
        let wire = Wire(state: state, scenario: .moved)
        let (session, page) = try await connect(wire, writing: true)
        let earlier = try await session.prepareFileTrash("f15", in: page, history: history) { true }
        let fresh = try await session.reopen(page.location, from: page)
        await #expect(throws: PCloudRESTFailure.changed) {
            try await session.moveFileToTrash(earlier, in: fresh, history: history) { true }
        }
        let offer = try await session.prepareFileTrash("f15", in: fresh, history: history) { true }
        guard case .notSubmitted(nil) = try await session.moveFileToTrash(offer, in: fresh, history: history, confirming: { false })
        else { Issue.record("A cancelled confirmation kept a review"); return }
        #expect(try await session.pendingFileTrash(in: fresh, history: history).isEmpty)
        let (readOnly, shown) = try await connect(wire, writing: false)
        await #expect(throws: PCloudRESTFileTrashFailure.unavailable) {
            try await readOnly.prepareFileTrash("f15", in: shown, history: history) { true }
        }
        #expect(await wire.submissions == 0)
    }

    private func connect(_ wire: Wire, writing: Bool, user: UInt64 = 7) async throws -> (PCloudRESTSession, PCloudRESTFolderPage) {
        let session = try PCloudRESTSession(region: .europe, oauthUserID: user, accessToken: "generated-trash-\(user)",
            allowingFileTrash: writing, generatedRequest: { try await wire.send($0, limit: $1) })
        return (session, try await session.openRoot())
    }

    private actor Wire {
        let state: URL
        let scenario: Scenario
        private let onAcknowledgement: (@Sendable () -> Void)?
        private(set) var submissions = 0
        private(set) var requests = 0
        private(set) var sawDurableIntent = false
        private(set) var isTrashed = false
        private var fileObservations = 0
        private var trashObservations = 0
        private var postListing = false
        private var postTrash = false
        private var waitingForStop = false

        var verifiedByIndependentReads: Bool { postListing && postTrash }

        init(state: URL, scenario: Scenario, onAcknowledgement: (@Sendable () -> Void)? = nil) {
            self.state = state
            self.scenario = scenario
            self.onAcknowledgement = onAcknowledgement
        }

        func waitForStop() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !waitingForStop {
                guard ContinuousClock.now < deadline else { throw PCloudRESTFailure.unexpectedReply }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            requests += 1
            let url = try #require(request.url)
            #expect(url.host == "eapi.pcloud.com")
            let info: String
            switch (request.httpMethod, url.path) {
            case ("GET", "/userinfo"):
                let token = try #require(request.value(forHTTPHeaderField: "Authorization"))
                let user = try #require(UInt64(token.split(separator: "-").last ?? ""))
                info = #"{"result":0,"userid":\#(user)}"#
            case ("GET", "/listfolder"):
                if submissions > 0 { postListing = true }
                let folderID = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                    .first(where: { $0.name == "folderid" })?.value
                let files = isTrashed ? [] : [file()]
                switch folderID {
                case "0":
                    info = root([nestedFolder, sharedFile] + (scenario.nestedFile ? [] : files), deleted: false)
                case "3" where scenario.nestedFile:
                    let moved = scenario == .ancestorMovedDuringTrashRead && trashObservations > 1
                    let entry = folder(3, named: "Folder", parent: moved ? 9 : 0, children: [folder(4, named: "Child", parent: 3)])
                    info = reply(entry)
                case "4" where scenario.nestedFile: info = reply(folder(4, named: "Child", parent: 3, children: files))
                default: throw PCloudRESTFailure.unexpectedReply
                }
            case ("GET", "/trash_list"):
                #expect(url.query == "folderid=0")
                trashObservations += 1
                if submissions > 0 { postTrash = true }
                let contents = isTrashed ? [file(deleted: true, hash: scenario == .changedInTrash ? 99 : 31, inTrash: true)] : []
                info = root(contents, deleted: true)
            case ("GET", "/stat"):
                #expect(url.query == "fileid=15")
                fileObservations += 1
                if fileObservations == 2, scenario == .stopBefore { try await holdUntilStopped() }
                let hash = fileObservations == 2 && scenario == .changedBeforeSubmission ? 99 : 31
                info = reply(file(hash: hash))
            case ("POST", "/deletefile"):
                submissions += 1
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer generated-trash-7")
                #expect(url.query == nil && request.httpBody == Data("fileid=15".utf8))
                #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
                let path = state.appendingPathComponent("pcloud-file-trash", isDirectory: true)
                let names = try FileManager.default.contentsOfDirectory(atPath: path.path)
                sawDurableIntent = names.filter { $0.hasPrefix("trash-file-") }.count == 1
                if scenario == .declined { return (200, Data(#"{"result":2003}"#.utf8)) }
                isTrashed = scenario != .lostReplyOriginalStillVisible
                if scenario == .stopAfter { try await holdUntilStopped() }
                if scenario == .lostReply || scenario == .lostReplyOriginalStillVisible { throw PCloudRESTFailure.unavailable }
                onAcknowledgement?()
                info = reply(file(deleted: true))
            default: throw PCloudRESTFailure.unexpectedReply
            }
            #expect(info.utf8.count <= limit)
            return (200, Data(info.utf8))
        }

        private func holdUntilStopped() async throws {
            waitingForStop = true
            try await Task.sleep(for: .seconds(10))
            throw PCloudRESTFailure.unexpectedReply
        }

        private func root(_ children: [String], deleted: Bool) -> String {
            let flag = deleted ? #", "isdeleted":true"# : ""
            return #"{"result":0,"metadata":{"folderid":0,"id":"d0","name":"/","isfolder":true,"ismine":true,"isshared":false,"modified":"root stamp","contents":[\#(children.joined(separator: ","))]\#(flag)}}"#
        }

        private func file(deleted: Bool = false, hash: Int = 31, inTrash: Bool = false) -> String {
            let parent = scenario.nestedFile ? 4 : 0
            let flags = (deleted ? #", "isdeleted":true"# : "") + (inTrash ? #", "origparentfolderid":\#(parent)"# : "")
            return #"{"fileid":15,"id":"f15","parentfolderid":\#(inTrash ? 0 : parent),"name":"Generated File.txt","size":4,"hash":\#(hash),"isfolder":false,"ismine":true,"isshared":false,"modified":"file stamp"\#(flags)}"#
        }

        private func folder(_ id: Int, named name: String, parent: Int, children: [String] = []) -> String {
            #"{"folderid":\#(id),"id":"d\#(id)","parentfolderid":\#(parent),"name":"\#(name)","isfolder":true,"ismine":true,"isshared":false,"modified":"folder stamp","contents":[\#(children.joined(separator: ","))]}"#
        }

        private func reply(_ metadata: String) -> String { #"{"result":0,"metadata":\#(metadata)}"# }
        private let nestedFolder = #"{"folderid":3,"id":"d3","parentfolderid":0,"name":"Folder","isfolder":true,"ismine":true,"isshared":false,"modified":"folder stamp"}"#
        private let sharedFile = #"{"fileid":16,"id":"f16","parentfolderid":0,"name":"Shared.txt","size":4,"hash":34,"isfolder":false,"ismine":true,"isshared":true,"modified":"shared stamp"}"#
    }
}
#endif
