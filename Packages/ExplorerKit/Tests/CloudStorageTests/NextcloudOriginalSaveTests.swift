import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import FileOperations
import Foundation
import Testing
@_spi(ApplicationOwnership) @testable import LocalStorage

@Suite struct NextcloudOriginalSaveTests {
    enum Scenario: CaseIterable, Sendable {
        case saved, savedWithoutNewTag, cancelledBeforeLock, concurrentLock, changedUnderSameTag, unknownLease, differentToken, differentOwner
        case lostLock, lostWrite, gatewayWrite, lostUnlock, staleWrite, lockedWrite, changedAfterRefusal

        var refusedWriteStatus: Int? {
            switch self {
            case .staleWrite, .changedAfterRefusal: 412
            case .lockedWrite: 423
            default: nil
            }
        }
    }

    @MainActor @Test(arguments: Scenario.allCases) func nextcloudOriginalSaveUsesOneCheckedWriteAndColdReadback(_ scenario: Scenario) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let wire = Wire(scenario)
        let server = try WebDAVServer(address: "https://cloud.example.test/nextcloud")
        let history = WebDAVOriginalSaveHistory(stateDirectory: area)
        let session = WebDAVSession(http: wire, serverChanges: .previewCheckedChanges, originalSaveProvider: .nextcloud)
        let page = try await session.connectNextcloud(to: server, username: "created", appPassword: "generated")
        let selected = try #require(page.items.first)
        let snapshot = try await session.readTextForEditing(selected, in: page)
        let witness = try #require(snapshot.draft)
        let edited = try TextDocumentValue.edited("Draft lines\n", format: snapshot.contents.format)
        #expect(witness.canReviewOriginalSave(in: page))
        let noChange = try await session.saveOriginalDraft(snapshot.contents, of: witness, in: page, history: history) { true }
        #expect(noChange.outcome == .noChanges && noChange.continuingDraft == nil)
        let successful = scenario == .saved || scenario == .savedWithoutNewTag

