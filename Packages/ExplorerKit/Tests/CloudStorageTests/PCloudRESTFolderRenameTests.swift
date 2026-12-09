#if DEBUG
import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage
import Synchronization
import Testing

@Suite struct PCloudRESTFolderRenameTests {
    enum Scenario: CaseIterable, Sendable {
        case renamed, acknowledgedInBackground, occupied, nonempty, childBeforeSubmission, lateConflict, lostReply
        case childAfterSubmission, stopBefore, stopAfter
    }

    @Test(arguments: Scenario.allCases)
    func renamesOneEmptyFolderByIDAndRetainsUncertainResults(_ scenario: Scenario) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = PCloudRESTFolderRenameHistory(stateDirectory: directory)
        let focused = LockedBox(true)
        let wire = Wire(directory: directory, scenario: scenario) {
            if scenario == .acknowledgedInBackground { focused.withLock { $0 = false } }
        }
        let (session, shown) = try await connect(wire)
        #expect(shown.canRenameFolder("d12") && !shown.canRenameFolder("d59"))
        if scenario == .occupied || scenario == .nonempty {
            let expected: PCloudRESTFolderRenameFailure = scenario == .occupied ? .nameInUse : .notEmpty
            await #expect(throws: expected) {
                try await session.prepareEmptyFolderRename("d12", named: Wire.newName, in: shown) { true }
            }
        } else {
            let offer = try await session.prepareEmptyFolderRename("d12", named: Wire.newName, in: shown) { true }
            if scenario == .childBeforeSubmission {
                await #expect(throws: PCloudRESTFolderRenameFailure.notEmpty) {
                    try await session.renameEmptyFolder(offer, in: shown, history: history) { true }
                }
            } else {
                let work = Task {
                    try await session.renameEmptyFolder(offer, in: shown, history: history) { focused.withLock { $0 } }
                }
                if scenario == .stopBefore || scenario == .stopAfter {
                    do { try await wire.waitUntilHolding() }
                    catch { work.cancel(); _ = await work.result; throw error }
                    work.cancel()
                }
                let result = try await work.value
                switch (scenario, result) {
                case (.renamed, .renamed(let item, nil)), (.acknowledgedInBackground, .renamed(let item, nil)):
                    #expect(item.folderID == 12 && item.parentFolderID == 0 && item.name == Wire.newName)
                    #expect(await wire.independentReads == 2)
                case (.lateConflict, .nameInUse(nil)), (.stopBefore, .notSubmitted(nil)):
                    #expect(await wire.folderName == Wire.oldName)
                case (.lostReply, .needsReview), (.childAfterSubmission, .needsReview), (.stopAfter, .needsReview):
                    #expect(await wire.folderName == Wire.newName)
                default: Issue.record("Unexpected empty-folder rename outcome")
                }
                await #expect(throws: PCloudRESTFailure.changed) {
                    try await session.renameEmptyFolder(offer, in: shown, history: history) { true }
                }
            }
        }
        let sent = [.renamed, .acknowledgedInBackground, .lateConflict, .lostReply, .childAfterSubmission, .stopAfter].contains(scenario)
        #expect(await wire.posts == (sent ? 1 : 0))
        if sent { #expect(await wire.sawDurableIntent) }
        await session.disconnect()
        let (cold, current) = try await connect(wire, writing: false)
        #expect(!current.canRenameFolder("d12"))
        let pending = try await cold.pendingFolderRenames(in: current, history: history)
        if [.lostReply, .childAfterSubmission, .stopAfter].contains(scenario) {
            let review = try #require(pending.first)
            #expect(pending.count == 1 && review.oldName == Wire.oldName && review.newName == Wire.newName)
            let (foreign, foreignPage) = try await connect(wire, user: 91)
            #expect(try await foreign.pendingFolderRenames(in: foreignPage, history: history).isEmpty)
            await #expect(throws: PCloudRESTFailure.changed) {
                try await foreign.checkFolderRename(review, in: foreignPage, history: history) { true }
            }
            #expect(try await cold.checkFolderRename(review, in: current, history: history) { true } == .newName)
            #expect(try await cold.pendingFolderRenames(in: current, history: history).map(\.id) == [review.id])
            try await cold.forgetFolderRename(review, in: current, history: history) { true }
        } else { #expect(pending.isEmpty) }
        #expect(try await cold.pendingFolderRenames(in: current, history: history).isEmpty)
        #expect(await wire.posts == (sent ? 1 : 0))
    }

    @Test func retiredVisitOrCancelledApprovalDoesNotSubmit() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = PCloudRESTFolderRenameHistory(stateDirectory: directory)
        let wire = Wire(directory: directory, scenario: .renamed)
        let (session, shown) = try await connect(wire)
        let retired = try await session.prepareEmptyFolderRename("d12", named: Wire.newName, in: shown) { true }
        let fresh = try await session.reopen(shown.location, from: shown)
        await #expect(throws: PCloudRESTFailure.changed) {
            try await session.renameEmptyFolder(retired, in: fresh, history: history) { true }
        }
        let offer = try await session.prepareEmptyFolderRename("d12", named: Wire.newName, in: fresh) { true }
        guard case .notSubmitted(nil) = try await session.renameEmptyFolder(offer, in: fresh, history: history, confirming: { false })
        else { Issue.record("A cancelled approval retained an unnecessary record"); return }
        #expect(await wire.posts == 0)
        #expect(try await session.pendingFolderRenames(in: fresh, history: history).isEmpty)
    }

    private func connect(_ wire: Wire, writing: Bool = true, user: UInt64 = 7) async throws
        -> (PCloudRESTSession, PCloudRESTFolderPage) {
        let session = try PCloudRESTSession(region: .europe, oauthUserID: user, accessToken: "generated-folder-rename-\(user)",
            allowingFolderCreation: writing, generatedRequest: { try await wire.send($0, limit: $1) })
        return (session, try await session.openRoot())
    }

    private actor Wire {
        static let oldName = "Drafts"
        static let newName = "Renamed + Files"
        let directory: URL
        let scenario: Scenario
        private let onAcknowledgement: (@Sendable () -> Void)?
        private(set) var folderName = oldName
        private(set) var posts = 0
        private(set) var independentReads = 0
        private(set) var sawDurableIntent = false
        private var inspections = 0
        private var holding = false

        init(directory: URL, scenario: Scenario, onAcknowledgement: (@Sendable () -> Void)? = nil) {
            self.directory = directory
            self.scenario = scenario
            self.onAcknowledgement = onAcknowledgement
        }

        func waitUntilHolding() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !holding {
                guard ContinuousClock.now < deadline else { throw PCloudRESTFailure.unexpectedReply }
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        private func holdForStop() async throws {
            holding = true
            try await Task.sleep(for: .seconds(10))
            throw PCloudRESTFailure.unexpectedReply
        }

        func send(_ request: URLRequest, limit: Int) async throws -> (Int, Data) {
            let url = try #require(request.url)
            try #require(url.scheme == "https" && url.host == "eapi.pcloud.com")
            let authorization = try #require(request.value(forHTTPHeaderField: "Authorization"))
            try #require(["Bearer generated-folder-rename-7", "Bearer generated-folder-rename-91"].contains(authorization))
            if request.httpMethod == "POST" {
                try #require(authorization.hasSuffix("-7") && url.path == "/renamefolder" && url.query == nil && posts == 0)
                try #require(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
                try #require(request.httpBody == Data("folderid=12&toname=Renamed%20%2B%20Files".utf8) && limit == 32 << 10)
                let custody = directory.appendingPathComponent("pcloud-folder-renames", isDirectory: true)
                let names = try FileManager.default.contentsOfDirectory(atPath: custody.path).filter { $0.hasPrefix("rename-folder-") }
                let record = try #require(names.first)
                let intent = try JSONDecoder().decode(PCloudFolderRenameIntent.self, from: Data(contentsOf: custody.appendingPathComponent(record)))
                try #require(names.count == 1 && intent.folderID == 12 && intent.oldName == Self.oldName && intent.newName == Self.newName)
                sawDurableIntent = true
                posts += 1
                if scenario == .lateConflict { return (409, Data(#"{"result":2004,"error":"Name in use"}"#.utf8)) }
                folderName = Self.newName
                if scenario == .stopAfter { try await holdForStop() }
                if scenario == .lostReply { throw PCloudRESTFailure.unavailable }
                onAcknowledgement?()
                return (200, Data(#"{"result":0,"metadata":\#(folder(12, folderName))}"#.utf8))
            }
            try #require(request.httpMethod == "GET" && request.httpBody == nil)
            let response: String
            switch (url.path, url.query) {
            case ("/userinfo", nil):
                let id = authorization.hasSuffix("-7") ? 7 : 91
                response = #"{"result":0,"userid":\#(id)}"#
            case ("/listfolder", "folderid=0&noshares=1"), ("/listfolder", "folderid=0&showdeleted=1"):
                if posts == 1 && url.query?.hasSuffix("showdeleted=1") == true { independentReads += 1 }
                let occupant = scenario == .occupied ? "," + folder(44, Self.newName) : ""
                response = listing(folder(0, "/"), children: folder(12, folderName) + occupant)
            case ("/listfolder", "folderid=12&showdeleted=1"):
                inspections += 1
                if scenario == .stopBefore, inspections == 2 { try await holdForStop() }
                if posts == 1 { independentReads += 1 }
                let occupied = scenario == .nonempty || scenario == .childBeforeSubmission && inspections >= 2
                    || scenario == .childAfterSubmission && posts == 1
                response = listing(folder(12, folderName), children: occupied ? folder(59, "Child", parent: 12) : "")
            default: throw PCloudRESTFailure.unexpectedReply
            }
            return (200, Data(response.utf8))
        }

        private func folder(_ id: Int, _ name: String, parent: Int = 0) -> String {
            let date = name == Self.newName && id == 12 ? "Thu, 19 Sep 2013 07:32:46 +0000" : "Thu, 19 Sep 2013 07:31:46 +0000"
            return #"{"id":"d\#(id)","folderid":\#(id),"parentfolderid":\#(parent),"name":"\#(name)","isfolder":true,"ismine":true,"isshared":false,"cancreate":true,"modified":"\#(date)"}"#
        }

        private func listing(_ folder: String, children: String) -> String {
            #"{"result":0,"metadata":\#(String(folder.dropLast())),"contents":[\#(children)]}}"#
        }
    }
}
#endif
