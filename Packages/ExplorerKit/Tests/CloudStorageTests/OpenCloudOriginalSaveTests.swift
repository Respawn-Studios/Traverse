import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import Foundation
import Testing
@_spi(ApplicationOwnership) @testable import LocalStorage

@Suite struct OpenCloudOriginalSaveTests {
    enum Scenario: CaseIterable, Sendable {
        case saved, cancel, renamedWhileLocked, sharingReported, sharingUnknown, grantWhileLocked
        case malformedLease, replacedLease, stalePUT, lostPUT, gatewayPUT
    }

    @MainActor @Test(arguments: Scenario.allCases)
    func openCloudOriginalUsesOneIDBoundWriteAndColdReview(_ scenario: Scenario) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let history = WebDAVOriginalSaveHistory.openCloud(stateDirectory: state)
        let transport = Wire(scenario)
        let session = WebDAVSession(http: transport, serverChanges: .qualifiedWrites, originalSaveProvider: .openCloud)
        let page = try await connect(session)
        let listed = try #require(page.items.first)
        let opened = try await session.readTextForEditing(listed, in: page)
        let draft = try #require(opened.draft)
        #expect(opened.contents.encoded == Wire.before && draft.canReviewOriginalSave(in: page))
        #expect(!page.canCreateFileCopy && !page.canUploadOwnCloudFile)
        let edited = try TextDocumentValue.edited("Generated revised\n", format: opened.contents.format)
        let save = {
            try await session.saveOriginalDraft(edited, of: draft, in: page, history: history) { scenario != .cancel }
        }
        var currentPage = page
        switch scenario {
        case .saved:
            let result = try await save()
            #expect(result.outcome == .saved && result.continuingDraft != nil)
            let refreshed = try await session.list(page.folder)
            currentPage = refreshed
            let continuing = try #require(result.continuingDraft)
            #expect(continuing.canReviewOriginalSave(in: refreshed))
            #expect(try await session.readDraftOriginal(continuing, in: refreshed).encoded == edited.encoded)
        case .lostPUT, .gatewayPUT, .replacedLease:
            #expect(try await save().outcome == .needsReview)
        case .cancel, .renamedWhileLocked, .stalePUT:
            await #expect(throws: WebDAVFailure.changed) { try await save() }
        case .sharingReported, .sharingUnknown, .grantWhileLocked, .malformedLease:
            await #expect(throws: WebDAVFailure.originalSaveUnavailable) { try await save() }
        }