        let refusal: WebDAVFailure? = switch scenario {
        case .cancelledBeforeLock, .changedUnderSameTag, .staleWrite: .changed
        case .concurrentLock, .lockedWrite: .originalLocked
        case .unknownLease, .differentOwner: .originalSaveUnavailable
        default: nil
        }
        var continuation: WebDAVEditorDraft?
        if let refusal {
            await #expect(throws: refusal) {
                try await session.saveOriginalDraft(edited, of: witness, in: page, history: history) { scenario != .cancelledBeforeLock }
            }
        } else {
            let result = try await session.saveOriginalDraft(edited, of: witness, in: page, history: history) { true }
            #expect(result.outcome == (successful ? .saved : .needsReview))
            #expect((result.continuingDraft != nil) == (scenario == .saved))
            continuation = result.continuingDraft
        }

        let counters = await wire.counts
        #expect(counters.lock == ([.cancelledBeforeLock, .differentOwner].contains(scenario) ? 0 : 1))
        let bodySubmitted = successful || [.lostWrite, .gatewayWrite, .lostUnlock].contains(scenario)
        #expect(counters.put == (bodySubmitted || scenario.refusedWriteStatus != nil ? 1 : 0))
        #expect(counters.unlock == (successful || scenario.refusedWriteStatus != nil
            || [.changedUnderSameTag, .unknownLease, .lostUnlock].contains(scenario) ? 1 : 0))
        let expected = if bodySubmitted { edited.encoded }
            else if [.changedUnderSameTag, .changedAfterRefusal].contains(scenario) { Wire.collaboratorEdit }
            else { snapshot.contents.encoded }
        #expect(await wire.body == expected)
        let unknown = [.differentToken, .lostLock, .lostWrite, .gatewayWrite, .lostUnlock, .changedAfterRefusal].contains(scenario)
        let existing = try await session.pendingOriginalSaves(in: page, history: history)
        #expect(existing.count == (unknown ? 1 : 0))
        if let continuation {
            let fresh = try await session.list(page.folder)
            #expect(!witness.canReviewOriginalSave(in: fresh) && continuation.canReviewOriginalSave(in: fresh))
            let next = try TextDocumentValue.edited("Second draft lines\n", format: snapshot.contents.format)
            let result = try await session.saveOriginalDraft(next, of: continuation, in: fresh, history: history) { true }
            #expect(result.outcome == .saved && result.continuingDraft != nil)
            #expect(await wire.counts == Counts(lock: 2, put: 2, unlock: 2))
            #expect(await wire.body == next.encoded)
            #expect(try await session.pendingOriginalSaves(in: fresh, history: history).isEmpty)
        }
        guard unknown else { return }
        await session.disconnect()
        let coldHistory = WebDAVOriginalSaveHistory(stateDirectory: area)
        let cold = WebDAVSession(http: wire, serverChanges: .previewCheckedChanges, originalSaveProvider: .nextcloud)
        let reopened = try await cold.connectNextcloud(to: server, username: "created", appPassword: "generated")
        let coldRecords = try await cold.pendingOriginalSaves(in: reopened, history: coldHistory)
        let review = try #require(coldRecords.first)
        #expect(coldRecords.map(\.id) == existing.map(\.id) && review.displayName == "Original File.txt")
        if [.lostWrite, .gatewayWrite, .differentToken].contains(scenario) {
            #expect(try await cold.checkOriginalSave(review, in: reopened, history: coldHistory) == .locked)
            await wire.advanceToExpiry()
        }
        #expect(try await cold.checkOriginalSave(review, in: reopened, history: coldHistory)
            == (bodySubmitted ? .matchesDraft : scenario == .changedAfterRefusal ? .changed : .matchesOpenedVersion))
        if scenario == .lostLock {
            let retained = try await cold.readTextForEditing(try #require(reopened.items.first), in: reopened)
            await #expect(throws: WebDAVFailure.originalSaveNeedsReview) {
                try await cold.saveOriginalDraft(edited, of: try #require(retained.draft), in: reopened, history: coldHistory) { true }
            }
        }
        try await cold.clearOriginalSave(review, in: reopened, history: coldHistory)
        #expect(try await cold.pendingOriginalSaves(in: reopened, history: coldHistory).isEmpty)
        #expect(await wire.counts == counters)
    }

    @MainActor @Test func nextcloudReadOnlyPolicyAdmitsADraftWithoutOriginalSaveAuthority() async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let wire = Wire(.saved)
        let history = WebDAVOriginalSaveHistory(stateDirectory: area)
        let session = WebDAVSession(http: wire, serverChanges: .readOnly, originalSaveProvider: .nextcloud)
        let page = try await session.connectNextcloud(to: WebDAVServer(address: "https://cloud.example.test/nextcloud"),
            username: "created", appPassword: "generated")
        let snapshot = try await session.readTextForEditing(try #require(page.items.first), in: page)
        let originalBody = await wire.body
        #expect(snapshot.contents.encoded == originalBody && snapshot.draft == nil)
        await #expect(throws: WebDAVFailure.originalSaveUnavailable) {
            _ = try await session.pendingOriginalSaves(in: page, history: history)
        }
        #expect(await wire.counts == Counts())
    }

    @MainActor @Test(arguments: [Scenario.saved, .cancelledBeforeLock, .lostWrite, .changedUnderSameTag])
    func nextcloudRestoresEarlierTextThroughTheCheckedOriginal(_ scenario: Scenario) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let earlier = Data("Earlier checked bytes.\r\n".utf8)
        let wire = Wire(scenario, earlier: earlier)
        let server = try WebDAVServer(address: "https://cloud.example.test/nextcloud")
        let history = WebDAVOriginalSaveHistory(stateDirectory: area)
        let session = WebDAVSession(http: wire, serverChanges: .previewCheckedChanges, originalSaveProvider: .nextcloud)
        let page = try await session.connectNextcloud(to: server, username: "created", appPassword: "generated")
        let item = try #require(page.items.first)
        #expect(page.canRestoreEarlierNextcloudText(of: item))
        let versions = try await session.versionHistory(for: item, in: page)
        let version = try #require(versions.versions.first)
        #expect(version.id == Wire.earlierID && versions.canRestoreText(version))
        let unavailable = scenario == .cancelledBeforeLock || scenario == .changedUnderSameTag
        if unavailable {
            await #expect(throws: WebDAVFailure.changed) {
                try await session.restoreEarlierNextcloudText(id: version.id, from: versions, in: page, history: history) {
                    scenario != .cancelledBeforeLock
                }
            }
        } else {
            let result = try await session.restoreEarlierNextcloudText(id: version.id, from: versions, in: page, history: history) { true }
            #expect(result == (scenario == .saved ? .saved : .needsReview))
            #expect(await wire.body == earlier)
        }
        let counts = await wire.counts
        #expect(counts.lock == (scenario == .cancelledBeforeLock ? 0 : 1))
        #expect(counts.put == (unavailable ? 0 : 1))
        #expect(counts.unlock == ([.saved, .changedUnderSameTag].contains(scenario) ? 1 : 0))
        #expect(await wire.versionReads == (scenario == .cancelledBeforeLock ? 0 : 1))
        if scenario == .lostWrite {
            await session.disconnect()
            await wire.advanceToExpiry()
            let resumed = WebDAVSession(http: wire, serverChanges: .previewCheckedChanges, originalSaveProvider: .nextcloud)
            let reopened = try await resumed.connectNextcloud(to: server, username: "created", appPassword: "generated")
            let coldHistory = WebDAVOriginalSaveHistory(stateDirectory: area)
            let records = try await resumed.pendingOriginalSaves(in: reopened, history: coldHistory)
            let record = try #require(records.first)
            #expect(records.count == 1 && record.isVersionRestore && record.intent.earlierVersionID == Wire.earlierID)
            #expect(record.displayName == "Restore Earlier Version · Original File.txt")
            #expect(try await resumed.checkOriginalSave(record, in: reopened, history: coldHistory) == .matchesDraft)
            #expect(await wire.counts == counts)
        } else {
            #expect(try await session.pendingOriginalSaves(in: page, history: history).isEmpty)
        }
    }

    @MainActor @Test(arguments: [Scenario.saved, .lostWrite, .gatewayWrite, .differentOwner, .differentToken, .changedUnderSameTag,
        .staleWrite, .lockedWrite])
    func ownCloudOriginalSaveUsesTheExactDAVLeaseAndSeparateReview(_ scenario: Scenario) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let server = try WebDAVServer(address: "https://cloud.example.test/nextcloud")
        let wire = Wire(scenario, provider: .ownCloudServer)
        let history = WebDAVOriginalSaveHistory.ownCloudServer(stateDirectory: area)
        let other = WebDAVOriginalSaveHistory(stateDirectory: area)
        let session = WebDAVSession(http: wire, serverChanges: .qualifiedWrites, originalSaveProvider: .ownCloudServer)
        let page = try await session.connectOwnCloud(to: server, username: "created", appPassword: "generated")
        let selected = try #require(page.items.first)
        let snapshot = try await session.readTextForEditing(selected, in: page)
        let noWritePage = WebDAVSession(http: wire, serverChanges: .previewCheckedChanges, originalSaveProvider: .ownCloudServer)
        let preview = try await noWritePage.connectOwnCloud(to: server, username: "created", appPassword: "generated")
        let previewCopy = try await noWritePage.readTextForEditing(try #require(preview.items.first), in: preview)
        if scenario == .differentOwner { #expect(previewCopy.draft == nil) }
        else {
            let copyOnly = try #require(previewCopy.draft)
            #expect(copyOnly.showsOriginal(in: preview) && !copyOnly.canReviewOriginalSave(in: preview))
            await #expect(throws: WebDAVFailure.originalSaveUnavailable) {
                _ = try await noWritePage.saveOriginalDraft(previewCopy.contents, of: copyOnly, in: preview, history: history) { true }
            }
        }
        await noWritePage.disconnect()
        if scenario == .differentOwner {
            #expect(snapshot.draft == nil && snapshot.contents.encoded == Data("Old content\n".utf8))
            #expect(await wire.counts == Counts())
            return
        }
        let draft = try #require(snapshot.draft)
        let edited = try TextDocumentValue.edited("Draft lines\n", format: snapshot.contents.format)
        await #expect(throws: WebDAVFailure.originalSaveUnavailable) {
            _ = try await session.saveOriginalDraft(edited, of: draft, in: page, history: other) { true }
        }
        await #expect(throws: WebDAVFailure.changed) {
            _ = try await session.saveOriginalDraft(edited, of: draft, in: page, history: history) { false }
        }
        #expect(await wire.counts == Counts())
        if scenario == .changedUnderSameTag || scenario.refusedWriteStatus != nil {
            let error = scenario == .lockedWrite ? WebDAVFailure.originalLocked : .changed
            await #expect(throws: error) {
                _ = try await session.saveOriginalDraft(edited, of: draft, in: page, history: history) { true }
            }
            #expect(await wire.counts == Counts(lock: 1, put: scenario.refusedWriteStatus == nil ? 0 : 1, unlock: 1))
            #expect(try await session.pendingOriginalSaves(in: page, history: history).isEmpty)
            return
        }
        let result = try await session.saveOriginalDraft(edited, of: draft, in: page, history: history) { true }
        if scenario == .saved {
            #expect(result.outcome == .saved && result.continuingDraft != nil)
            #expect(await wire.body == edited.encoded)
            #expect(await wire.counts == Counts(lock: 1, put: 1, unlock: 1))
            #expect(try await session.pendingOriginalSaves(in: page, history: history).isEmpty)
            return
        }
        #expect(result.outcome == .needsReview && result.continuingDraft == nil)
        let existing = try #require(try await session.pendingOriginalSaves(in: page, history: history).first)
        let submitted = scenario == .lostWrite || scenario == .gatewayWrite
        #expect(await wire.counts == Counts(lock: 1, put: submitted ? 1 : 0, unlock: 0))
        await session.disconnect()
        await wire.advanceToExpiry()
        let cold = WebDAVSession(http: wire, serverChanges: .qualifiedWrites, originalSaveProvider: .ownCloudServer)
        let reopened = try await cold.connectOwnCloud(to: server, username: "created", appPassword: "generated")
        let records = try await cold.pendingOriginalSaves(in: reopened, history: history)
        #expect(records.map(\.id) == [existing.id])
        #expect(try await cold.checkOriginalSave(existing, in: reopened, history: history) == (submitted ? .matchesDraft : .matchesOpenedVersion))
        #expect(try await other.pending(account: existing.intent.account).isEmpty)
        #expect(await wire.counts == Counts(lock: 1, put: submitted ? 1 : 0, unlock: 0))
    }

    private struct Counts: Equatable, Sendable {
        var lock = 0
        var put = 0
        var unlock = 0
    }

    private actor Wire: WebDAVHTTP {
        static let collaboratorEdit = Data("Other edit!\n".utf8)
        static let root = "/nextcloud/remote.php/dav/files/created/"
        static let path = root + "Original%20File.txt"
        static let versions = "/nextcloud/remote.php/dav/versions/created/versions/42/"
        static let earlierID = "1725000000"
        static let token = "opaquelocktoken:00000000-0000-4000-8000-000000000001"
        static let other = "opaquelocktoken:00000000-0000-4000-8000-000000000002"
        let scenario: Scenario
        let provider: WebDAVProvider
        let earlier: Data?
        private(set) var versionReads = 0
        private(set) var body = Data("Old content\n".utf8)
        private(set) var counts = Counts()
        private var locked = false
        private var tag = #""opened""#

        init(_ scenario: Scenario, provider: WebDAVProvider = .nextcloud, earlier: Data? = nil) {
            self.scenario = scenario
            self.provider = provider
            self.earlier = earlier
        }

        func advanceToExpiry() {
            locked = false
            tag = #""expired""#
        }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) async throws -> WebDAVHTTPResponse {
            try Task.checkCancellation()
            let url = try #require(request.url)
            #expect(url.host() == "cloud.example.test" && url.scheme == "https")
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Basic " + Data("created:generated".utf8).base64EncodedString())
            switch (request.httpMethod, url.path(percentEncoded: true)) {
            case ("GET", "/nextcloud/ocs/v1.php/cloud/user"):
                return .init(status: 200, body: Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"created"}}}"#.utf8))
            case ("PROPFIND", Self.root):
                let listing = request.value(forHTTPHeaderField: "Depth") == "1"
                let scope = provider == .ownCloudServer ? "<o:owner-id>created</o:owner-id><o:share-types/>" : ""
                let root = row(Self.root, properties: "<d:resourcetype><d:collection/></d:resourcetype><o:fileid>10</o:fileid><o:id>10fixture</o:id><o:permissions>GCK</o:permissions>" + scope)
                return report(root + (listing ? file(discovery: false, owner: false) : ""))
            case ("PROPFIND", Self.path):
                let requestBody = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                if provider == .ownCloudServer { #expect(!requestBody.contains("<nc:lock/>")) }
                return report(file(discovery: requestBody.contains("<d:lockdiscovery/>"), owner: requestBody.contains("<oc:owner-id/>")))
            case ("PROPFIND", let path) where earlier != nil && (path == Self.versions || path == Self.versions + Self.earlierID):
                guard let earlier else { throw WebDAVFailure.unexpectedReply }
                let listing = path == Self.versions
                #expect(request.value(forHTTPHeaderField: "Depth") == (listing ? "1" : "0"))
                let revision = row(Self.versions + Self.earlierID, properties:
                    "<d:resourcetype/><d:getetag>\(Self.earlierID)</d:getetag><d:getcontentlength>\(earlier.count)</d:getcontentlength>")
                let root = row(Self.versions, properties: "<d:resourcetype><d:collection/></d:resourcetype>")
                return report(listing ? root + revision : revision)
            case ("GET", let path) where earlier != nil && path == Self.versions + Self.earlierID:
                guard let earlier else { throw WebDAVFailure.unexpectedReply }
                #expect(statuses == [200] && limit == earlier.count && request.value(forHTTPHeaderField: "If-Match") == nil)
                versionReads += 1
                return .init(status: 200, body: earlier, etag: Self.earlierID)
            case ("GET", Self.path):
                #expect(request.value(forHTTPHeaderField: "If-Match") == tag && statuses == [200] && limit == body.count)
                return .init(status: 200, body: body, etag: tag)
            case ("LOCK", Self.path):
                counts.lock += 1
                #expect(request.value(forHTTPHeaderField: "If-Match") == tag)
                #expect(request.value(forHTTPHeaderField: "Depth") == "0" && request.value(forHTTPHeaderField: "Timeout") == "Second-30")
                #expect(!locked)
                if scenario == .concurrentLock { return .init(status: 423) }
                if scenario == .lostLock { throw WebDAVFailure.unavailable }
                locked = true
                if provider == .nextcloud { tag = #""lease""# }
                if scenario == .changedUnderSameTag { body = Data("Other edit!\n".utf8) }
                return .init(status: 200, lockToken: "<" + Self.token + ">")
            case ("PUT", Self.path):
                counts.put += 1
                #expect(locked && request.value(forHTTPHeaderField: "If-Match") == tag)
                #expect(request.value(forHTTPHeaderField: "If") == "(<" + Self.token + ">)")
                #expect(request.httpBody == (earlier ?? Data((counts.put == 1 ? "Draft lines\n" : "Second draft lines\n").utf8)))
                if let status = scenario.refusedWriteStatus {
                    if scenario == .changedAfterRefusal { body = Self.collaboratorEdit }
                    return .init(status: status)
                }
                body = try #require(request.httpBody)
                if provider == .ownCloudServer { tag = #""revision-\#(counts.put)""# }
                if scenario == .lostWrite { throw WebDAVFailure.unavailable }
                if scenario == .gatewayWrite { return .init(status: 502) }
                return .init(status: 204, etag: tag)
            case ("UNLOCK", Self.path):
                counts.unlock += 1
                #expect(locked && request.value(forHTTPHeaderField: "Lock-Token") == "<" + Self.token + ">")
                locked = false
                if provider == .nextcloud { tag = scenario == .savedWithoutNewTag ? #""opened""# : #""unlocked-\#(counts.unlock)""# }
                if scenario == .lostUnlock { throw WebDAVFailure.unavailable }
                return .init(status: 204)
            default:
                Issue.record("Unexpected generated request")
                throw WebDAVFailure.unexpectedReply
            }
        }

        private func file(discovery: Bool, owner: Bool) -> String {
            let permissions = provider == .ownCloudServer ? "RDNVW" : "GRWN"
            var properties = """
                <d:resourcetype/><d:getcontentlength>\(body.count)</d:getcontentlength><d:getetag>\(tag)</d:getetag>
                <o:fileid>42</o:fileid><o:id>42fixture</o:id><o:permissions>\(permissions)</o:permissions>
                """
            if earlier != nil { properties += "<d:getlastmodified>Sun, 15 Jun 2025 15:06:40 GMT</d:getlastmodified>" }
            if discovery || owner {
                let account = scenario == .differentOwner ? "someone-else" : "created"
                properties += "<o:owner-id>\(account)</o:owner-id><o:share-types/>"
            }
            if discovery {
                if provider == .nextcloud { properties += "<n:mount-type/><n:lock>\(locked ? "1" : "")</n:lock>" }
                if locked {
                    let lease = scenario == .differentToken ? Self.other : Self.token
                    let timeout = scenario == .unknownLease ? "0" : "30", dav = scenario == .unknownLease ? "Infinite" : "Second-30"
                    let depth = provider == .ownCloudServer ? "0" : "1"
                    if provider == .nextcloud {
                        properties += "<n:lock-owner-type>2</n:lock-owner-type><n:lock-timeout>\(timeout)</n:lock-timeout>"
                    }
                    properties += """
                        <d:lockdiscovery><d:activelock><d:lockscope><d:exclusive/></d:lockscope><d:locktype><d:write/></d:locktype>
                        <d:lockroot><d:href>\(Self.root)Original File.txt</d:href></d:lockroot><d:depth>\(depth)</d:depth><d:timeout>\(dav)</d:timeout>
                        <d:locktoken><d:href>\(lease)</d:href></d:locktoken></d:activelock></d:lockdiscovery>
                        """
                } else { properties += "<d:lockdiscovery/>" }
            }
            return row(Self.path, properties: properties)
        }

        private func row(_ href: String, properties: String) -> String {
            "<d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(properties)</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>"
        }

        private func report(_ rows: String) -> WebDAVHTTPResponse {
            .init(status: 207, body: Data("""
                <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns" xmlns:n="http://nextcloud.org/ns">\(rows)</d:multistatus>
                """.utf8))
        }
    }
}