        let operations: [String] = switch scenario {
        case .saved, .stalePUT: ["LOCK", "PUT", "UNLOCK"]
        case .renamedWhileLocked, .grantWhileLocked, .malformedLease: ["LOCK", "UNLOCK"]
        case .lostPUT, .gatewayPUT: ["LOCK", "PUT"]
        case .replacedLease: ["LOCK"]
        default: []
        }
        #expect(await transport.writes == operations)
        let unconfirmedWrite = scenario == .lostPUT || scenario == .gatewayPUT
        #expect(await transport.contents == (scenario == .saved || unconfirmedWrite ? edited.encoded : Wire.before))
        let retained = try await session.pendingOriginalSaves(in: currentPage, history: history)
        let uncertain = unconfirmedWrite || scenario == .replacedLease
        #expect(retained.count == (uncertain ? 1 : 0))
        await session.disconnect()
        guard uncertain else { return }
        await transport.expireLock()
        let cold = WebDAVSession(http: transport, serverChanges: .qualifiedWrites, originalSaveProvider: .openCloud)
        let fresh = try await connect(cold)
        let pending = try await cold.pendingOriginalSaves(in: fresh, history: history)
        let record = try #require(pending.first)
        #expect(pending.map(\.id) == retained.map(\.id))
        #expect(try await cold.checkOriginalSave(record, in: fresh, history: history)
            == (unconfirmedWrite ? .matchesDraft : .matchesOpenedVersion))
        #expect(await transport.writes == operations)
        try await cold.clearOriginalSave(record, in: fresh, history: history)
        #expect(try await cold.pendingOriginalSaves(in: fresh, history: history).isEmpty)
        await cold.disconnect()
    }

    @MainActor @Test(arguments: [WebDAVServerChanges.readOnly, .previewCheckedChanges])
    func openCloudPreviewRetainsLocalDraftWithoutOriginalWrite(_ policy: WebDAVServerChanges) async throws {
        let transport = Wire(.saved)
        let session = WebDAVSession(http: transport, serverChanges: policy, originalSaveProvider: .openCloud)
        let page = try await connect(session)
        let opened = try await session.readTextForEditing(try #require(page.items.first), in: page)
        #expect(opened.contents.encoded == Wire.before && opened.draft == nil && !page.allowsOriginalSaveActivity)
        #expect(await transport.writes.isEmpty)
        await session.disconnect()
    }

    private func connect(_ session: WebDAVSession) async throws -> WebDAVFolderPage {
        let server = try WebDAVServer(address: "https://cloud.example.test/office")
        return try await session.connectPersonalSpace(on: server, provider: .openCloud,
            username: "generated-user", appToken: "generated-token")
    }

    private actor Wire: WebDAVHTTP {
        static let account = "0e608f7e-684a-4b5d-a577-4b501981f5e3"
        static let node = "2b94cb81-1163-454a-8bed-796be42c28f8"
        static let drive = "storage$" + account
        static let directoryID = drive + "!" + account
        static let documentID = drive + "!" + node
        static let root = "/office/dav/spaces/storage%24" + account + "/"
        static let named = root + "Original.txt"
        static let byID = "/office/dav/spaces/storage%24" + account + "%21" + node + "/"
        static let token = "urn:uuid:90c31ec3-35ea-4ec3-baa8-dc856c19360c"
        static let otherToken = "urn:uuid:90c31ec3-35ea-4ec3-baa8-dc856c19360d"
        static let before = Data("Generated original\n".utf8)
        private let scenario: Scenario
        private(set) var writes: [String] = []
        private(set) var contents = before
        private var tag = "\"before\""
        private var held: String?
        private var moved = false

        init(_ scenario: Scenario) { self.scenario = scenario }

        func expireLock() { held = nil }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) throws -> WebDAVHTTPResponse {
            guard let url = request.url, url.host == "cloud.example.test", let method = request.httpMethod,
                  let address = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("generated-user:generated-token".utf8).base64EncodedString()
            else { throw WebDAVFailure.unexpectedReply }
            let path = address.percentEncodedPath
            if address.query != nil {
                let graph = "/office/graph/v1beta1/drives/storage%24" + Self.account
                let allowed = [graph + "/root/permissions", graph + "/items/storage%24" + Self.account + "%21" + Self.node + "/permissions"]
                guard method == "GET", allowed.contains(path), address.queryItems == [.init(name: "$count", value: "true")]
                else { throw WebDAVFailure.unexpectedReply }
                if scenario == .sharingUnknown { return .init(status: 403) }
                let hasGrant = scenario == .sharingReported || (scenario == .grantWhileLocked && held != nil)
                let value = hasGrant ? #""@odata.count":1,"value":[{"id":"generated-share"}]"# : #""@odata.count":0"#
                return .init(status: 200, body: Data(#"{"@libre.graph.permissions.actions.allowedValues":["libre.graph/driveItem/permissions/read"],\#(value)}"#.utf8))
            }
            switch (method, path) {
            case ("GET", "/office/graph/v1.0/me"):
                return .init(status: 200, body: Data(#"{"id":"\#(Self.account)"}"#.utf8))
            case ("GET", "/office/graph/v1.0/me/drive"):
                return .init(status: 200, body: Data(#"{"id":"\#(Self.drive)","driveType":"personal","owner":{"user":{"id":"\#(Self.account)"}},"root":{"id":"\#(Self.drive)","webDavUrl":"https://cloud.example.test\#(Self.root)"}}"#.utf8))
            case ("PROPFIND", Self.root):
                let children = request.value(forHTTPHeaderField: "Depth") == "1" && !moved ? row(Self.named, folder: false) : ""
                return multistatus(row(Self.root, folder: true) + children)
            case ("PROPFIND", Self.named):
                if moved { return .init(status: 404) }
                return multistatus(row(path, folder: false))
            case ("PROPFIND", Self.byID):
                guard request.value(forHTTPHeaderField: "Depth") == "0", request.httpBody?.range(of: Data("<d:lockdiscovery/>".utf8)) != nil
                else { throw WebDAVFailure.unexpectedReply }
                return multistatus(row(path, folder: false, lock: held.map { discovery($0, acquired: false) } ?? ""))
            case ("GET", Self.byID), ("GET", Self.named):
                guard request.value(forHTTPHeaderField: "If-Match") == tag, statuses == [200], limit == contents.count
                else { throw WebDAVFailure.unexpectedReply }
                return .init(status: 200, body: contents, etag: tag)
            case ("LOCK", Self.byID):
                guard held == nil, writes.isEmpty, request.value(forHTTPHeaderField: "If-Match") == tag,
                      request.value(forHTTPHeaderField: "Depth") == "0", request.value(forHTTPHeaderField: "Timeout") == "Second-30"
                else { throw WebDAVFailure.unexpectedReply }
                writes.append(method)
                moved = scenario == .renamedWhileLocked
                held = scenario == .replacedLease ? Self.otherToken : Self.token
                let body = "<d:prop xmlns:d=\"DAV:\">\(discovery(Self.token, acquired: true))</d:prop>"
                return .init(status: 200, body: Data(body.utf8), lockToken: "<\(Self.token)>")
            case ("PUT", Self.byID):
                guard held == Self.token, writes == ["LOCK"], request.value(forHTTPHeaderField: "If-Match") == tag,
                      request.value(forHTTPHeaderField: "If") == "(<\(Self.token)>)", let payload = request.httpBody
                else { throw WebDAVFailure.unexpectedReply }
                writes.append(method)
                if scenario == .stalePUT { return .init(status: 412) }
                contents = payload
                tag = "\"updated\""
                if scenario == .lostPUT { throw WebDAVFailure.unexpectedReply }
                if scenario == .gatewayPUT { return .init(status: 502) }
                return .init(status: 204, etag: tag, createdFileID: Self.documentID)
            case ("UNLOCK", Self.byID):
                guard held == Self.token, request.value(forHTTPHeaderField: "Lock-Token") == "<\(Self.token)>"
                else { throw WebDAVFailure.unexpectedReply }
                writes.append(method)
                held = nil
                return .init(status: 204)
            default: throw WebDAVFailure.unexpectedReply
            }
        }

        private func row(_ path: String, folder: Bool, lock: String = "") -> String {
            let kind = folder ? "<d:collection/>" : ""
            let id = folder ? Self.directoryID : Self.documentID
            let length = folder ? "" : "<d:getcontentlength>\(contents.count)</d:getcontentlength>"
            let permissions = folder ? "RDNVCKZP" : "RDNVW"
            return """
                <d:response><d:href>\(path)</d:href><d:propstat><d:prop><d:resourcetype>\(kind)</d:resourcetype>
                \(length)<d:getetag>\(tag)</d:getetag><oc:fileid>\(id)</oc:fileid><oc:id>\(id)</oc:id>
                <oc:permissions>\(permissions)</oc:permissions>\(lock)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                """
        }

        private func discovery(_ token: String, acquired: Bool) -> String {
            let depth = acquired ? "<d:depth>\(scenario == .malformedLease ? "1" : "0")</d:depth>" : ""
            return """
                <d:lockdiscovery><d:activelock><d:lockscope><d:exclusive/></d:lockscope><d:locktype><d:write/></d:locktype>
                \(depth)<d:timeout>Second-30</d:timeout><d:locktoken><d:href>\(token)</d:href></d:locktoken></d:activelock></d:lockdiscovery>
                """
        }

        private func multistatus(_ rows: String) -> WebDAVHTTPResponse {
            .init(status: 207, body: Data("<d:multistatus xmlns:d=\"DAV:\" xmlns:oc=\"http://owncloud.org/ns\">\(rows)</d:multistatus>".utf8))
        }
    }
}
