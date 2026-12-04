import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import Foundation
import FileOperations
import Testing
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import LocalStorage

@Suite struct NextcloudTests {
    private static let serverName = "https://cloud.example.test/nextcloud"
    private static let ownRoot = "/nextcloud/remote.php/dav/files/generated%2Buid/"
    private static let searchPath = "/nextcloud/remote.php/dav/"
    private static let approvalPath = "/nextcloud/index.php/login/v2"
    private static let pollPath = "/nextcloud/index.php/login/v2/poll"
    private static let profilePath = "/nextcloud/ocs/v1.php/cloud/user?format=json"
    private static let profileBody = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"generated+uid"}}}"#.utf8)
    private static let credentials = Data(#"{"server":"https://cloud.example.test/nextcloud/","loginName":"generated@example.test","appPassword":"generated-app-password"}"#.utf8)

    @Test func decodesOnlyCommentsForTheCheckedNextcloudFile() throws {
        let server = try WebDAVServer(address: Self.serverName)
        let route = ["remote.php", "dav", "comments", "files", "42"]
        let prefix = "/nextcloud/" + route.joined(separator: "/")
        func properties(_ id: Int, objectID: String = "42") -> String {
            """
            <o:id>\(id)</o:id><o:objectId>\(objectID)</o:objectId><o:objectType>files</o:objectType><o:verb>comment</o:verb>
            <o:message>Review &amp; revise.</o:message><o:actorDisplayName>Generated User</o:actorDisplayName>
            <o:creationDateTime>2026-12-01T12:00:00+00:00</o:creationDateTime><o:isUnread>true</o:isUnread><o:parentId>2</o:parentId>
            <o:mentions><o:mention><o:mentionId>discarded</o:mentionId></o:mention></o:mentions>
            """
        }
        func row(_ id: Int, objectID: String = "42", href: String? = nil, status: Int = 200) -> String {
            """
            <d:response><d:href>\(href ?? prefix + "/" + String(id))</d:href><d:propstat><d:prop>
            \(properties(id, objectID: objectID))
            </d:prop><d:status>HTTP/1.1 \(status) Result</d:status></d:propstat></d:response>
            """
        }
        func decode(_ rows: String) throws -> NextcloudComments {
            let xml = #"<d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">"# + rows + "</d:multistatus>"
            return try NextcloudComments.decode(Data(xml.utf8), on: server, route: route, fileID: "42")
        }
        let report = try decode(row(7) + "<d:response><o:comment>" + properties(8) + "</o:comment></d:response>")
        #expect(report.comments.count == 2 && !report.hasMore)
        let first = try #require(report.comments.first)
        #expect(first.author == "Generated User" && first.message == "Review & revise." && first.date != nil)
        #expect(first.unread == true && first.isReply)
        let partial = try decode((1...11).map { row($0) }.joined())
        #expect(partial.comments.count == 10 && partial.hasMore)
        #expect(try decode("").comments.isEmpty)
        for invalid in [row(7, objectID: "43"), row(7, href: prefix + "/8"), row(7, href: "https://other.example.test" + prefix + "/7"),
                        row(7, status: 404), row(7) + row(7), (1...12).map { row($0) }.joined()] {
            #expect(throws: WebDAVFailure.unexpectedReply) { try decode(invalid) }
        }
    }

    @Test func boundsNextcloudItemActivityToTheSelectedObject() throws {
        func data(_ rows: String, status: Int = 200) -> Data {
            Data(#"{"ocs":{"meta":{"status":"ok","statuscode":\#(status)},"data":[\#(rows)]}}"#.utf8)
        }
        let safe = #"{"activity_id":1,"object_type":"files","object_id":42,"subject":"File changed","datetime":"2026-12-01T12:00:00+00:00","objects":[]}"#
        let grouped = #"{"activity_id":2,"object_type":"files","object_id":42,"subject":"Multiple files","objects":{"42":"File","43":"Other"}}"#
        let injected = #"{"activity_id":3,"object_type":"files","object_id":42,"subject":"Untrusted\u202Etext"}"#
        let report = try NextcloudItemActivity.decode(data([safe, grouped, injected].joined(separator: ",")), for: "42")
        #expect(report.isPartial && report.events.map(\.subject) == ["File changed"] && report.events.first?.date != nil)
        let empty = try NextcloudItemActivity.decode(data(""), for: "42")
        #expect(empty.events.isEmpty && !empty.isPartial)
        #expect(throws: WebDAVFailure.unexpectedReply) { try NextcloudItemActivity.decode(data(safe, status: 503), for: "42") }
        #expect(throws: WebDAVFailure.unexpectedReply) {
            try NextcloudItemActivity.decode(data(Array(repeating: safe, count: 17).joined(separator: ",")), for: "42")
        }
    }

    @Test func checksExactNextcloudCommentReadback() throws {
        let server = try WebDAVServer(address: Self.serverName)
        let route = ["remote.php", "dav", "comments", "files", "42"]
        func verify(actor: String, path: String, object: String = "42", message: String = "Keep the exact bytes.") throws {
            let xml = """
                <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns">
                <d:response><d:href>\(path)</d:href><d:propstat><d:prop>
                <o:id>7</o:id><o:objectId>\(object)</o:objectId><o:objectType>files</o:objectType>
                <o:verb>comment</o:verb><o:message>\(message)</o:message>
                <o:actorType>users</o:actorType><o:actorId>\(actor)</o:actorId><o:parentId>0</o:parentId>
                </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
                </d:multistatus>
                """
            try NextcloudComments.confirmPost(Data(xml.utf8), on: server, route: route, fileID: "42",
                commentID: "7", actor: "generated+uid", message: "Keep the exact bytes.")
        }
        let path = "/nextcloud/remote.php/dav/comments/files/42/7"
        try verify(actor: "generated+uid", path: path)
        #expect(throws: WebDAVFailure.unexpectedReply) { try verify(actor: "someone", path: path) }
        #expect(throws: WebDAVFailure.unexpectedReply) { try verify(actor: "generated+uid", path: path + "0") }
        #expect(throws: WebDAVFailure.unexpectedReply) { try verify(actor: "generated+uid", path: path, object: "43") }
        #expect(throws: WebDAVFailure.unexpectedReply) { try verify(actor: "generated+uid", path: path, message: "Trim or replace") }
        #expect(!NextcloudComments.acceptsPost("") && !NextcloudComments.acceptsPost("a\nb"))
        #expect(!NextcloudComments.acceptsPost(String(repeating: "é", count: 257)))
    }

    // These scripted requests use the injected Debug transport.
    #if DEBUG
    enum SetupReply: CaseIterable, Sendable {
        case ready, maintenance, upgrade, incomplete, invalid, tooLarge, redirect, ownCloudReady, ownCloudVersionHidden, nextcloudVersionMissing
    }

    @Test(arguments: SetupReply.allCases)
    func checksOnlyClassicWebDAVPublicInstallationStatus(_ reply: SetupReply) async throws {
        let server = try WebDAVServer(address: Self.serverName)
        let provider: WebDAVProvider = [.ownCloudReady, .ownCloudVersionHidden].contains(reply) ? .ownCloudServer : .nextcloud
        let version = if reply == .ownCloudReady { "11.0.0" }
            else if [.ownCloudVersionHidden, .nextcloudVersionMissing].contains(reply) { "" } else { "35.0.2" }
        let session = WebDAVSession(generatedRequest: { request, statuses, limit in
            #expect(request.url?.absoluteString == Self.serverName + "/status.php" && request.httpMethod == "GET")
            #expect(request.httpBody == nil && request.value(forHTTPHeaderField: "Authorization") == nil)
            #expect(request.value(forHTTPHeaderField: "Cookie") == nil && request.value(forHTTPHeaderField: "Accept") == "application/json")
            #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" && statuses == [200] && limit == 16 << 10)
            if reply == .redirect { return (302, Data(), nil, nil) }
            if reply == .tooLarge { return (200, Data(count: limit + 1), nil, nil) }
            if reply == .invalid { return (200, Data(#"{"versionstring":"35.0.2","installed":true}"#.utf8), nil, nil) }
            let status = #"{"versionstring":"\#(version)","installed":\#(reply != .incomplete),"maintenance":\#(reply == .maintenance),"needsDbUpgrade":\#(reply == .upgrade)}"#
            return (200, Data(status.utf8), nil, nil)
        })
        let expected: WebDAVInstallationStatus.State?
        switch reply {
        case .ready, .ownCloudReady, .ownCloudVersionHidden: expected = .ready
        case .maintenance: expected = .maintenance
        case .upgrade: expected = .requiresUpgrade
        case .incomplete: expected = .notInstalled
        case .invalid, .tooLarge, .redirect, .nextcloudVersionMissing: expected = nil
        }
        if let expected {
            let status = try await session.checkInstallation(at: server, provider: provider)
            #expect(status.version == (version.isEmpty ? nil : version) && status.state == expected)
        } else {
            let failure: WebDAVFailure = switch reply {
            case .tooLarge: .responseLimit
            case .redirect: .differentServer
            default: .unexpectedReply
            }
            await #expect(throws: failure) { _ = try await session.checkInstallation(at: server, provider: provider) }
        }
    }
    #endif

    @Test func draftComparisonRequiresTheOriginalFileIdentityOrItsExactVersion() {
        func item(path: [String] = ["Notes.txt"], id: String? = "7", instance: String? = "7oc-generated",
                  etag: String = #""old""#, bytes: Int64 = 14, binding: WebDAVFileVersionBinding = .fileID) -> WebDAVItem {
            .init(.init(path: path, isFolder: false, byteCount: bytes, modifiedAt: nil, etag: .init(etag), fileID: id,
                        instanceFileID: instance, permissions: nil, quotaAvailable: nil, quotaUsed: nil, isFavorite: nil),
                location: nil, versionBinding: binding)
        }
        let original = item()
        #expect(item(etag: #""new""#, bytes: 21).matchesDraftOriginal(original))
        #expect(!item(id: "8").matchesDraftOriginal(original))
        #expect(!item(instance: "7oc-another").matchesDraftOriginal(original))
        #expect(!item(instance: nil).matchesDraftOriginal(original))
        #expect(!item(path: ["Other.txt"]).matchesDraftOriginal(original))
        let identifierOnly = item(instance: nil)
        #expect(item(instance: nil).matchesDraftOriginal(identifierOnly))
        #expect(!item(instance: nil, etag: #""new""#).matchesDraftOriginal(identifierOnly))
        let standard = item(id: nil, instance: nil, binding: .pathAndStrongTag)
        #expect(item(id: nil, instance: nil, binding: .pathAndStrongTag).matchesDraftOriginal(standard))
        #expect(!item(id: nil, instance: nil, etag: #""new""#, binding: .pathAndStrongTag).matchesDraftOriginal(standard))
    }

    @Test func nextcloudTrashFormerFolderRequiresTheExactDeletedNameAndOrdinarySegments() {
        func parent(_ location: String?) -> [String]? {
            NextcloudTrashEntry(name: "Deleted file.txt", isFolder: false, byteCount: 4, deletedAt: Date(timeIntervalSince1970: 1_725_000_000),
                originalLocation: location, leaf: "Deleted%20file.txt.d1725000000", fileID: "51", instanceID: "51oc-generated", tag: nil).formerParent
        }
        #expect(parent("Deleted file.txt") == [])
        #expect(parent("/Reports/Old Items/Deleted file.txt") == ["Reports", "Old%20Items"])
        #expect(parent("Caf\u{e9}/Deleted file.txt") == ["Caf%C3%A9"])
        for invalid in [nil, "", "Reports/Other File.txt", "Reports/Deleted%20file.txt", "//Reports/Deleted file.txt",
                        "../Deleted file.txt", "%2E%2E/Deleted file.txt", "Reports%2fDaily/Deleted file.txt",
                        "Reports\\Daily/Deleted file.txt", "Reports/Deleted file.txt/"] {
            #expect(parent(invalid) == nil)
        }
    }

    @Test func rejectsAmbiguousAndUntrustedAddresses() throws {
        let server = try WebDAVServer(address: "CLOUD.EXAMPLE.TEST:443/nextcloud/")
        #expect(server == (try WebDAVServer(address: Self.serverName)))
        #expect(server.visibleAddress == "cloud.example.test/nextcloud")
        #expect(try WebDAVServer(address: "https://[::1]:9030/nextcloud").visibleAddress == "[::1]:9030/nextcloud")
        #expect(try server.endpoint(["remote.php", "dav"]).absoluteString == Self.serverName + "/remote.php/dav")
        for address in [
            "http://cloud.example.test/nextcloud",
            "https://generated:password@cloud.example.test/nextcloud",
            "https://cloud.example.test/nextcloud?query=1",
            "https://cloud.example.test/nextcloud#fragment",
            "https://cloud.example.test/a/%2E%2E/nextcloud",
            "https://cloud.example.test/nextcloud/%252fshared",
            "https://cloud.example.test/nextcloud//more",
        ] {
            #expect(throws: WebDAVFailure.invalidAddress) { try WebDAVServer(address: address) }
        }
        #expect(WebDAVServer.wireSegment("A+B % café") == "A%2BB%20%25%20caf%C3%A9")
        #expect(try server.flowURL(Self.serverName + "/login?from=app", permitsQuery: true).query() == "from=app")
        for address in [
            "https://elsewhere.example.test/nextcloud/poll",
            "https://cloud.example.test:444/nextcloud/poll",
            "https://cloud.example.test/nextcloud-other/poll",
            "https://cloud.example.test/nextcloud/poll?secret=1",
        ] {
            #expect(throws: WebDAVFailure.differentServer) { try server.flowURL(address, permitsQuery: false) }
        }
    }

    @Test func importsKnownNextcloudLinksAsTheSameHTTPSInstallation() throws {
        let links = [
            "https://CLOUD.EXAMPLE.TEST:443/nextcloud/index.php/apps/files/?dir=%2FProjects&fileid=45",
            Self.serverName + "/apps/files?view=files&scrollto=45",
            Self.serverName + "/index.php/f/42",
            Self.serverName + "/remote.php/dav/",
            Self.serverName + "/remote.php/dav/files/generated%2Buid/",
        ]
        for link in links {
            let imported = try WebDAVServer.nextcloudInstallationAddress(fromLink: link)
            let normalized = try #require(imported)
            #expect(normalized == Self.serverName)
            let server = try WebDAVServer(address: normalized)
            #expect(try server.endpoint(["index.php", "login", "v2"]).path == Self.approvalPath)
        }
        #expect(try WebDAVServer.nextcloudInstallationAddress(fromLink: "https://[::1]:9600/Next%20Cloud/apps/files/")
            == "https://[::1]:9600/Next%20Cloud")
        #expect(try WebDAVServer.nextcloudInstallationAddress(fromLink: Self.serverName) == nil)
        #expect(try WebDAVServer.nextcloudInstallationAddress(fromLink: Self.serverName + "/s/generated-share") == nil)
        for link in [Self.serverName + "/apps/files?token=generated", Self.serverName + "/apps/files?dir=a&dir=b",
                     Self.serverName + "/index.php/f/001", Self.serverName + "/index.php/f/41?redirect=another",
                     Self.serverName + "/remote.php/dav/files/name/actual.txt",
                     Self.serverName + "/remote.php/dav/files/name/remote.php/dav"] {
            #expect(throws: WebDAVFailure.invalidAddress) { try WebDAVServer.nextcloudInstallationAddress(fromLink: link) }
        }
        for link in ["http://cloud.example.test/apps/files", "https://user:pass@cloud.example.test/apps/files",
                     Self.serverName + "/../apps/files", Self.serverName + "/apps/files#secret", Self.serverName + "/%2f/apps/files"] {
            #expect(try WebDAVServer.nextcloudInstallationAddress(fromLink: link) == nil)
        }
    }

    @MainActor @Test func browserApprovalUsesOwnUIDAndNavigatesOnlyTheCheckedListing() async throws {
        let first = Self.folder(Self.ownRoot) + Self.folder(Self.ownRoot + "Reports/")
            + Self.file(Self.ownRoot + "A%2BB%20report.txt", extra: "<d:getcontentlength>0</d:getcontentlength>")
        let child = Self.folder(Self.ownRoot + "Reports/")
            + Self.file(Self.ownRoot + "Reports/Checked.txt", extra: "<d:getcontentlength>2</d:getcontentlength>")
        let transport = ScriptedHTTP([
            .init("POST", Self.approvalPath, .init(status: 200, body: Self.approval())),
            .init("POST", Self.pollPath, .init(status: 404), next: .poll),
            .init("POST", Self.pollPath, .init(status: 200, body: Self.credentials), next: .poll),
            .init("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile),
            .init("PROPFIND", Self.ownRoot, Self.listing(first), next: .listing),
            .init("PROPFIND", Self.ownRoot + "Reports/", Self.listing(child), next: .listing),
            .init("PROPFIND", Self.ownRoot, Self.listing(first), next: .listing),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let server = try WebDAVServer(address: Self.serverName)
        var approvalEvents: [String] = []
        let root = try await session.connect(to: server, approvalAccepted: {
            approvalEvents.append("accepted")
        }) { url in
            approvalEvents.append("open")
            #expect(url.absoluteString == Self.serverName + "/index.php/login/v2/flow/generated")
            return true
        }
        #expect(approvalEvents == ["open", "accepted"])
        #expect(root.folder.isRoot)
        #expect(root.items.map(\.name) == ["Reports", "A+B report.txt"])
        #expect(root.items.last?.byteCount == 0)
        #expect(root.items.last?.resource?.etag?.isStrong == true)
        let reports = try #require(root.items.first)
        let loaded = try await session.openFolder(reports, from: root)
        #expect(loaded.path.map(\.name) == ["Nextcloud", "Reports"])
        #expect(loaded.items.map(\.name) == ["Checked.txt"])
        await #expect(throws: WebDAVFailure.changed) { try await session.openFolder(reports, from: root) }
        let restored = try await session.list(root.folder)
        #expect(restored.folder == root.folder)
        #expect(restored.id != root.id)
        await session.disconnect()
        await #expect(throws: WebDAVFailure.changed) { try await session.list(root.folder) }
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test func stoppedBrowserApprovalDiscardsALateAppPassword() async throws {
        let waiting = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let transport = ScriptedHTTP([
            .init("POST", Self.approvalPath, .init(status: 200, body: Self.approval())),
            .init("POST", Self.pollPath, .init(status: 200, body: Self.credentials), next: .poll),
        ], beforePollReply: {
            await withCheckedContinuation { continuation in
                if case .terminated = waiting.continuation.yield(continuation) { continuation.resume() }
            }
        })
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let server = try WebDAVServer(address: Self.serverName)
        var opened = 0
        var accepted = 0
        let connect = Task {
            defer { waiting.continuation.finish() }
            return try await session.connect(to: server, approvalAccepted: { accepted += 1 }) { _ in
                opened += 1
                return true
            }
        }
        defer {
            connect.cancel()
            waiting.continuation.finish()
        }
        var replies = waiting.stream.makeAsyncIterator()
        let release = try #require(await replies.next())
        connect.cancel()
        release.resume()
        await #expect(throws: CancellationError.self) { _ = try await connect.value }
        #expect(opened == 1 && accepted == 0)
        #expect(await transport.remaining == 0)
        let vault = WebDAVSavedConnections(backend: GeneratedLoginKeychain())
        await #expect(throws: WebDAVFailure.changed) { _ = try await session.rememberConnection(in: vault) }
    }

    @Test func appPasswordSignInBindsTheCanonicalAccountAndReopensOnlyTheSameServer() async throws {
        let server = try WebDAVServer(address: Self.serverName)
        let listing = Self.listing(Self.folder(Self.ownRoot) + Self.file(Self.ownRoot + "Report.txt"))
        let steps: [ScriptedHTTP.Step] = [
            .init("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile),
            .init("PROPFIND", Self.ownRoot, listing, next: .listing),
        ]
        let transport = ScriptedHTTP(steps)
        let session = WebDAVSession(http: transport, serverChanges: .readOnly)
        let initial = try await session.connectNextcloud(to: server,
            username: "generated@example.test", appPassword: "generated-app-password")
        #expect(initial.folder.provider == .nextcloud && initial.folder.isRoot && initial.items.map(\.name) == ["Report.txt"])
        #expect(initial.reconnectIdentity.canReopenSameAccount && initial.serverChanges == .readOnly)
        let vault = WebDAVSavedConnections(backend: GeneratedLoginKeychain())
        try await session.rememberConnection(in: vault)
        await session.disconnect()
        #expect(await transport.remaining == 0)

        let freshTransport = ScriptedHTTP(steps)
        let fresh = WebDAVSession(http: freshTransport, serverChanges: .readOnly)
        let other = try WebDAVServer(address: "https://elsewhere.example.test/nextcloud")
        await #expect(throws: WebDAVFailure.reconnectAccountChanged) {
            try await fresh.connectNextcloud(to: other, username: "generated@example.test",
                appPassword: "generated-app-password", matching: initial.reconnectIdentity)
        }
        #expect(await freshTransport.remaining == steps.count)
        let reopened = try await fresh.connectSaved(.nextcloud, from: vault, matching: initial.reconnectIdentity)
        #expect(reopened.reconnectIdentity == initial.reconnectIdentity && reopened.folder.connectionID != initial.folder.connectionID)
        #expect(await freshTransport.remaining == 0)
        await fresh.disconnect()

        let changed = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"other-account"}}}"#.utf8)
        let wrongAccount = ScriptedHTTP([
            .init("GET", Self.profilePath, .init(status: 200, body: changed), next: .profile),
        ])
        let reconnect = WebDAVSession(http: wrongAccount)
        await #expect(throws: WebDAVFailure.reconnectAccountChanged) {
            try await reconnect.connectNextcloud(to: server, username: "generated@example.test",
                appPassword: "generated-app-password", matching: initial.reconnectIdentity)
        }
        #expect(await wrongAccount.remaining == 0)
    }

    @MainActor @Test func refusesRedirectedPollAndUnexpectedServerBeforeUsingCredentials() async throws {
        let server = try WebDAVServer(address: Self.serverName)
        let redirect = ScriptedHTTP([
            .init("POST", Self.approvalPath, .init(status: 200, body: Self.approval(
                poll: "https://other.example.test/nextcloud/index.php/login/v2/poll"))),
        ])
        var opened = false
        let first = WebDAVSession(http: redirect, pollInterval: .zero)
        await #expect(throws: WebDAVFailure.differentServer) {
            try await first.connect(to: server) { _ in opened = true; return true }
        }
        #expect(!opened)
        let wrong = Data(#"{"server":"https://cloud.example.test/other","loginName":"generated","appPassword":"generated"}"#.utf8)
        let mismatched = ScriptedHTTP([
            .init("POST", Self.approvalPath, .init(status: 200, body: Self.approval())),
            .init("POST", Self.pollPath, .init(status: 200, body: wrong), next: .poll),
        ])
        let second = WebDAVSession(http: mismatched, pollInterval: .zero)
        await #expect(throws: WebDAVFailure.differentServer) { try await second.connect(to: server) { _ in true } }
        #expect(await mismatched.remaining == 0)
    }

    @Test(arguments: [true, false])
    func separateFolderTabKeepsTheAccountAndRequiresTheFinalChildIdentity(matches: Bool) async throws {
        let path = Self.ownRoot + "Reports/"
        let reports = Self.folder(path, id: "11")
        let directory = reports + Self.file(path + "Checked.txt", extra: "<d:getcontentlength>2</d:getcontentlength>")
        let parent = Self.folder(Self.ownRoot)
        let steps = Self.connectedSteps(row: reports) + [
            .init("PROPFIND", Self.ownRoot, Self.listing(parent), next: .inspect),
            .init("PROPFIND", path, Self.listing(directory), next: .listing),
            .init("PROPFIND", Self.ownRoot, Self.listing(parent), next: .inspect),
            .init("PROPFIND", path, Self.listing(matches ? reports : Self.folder(path, id: "12")), next: .inspect)
        ]
        let transport = ScriptedHTTP(steps + (matches ? [.init("PROPFIND", path, Self.listing(directory), next: .listing)] : []))
        let origin = WebDAVSession(http: transport, pollInterval: .zero, serverChanges: .readOnly)
        let page = try await origin.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let selected = try #require(page.items.first)
        #expect(page.canOpenFolderInNewTab(selected))
        await #expect(throws: WebDAVFailure.changed) { try await origin.openFolderInNewTab(selected, in: page) { false } }
        if matches {
            let opened = try await origin.openFolderInNewTab(selected, in: page)
            #expect(opened.page.folder.connectionID != page.folder.connectionID)
            #expect(opened.page.reconnectIdentity == page.reconnectIdentity)
            #expect(opened.page.serverChanges == .readOnly)
            #expect(opened.page.path.map(\.name) == ["Nextcloud", "Reports"])
            #expect(opened.page.items.map(\.name) == ["Checked.txt"])
            await origin.disconnect()
            let refreshed = try await opened.session.list(opened.page.folder)
            #expect(refreshed.items.map(\.name) == ["Checked.txt"])
            await opened.session.disconnect()
        } else {
            await #expect(throws: WebDAVFailure.changed) { try await origin.openFolderInNewTab(selected, in: page) }
            await origin.disconnect()
        }
        #expect(await transport.remaining == 0)
    }

    @Test(arguments: [true, false])
    func browserAddressUsesTheSelectedInstanceFileIDAfterAMetadataOnlyCheck(matches: Bool) async throws {
        let name = Self.ownRoot + "A%2BB%20report.txt"
        let selected = Self.file(name, extra: "<o:id>00000042oc-tested</o:id><o:permissions>G</o:permissions>")
        let observed = matches ? selected : selected.replacingOccurrences(of: "00000042oc-tested", with: "00000042oc-other")
        let transport = ScriptedHTTP(Self.connectedSteps(row: selected) + [
            .init("PROPFIND", name, Self.listing(observed), next: .inspect),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let file = try #require(page.items.first)
        #expect(file.canOpenInNextcloud)
        if matches {
            let address = try await session.nextcloudBrowserAddress(for: file, in: page)
            #expect(address.absoluteString == Self.serverName + "/index.php/f/42")
        } else {
            await #expect(throws: WebDAVFailure.changed) { try await session.nextcloudBrowserAddress(for: file, in: page) }
        }
        #expect(await transport.remaining == 0)
    }

    @Test(arguments: [true, false])
    func currentFolderAddressChecksTheDisplayedFolderIdentity(matches: Bool) async throws {
        let path = Self.ownRoot + "Reports/"
        let listed = Self.folder(path, id: "71").replacingOccurrences(of: "RCK", with: "RGCK")
        let observed = matches ? listed : listed.replacingOccurrences(of: "00000071oc-tested", with: "00000071oc-replaced")
        let transport = ScriptedHTTP(Self.connectedSteps(row: listed) + [
            .init("PROPFIND", path, Self.listing(listed), next: .listing),
            .init("PROPFIND", path, Self.listing(observed), next: .inspect),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let root = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let page = try await session.openFolder(try #require(root.items.first), from: root)
        #expect(page.canOpenFolderInNextcloud)
        await #expect(throws: WebDAVFailure.changed) { try await session.nextcloudFolderAddress(in: root) }
        if matches {
            let address = try await session.nextcloudFolderAddress(in: page)
            #expect(address.absoluteString == Self.serverName + "/index.php/f/71")
        } else {
            await #expect(throws: WebDAVFailure.changed) { try await session.nextcloudFolderAddress(in: page) }
        }
        #expect(await transport.remaining == 0)
    }

    @Test(arguments: [true, false])
    func refreshRestoresOnlyRowsWithTheSameParentAndIdentity(sameParent: Bool) async throws {
        let kept = Self.file(Self.ownRoot + "Kept.txt", extra: "<o:id>00000042oc-tested</o:id>")
        let replaced = Self.file(Self.ownRoot + "Replaced.txt", extra: "<o:id>00000042oc-other</o:id>")
        let root = Self.folder(Self.ownRoot, id: sameParent ? "10" : "91")
        let refreshed = kept.replacingOccurrences(of: "opaque", with: "new-revision")
            + replaced.replacingOccurrences(of: "00000042oc-other", with: "00000042oc-replaced")
        let wire = ScriptedHTTP(Self.connectedSteps(row: kept + replaced) + [
            .init("PROPFIND", Self.ownRoot, Self.listing(root + refreshed), next: .listing),
        ])
        let session = WebDAVSession(http: wire, pollInterval: .zero)
        let before = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let after = try await session.list(before.folder)
        let restored = after.survivingSelection(Set(before.items.map(\.id)), from: before)
        #expect(after.id != before.id)
        #expect(after.items.filter { restored.contains($0.id) }.map(\.name) == (sameParent ? ["Kept.txt"] : []))
        #expect(await wire.remaining == 0)
    }

    @Test func disconnectCancelsAndDrainsPolling() async throws {
        let transport = WaitingPoll(start: Self.approval())
        let session = WebDAVSession(http: transport)
        let server = try WebDAVServer(address: Self.serverName)
        let task = Task { try await session.connect(to: server) { _ in true } }
        await transport.waitForPoll()
        await session.disconnect()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await transport.sent == 2)
        #expect(await transport.finished)
    }

    enum OwnedShareReply: CaseIterable, Sendable {
        case report, empty, wrongPath, wrongFileID, wrongOwner, duplicate, unavailable, changed
    }

    @Test(arguments: OwnedShareReply.allCases)
    func selectedAccountShareSummaryOmitsSensitiveFieldsAndRechecksTheItem(_ example: OwnedShareReply) async throws {
        let name = Self.ownRoot + "A%2BB%20report.txt"
        let identity = "<o:id>00000042oc-tested</o:id><o:permissions>G</o:permissions>"
        let original = Self.file(name, extra: identity)
        let detail = identity + "<nc:mount-type/><o:share-types><o:share-type>3</o:share-type></o:share-types>"
        let observed = Self.listing(Self.file(name, extra: detail))
        let second = example == .changed
            ? Self.listing(Self.file(name, extra: detail.replacingOccurrences(of: "oc-tested", with: "oc-other")))
            : observed
        let report = """
        {"id":"17","file_source":\(example == .wrongFileID ? 999 : 42),"share_type":3,
         "path":"\(example == .wrongPath ? "/Different.txt" : "/A+B report.txt")",
         "uid_owner":"\(example == .wrongOwner ? "another" : "generated+uid")",
         "expiration":"2032-01-01 19:00:00","token":"GENERATED-LINK-TOKEN",
         "password":"GENERATED-PASSWORD","share_with_displayname":"GENERATED-RECIPIENT"}
        """
        let data = example == .empty ? "" : example == .duplicate ? "\(report),\(report)" : report
        let envelope = WebDAVHTTPResponse(status: example == .unavailable ? 404 : 200,
            body: Data("{\"ocs\":{\"meta\":{\"status\":\"ok\",\"statuscode\":200},\"data\":[\(data)]}}".utf8))
        let endpoint = "/nextcloud/ocs/v2.php/apps/files_sharing/api/v1/shares?format=json&path=/A%2BB%20report.txt"
            + "&shared_with_me=false&reshares=false&subfiles=false"
        let transport = ScriptedHTTP(Self.connectedSteps(row: original) + [
            .init("PROPFIND", name, observed, next: .sharing),
            .init("GET", endpoint, envelope, next: .ownedShares),
            .init("PROPFIND", name, second, next: .sharing)
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let selected = try #require(page.items.first)
        if example == .changed {
            await #expect(throws: WebDAVFailure.changed) { try await session.sharingDetails(for: selected, in: page) }
        } else {
            let details = try await session.sharingDetails(for: selected, in: page)
            switch example {
            case .report:
                #expect(details.accountShares == .reported(total: 1, publicLinks: 1, expiringLinks: 1))
            case .empty:
                #expect(details.accountShares == .reported(total: 0, publicLinks: 0, expiringLinks: 0))
            default:
                #expect(details.accountShares == .unavailable)
            }
            #expect(details.location == .account && details.kinds == [.link])
            #expect(!String(reflecting: details).contains("GENERATED-"))
        }
        #expect(await transport.remaining == 0)
    }

    enum PublicLinkReply: CaseIterable, Sendable {
        case view, edit, wrongOwner, changedToken, foreignHost, duplicate, unsafeLabel
    }

    @Test(arguments: PublicLinkReply.allCases, [WebDAVProvider.nextcloud, .ownCloudServer])
    func existingPublicLinkRequiresExactOwnerPermissionAndInstallation(_ reply: PublicLinkReply, _ provider: WebDAVProvider) throws {
        let origin = reply == .foreignHost ? "https://other.example.test/nextcloud" : Self.serverName
        let token = "GENERATED-public-token"
        let urlToken = reply == .changedToken ? "GENERATED-other-token" : token
        let fileOwner = reply == .wrongOwner ? "someone-else" : "generated+uid"
        let label = reply == .unsafeLabel ? "Label with \u{202e}direction" : "Recipient link"
        let ownCloud = provider == .ownCloudServer
        let row = """
            {"id":"22","file_source":42,"share_type":3,"path":"/A+B report.txt","uid_owner":"generated+uid",
            "uid_file_owner":"\(fileOwner)","item_type":"file","permissions":\(reply == .edit ? 3 : 1),
            "url":"\(origin)/index.php/s/\(urlToken)","token":"\(token)",
            "\(ownCloud ? "name" : "label")":"\(label)","password":"GENERATED-PASSWORD","expiration":null}
            """
        let rows = reply == .duplicate ? "\(row),\(row)" : row
        let status = ownCloud ? 100 : 200
        let body = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":\#(status)},"data":[\#(rows)]}}"#.utf8)
        let listing = try JSONDecoder().decode(ClassicPublicLinksReply.self, from: body)
        let installation = try WebDAVServer(address: Self.serverName)
        let owner = try #require(WebDAVServer.wireSegment("generated+uid"))
        func checked() throws -> [ClassicPublicLinkChoices.Link] {
            try listing.checkedLinks(fileID: 42, path: "/A+B report.txt", encodedOwner: owner, installation: installation, on: provider)
        }
        switch reply {
        case .view, .unsafeLabel:
            let result = try checked()
            let link = try #require(result.first)
            #expect(result.count == 1 && link.address.absoluteString == origin + "/index.php/s/" + token)
            #expect(link.label == (reply == .unsafeLabel ? nil : label) && !String(reflecting: link).contains("GENERATED-"))
        case .edit:
            #expect(try checked().isEmpty)
        default:
            #expect(throws: WebDAVFailure.changed) { try checked() }
        }
    }

    enum SharingReply: CaseIterable, Sendable {
        case reported, empty, partial, lockOnly, noLockExpiry, unusableLockTime
        case malformedLock, wrongItem, extraItem, malformed, malformedTags, unavailable
    }

    @Test(arguments: SharingReply.allCases)
    func selectedSharingRequestsOnlySafePropertiesAndChecksTheExactItem(_ reply: SharingReply) async throws {
        let name = Self.ownRoot + "A%2BB%20report.txt"
        let identity = "<o:id>00000042oc-tested</o:id><o:permissions>G</o:permissions>"
        let original = Self.file(name, extra: identity)
        let properties = switch reply {
        case .reported, .wrongItem, .extraItem:
            "<o:owner-display-name>Generated owner</o:owner-display-name><nc:mount-type>shared</nc:mount-type>"
                + "<o:share-types><o:share-type>3</o:share-type><o:share-type>0</o:share-type><o:share-type>80</o:share-type></o:share-types>"
                + "<ocs:share-permissions>17</ocs:share-permissions>"
                + "<nc:system-tags><nc:system-tag o:id=\"1\">Team &amp; plans</nc:system-tag>"
                + "<nc:system-tag o:id=\"2\">Fixture Å</nc:system-tag></nc:system-tags>"
                + "<nc:lock>1</nc:lock><nc:lock-owner-type>0</nc:lock-owner-type><nc:lock-owner-displayname>User &amp; Team</nc:lock-owner-displayname>"
                + "<nc:lock-time>1795687200</nc:lock-time><nc:lock-timeout>1800</nc:lock-timeout>"
        case .empty: "<nc:mount-type/><o:share-types/><nc:system-tags/><nc:lock/>"
        case .partial: "<o:owner-display-name>Generated owner</o:owner-display-name>"
        case .lockOnly: "<nc:lock>true</nc:lock><nc:lock-owner-type>19</nc:lock-owner-type><o:lock-owner-displayname>Wrong namespace</o:lock-owner-displayname>"
        case .noLockExpiry: "<nc:lock>1</nc:lock><nc:lock-timeout>0</nc:lock-timeout>"
        case .unusableLockTime: "<nc:lock>1</nc:lock><nc:lock-time>253402300799</nc:lock-time><nc:lock-timeout>30</nc:lock-timeout>"
        case .malformedLock:
            "<o:owner-display-name>Generated owner</o:owner-display-name>"
                + "<nc:lock>0</nc:lock><nc:lock-owner-type>1</nc:lock-owner-type>"
        case .malformed: "<o:share-types><nc:unexpected>3</nc:unexpected></o:share-types>"
        case .malformedTags:
            "<o:owner-display-name>Generated owner</o:owner-display-name>"
                + "<nc:system-tags><o:system-tag>Wrong namespace</o:system-tag></nc:system-tags>"
        case .unavailable: ""
        }
        let id = reply == .wrongItem ? identity.replacingOccurrences(of: "oc-tested", with: "oc-other") : identity
        let unrelated = reply == .extraItem ? Self.file(Self.ownRoot + "Different.txt", extra: id) : ""
        let response = Self.listing(Self.file(name, extra: id + properties) + unrelated)
        let transport = ScriptedHTTP(Self.connectedSteps(row: original) + [
            .init("PROPFIND", name, response, next: .sharing)
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let item = try #require(page.items.first)
        switch reply {
        case .reported, .partial, .empty, .lockOnly, .noLockExpiry, .unusableLockTime, .malformedLock, .malformedTags:
            let report = try await session.sharingDetails(for: item, in: page)
            if reply == .reported {
                #expect(report.owner == "Generated owner" && report.kinds == [.person, .link, .other])
                #expect(report.location == .received && report.sharePermissions == [.read, .share])
                #expect(report.systemTags == ["Team & plans", "Fixture Å"])
                #expect(report.fileLock == .locked(kind: .person, displayName: "User & Team",
                    createdAt: Date(timeIntervalSince1970: 1_795_687_200), expiration: .at(Date(timeIntervalSince1970: 1_795_689_000))))
            } else if reply == .empty {
                #expect(report.kinds == [] && report.location == .account && report.sharePermissions == nil && report.systemTags == [])
                #expect(report.fileLock == .unlocked)
            } else if reply == .lockOnly {
                #expect(report.owner == nil && report.fileLock == .locked(kind: nil, displayName: nil))
            } else if reply == .noLockExpiry {
                #expect(report.fileLock == .locked(kind: nil, displayName: nil, expiration: .noExpiry))
            } else if reply == .unusableLockTime {
                #expect(report.fileLock == .locked(kind: nil, displayName: nil,
                    createdAt: Date(timeIntervalSince1970: 253_402_300_799)))
            } else {
                #expect(report.owner == "Generated owner" && report.kinds == nil && report.location == nil
                    && report.systemTags == nil && report.fileLock == nil)
            }
        case .wrongItem, .extraItem, .malformed, .unavailable:
            let failure: WebDAVFailure = if reply == .wrongItem { .changed }
                else if reply == .unavailable { .sharingUnavailable }
                else { .unexpectedReply }
            await #expect(throws: failure) { try await session.sharingDetails(for: item, in: page) }
        }
        #expect(await transport.remaining == 0)
    }

    @Test func classicOwnCloudUsesOnlyOwnProfileAndDAVWithItsExplicitCredential() async throws {
        let server = try WebDAVServer(address: "https://cloud.example.test/owncloud")
        let profile = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"own-uid"}}}"#.utf8)
        let path = "/owncloud/remote.php/dav/files/own-uid/"
        let transport = ScriptedHTTP([
            .init("GET", "/owncloud/ocs/v1.php/cloud/user?format=json", .init(status: 200, body: profile), next: .profile),
            .init("PROPFIND", path, Self.listing(Self.folder(path) + Self.folder(path + "Projects/")), next: .listing),
        ], login: "owncloud-user", secret: "generated-owncloud-token")
        let session = WebDAVSession(http: transport)
        let page = try await session.connectOwnCloud(to: server, username: "owncloud-user", appPassword: "generated-owncloud-token")
        #expect(page.folder.provider == .ownCloudServer)
        #expect(page.folder.name == "ownCloud Server")
        #expect(page.items.first?.folder?.provider == .ownCloudServer)
        #expect(page.items.first?.name == "Projects")
        let other = WebDAVFolderLocation(connectionID: page.folder.connectionID, provider: .nextcloud, path: [], name: "Different provider")
        await #expect(throws: WebDAVFailure.changed) { try await session.list(other) }
        await #expect(throws: WebDAVFailure.changed) {
            try await session.connect(to: server) { _ in
                Issue.record("A classic ownCloud connection invoked Nextcloud login")
                return false
            }
        }
        await session.disconnect()
        #expect(await transport.remaining == 0)
    }

    @Test func classicOwnCloudNeedsSuccessfulOwnUIDBeforeAnyDAV() async throws {
        let server = try WebDAVServer(address: "https://cloud.example.test/owncloud")
        let rejected = Data(#"{"ocs":{"meta":{"status":"failure","statuscode":997},"data":{"id":"not-authorized"}}}"#.utf8)
        let transport = ScriptedHTTP([
            .init("GET", "/owncloud/ocs/v1.php/cloud/user?format=json", .init(status: 200, body: rejected), next: .profile),
        ])
        let session = WebDAVSession(http: transport)
        await #expect(throws: WebDAVFailure.signInRequired) {
            try await session.connectOwnCloud(to: server, username: "invalid:username", appPassword: "generated")
        }
        #expect(await transport.remaining == 1)
        await #expect(throws: WebDAVFailure.unexpectedReply) {
            try await session.connectOwnCloud(to: server, username: "generated@example.test", appPassword: "generated-app-password")
        }
        #expect(await transport.remaining == 0)
    }

    enum ClassicTrash: CaseIterable, Sendable { case visible, foreignRow, changedRoot }

    @Test(arguments: ClassicTrash.allCases)
    func classicOwnCloudTrashRetainsOnlyCheckedMetadata(_ mode: ClassicTrash) async throws {
        let server = try WebDAVServer(address: "https://cloud.example.test/owncloud")
        let profile = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"own-uid"}}}"#.utf8)
        let root = "/owncloud/remote.php/dav/files/own-uid/"
        let catalog = "/owncloud/remote.php/dav/trash-bin/own-uid/"
        let date = "<o:trashbin-delete-timestamp>1725000000</o:trashbin-delete-timestamp>"
        let oldPath = mode == .foreignRow ? "/owncloud/remote.php/dav/trash-bin/other-user/83" : catalog + "83"
        let retired = Self.file(oldPath, extra: date + "<o:trashbin-original-filename>Old.txt</o:trashbin-original-filename>"
            + "<o:trashbin-original-location>/Reports/Old.txt</o:trashbin-original-location><d:getcontentlength>12</d:getcontentlength>")
        let emptied = Self.response(catalog + "84/", properties: "<d:resourcetype><d:collection/></d:resourcetype>"
            + "<o:trashbin-delete-timestamp>1725000010</o:trashbin-delete-timestamp>"
            + "<o:trashbin-original-filename>Empty Folder</o:trashbin-original-filename>")
        let malformed = Self.file(catalog + "085", extra: date + "<o:trashbin-original-filename>Reject.txt</o:trashbin-original-filename>")
        let folder = Self.listing(Self.folder(root))
        var script: [ScriptedHTTP.Step] = [
            .init("GET", "/owncloud/ocs/v1.php/cloud/user?format=json", .init(status: 200, body: profile), next: .profile),
            .init("PROPFIND", root, folder, next: .listing),
            .init("PROPFIND", root, folder, next: .inspect),
            .init("PROPFIND", catalog, Self.listing(Self.folder(catalog) + retired + emptied + malformed), next: .classicTrashListing),
        ]
        if mode != .foreignRow {
            let after = mode == .changedRoot ? Self.listing(Self.folder(root, id: "11")) : folder
            script.append(.init("PROPFIND", root, after, next: .inspect))
        }
        let transport = ScriptedHTTP(script, login: "owncloud-user", secret: "generated-owncloud-token")
        let session = WebDAVSession(http: transport, serverChanges: .readOnly)
        let page = try await session.connectOwnCloud(to: server, username: "owncloud-user", appPassword: "generated-owncloud-token")
        if mode == .visible {
            let trash = try await session.showTrash(from: page)
            #expect(trash.folder.isTrash && trash.isIncomplete && trash.serverChanges == .readOnly && !trash.canBrowseTrash)
            #expect(trash.items.map(\.name) == ["Empty Folder", "Old.txt"] && trash.items.first?.isFolder == true)
            let file = try #require(trash.items.last)
            #expect(file.deletedAt == Date(timeIntervalSince1970: 1_725_000_000) && file.byteCount == 12)
            #expect(file.originalLocation == "/Reports/Old.txt" && !file.canDownload && !file.canReadText && file.resource == nil)
            await #expect(throws: WebDAVFailure.changed) { try await session.readText(file, in: trash) }
            let folder = try #require(trash.items.first)
            await #expect(throws: WebDAVFailure.changed) { try await session.openFolder(folder, from: trash) }
        } else {
            let expected: WebDAVFailure = mode == .foreignRow ? .unexpectedReply : .changed
            await #expect(throws: expected) { try await session.showTrash(from: page) }
        }
        #expect(await transport.remaining == 0)
    }

    enum ClassicFormerFolder: CaseIterable, Sendable { case current, changedTrash, replacedFolder, weakTag }

    @MainActor @Test(arguments: ClassicFormerFolder.allCases)
    func opensCheckedOwnCloudFormerFolderInAReadOnlyTab(_ mode: ClassicFormerFolder) async throws {
        let server = try WebDAVServer(address: "https://cloud.example.test/owncloud")
        let root = "/owncloud/remote.php/dav/files/own-uid/"
        let parent = root + "Reports/"
        let catalog = "/owncloud/remote.php/dav/trash-bin/own-uid/"
        let reply = Self.listing(Self.folder(root))
        let inspectRoot = ScriptedHTTP.Step("PROPFIND", root, reply, next: .inspect)
        let profile = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"own-uid"}}}"#.utf8)
        let tag = mode == .weakTag ? #"W/"retired""# : #""retired""#
        func trash(_ validator: String) -> [ScriptedHTTP.Step] {
            let file = Self.response(catalog + "83", properties: """
                <d:resourcetype/><d:getcontentlength>12</d:getcontentlength><d:getetag>\(validator)</d:getetag>
                <o:trashbin-original-filename>Old notes.txt</o:trashbin-original-filename>
                <o:trashbin-delete-timestamp>1725000000</o:trashbin-delete-timestamp>
                <o:trashbin-original-location>Reports/Old notes.txt</o:trashbin-original-location>
                """)
            return [inspectRoot, .init("PROPFIND", catalog, Self.listing(Self.folder(catalog) + file),
                next: .classicTrashListing), inspectRoot]
        }
        var script: [ScriptedHTTP.Step] = [
            .init("GET", "/owncloud/ocs/v1.php/cloud/user?format=json", .init(status: 200, body: profile), next: .profile),
            .init("PROPFIND", root, reply, next: .listing),
        ] + trash(tag)
        if mode != .weakTag {
            script += trash(tag) + [inspectRoot,
                .init("PROPFIND", parent, Self.listing(Self.folder(parent, id: "14")), next: .listing)]
            script += trash(mode == .changedTrash ? #""changed""# : tag)
            if mode != .changedTrash {
                script += [inspectRoot, .init("PROPFIND", parent,
                    Self.listing(Self.folder(parent, id: mode == .replacedFolder ? "15" : "14")), next: .inspect)]
            }
        }
        let transport = ScriptedHTTP(script, login: "owncloud-user", secret: "generated-owncloud-token")
        let session = WebDAVSession(http: transport, serverChanges: .previewCheckedChanges)
        let connected = try await session.connectOwnCloud(to: server, username: "owncloud-user", appPassword: "generated-owncloud-token")
        let page = try await session.showTrash(from: connected)
        let entry = try #require(page.items.first)
        #expect(page.canOpenTrashFormerFolder(entry) == (mode != .weakTag))
        if mode == .current {
            let opened = try await session.openFolderInNewTab(entry, in: page)
            #expect(opened.page.folder.path == ["Reports"] && opened.page.serverChanges == .readOnly)
            #expect(page.permitsFolderTab(opened.page, for: entry, selecting: opened.selectedID))
            #expect(!opened.page.canCreateFolder && opened.selectedID == nil)
            await opened.session.disconnect()
        } else {
            await #expect(throws: WebDAVFailure.changed) { try await session.openFolderInNewTab(entry, in: page) }
        }
        let (restores, remaining) = await (transport.restoreRequests, transport.remaining)
        #expect(restores == 0 && remaining == 0)
    }

    enum ClassicPreviewCreation: CaseIterable, Sendable { case allowed, readOnly, identityMissing, sharedParent }

    enum ClassicRestore: CaseIterable, Sendable {
        case restored, readOnly, weakTag, occupied, changedTrash, changedParent, stopped, lateCollision, uncertain
    }

    @MainActor @Test(arguments: ClassicRestore.allCases, [false, true])
    func classicOwnCloudTrashRestoreUsesOneGuardedMove(_ mode: ClassicRestore, differentName: Bool) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let history = OwnCloudTrashRestoreHistory(stateDirectory: scope)
        let server = try WebDAVServer(address: "https://cloud.example.test/owncloud")
        let root = "/owncloud/remote.php/dav/files/own-uid/"
        let parent = root + "Reports/"
        let restoredName = differentName ? "Recovered #83.txt" : "Old notes.txt"
        let destination = parent + (differentName ? "Recovered%20%2383.txt" : "Old%20notes.txt")
        let catalog = "/owncloud/remote.php/dav/trash-bin/own-uid/"
        let retired = catalog + "83"
        let profile = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"own-uid"}}}"#.utf8)
        let rootRow = Self.listing(Self.folder(root))
        let parentRow = Self.listing(Self.folder(parent, id: "14"))
        let tag = mode == .weakTag ? #"W/"retired""# : #""retired""#
        func trashRow(_ tag: String) -> String {
            Self.response(retired, properties: "<d:resourcetype/><d:getetag>\(tag)</d:getetag><d:getcontentlength>12</d:getcontentlength>"
                + "<o:trashbin-delete-timestamp>1725000000</o:trashbin-delete-timestamp>"
                + "<o:trashbin-original-filename>Old notes.txt</o:trashbin-original-filename>"
                + "<o:trashbin-original-location>/Reports/Old notes.txt</o:trashbin-original-location>")
        }
        func fileAtDestination(id: Int) -> WebDAVHTTPResponse {
            Self.listing(Self.response(destination, properties: #"<d:resourcetype/><d:getetag>"retired"</d:getetag>"#
                + "<d:getcontentlength>12</d:getcontentlength><o:permissions>RG</o:permissions>"
                + "<o:fileid>\(id)</o:fileid><o:id>000000\(id)oc-tested</o:id>"))
        }
        let inspectRoot = ScriptedHTTP.Step("PROPFIND", root, rootRow, next: .inspect)
        let inspectParent = ScriptedHTTP.Step("PROPFIND", parent, parentRow, next: .inspect)
        let missing = ScriptedHTTP.Step("PROPFIND", destination, .init(status: 404), next: .inspect)
        let output = ScriptedHTTP.Step("PROPFIND", destination, fileAtDestination(id: 83), next: .inspect)
        let occupant = ScriptedHTTP.Step("PROPFIND", destination, fileAtDestination(id: 99), next: .inspect)
        func trash(_ row: String) -> [ScriptedHTTP.Step] {
            [inspectRoot, .init("PROPFIND", catalog, Self.listing(Self.folder(catalog) + row), next: .classicTrashListing), inspectRoot]
        }
        let admission = trash(trashRow(tag)) + [inspectRoot, missing, inspectParent]
        let proof = [inspectRoot, inspectParent, output] + trash("") + [inspectParent, inspectRoot, output]
            + (differentName ? [inspectRoot, inspectParent] : [])
        let allowsRestore = mode != .readOnly && mode != .weakTag
        var script: [ScriptedHTTP.Step] = [
            .init("GET", "/owncloud/ocs/v1.php/cloud/user?format=json", .init(status: 200, body: profile), next: .profile),
            .init("PROPFIND", root, rootRow, next: .listing),
        ] + trash(trashRow(tag))
        if allowsRestore {
            if differentName {
                script += trash(trashRow(tag)) + [inspectRoot, inspectParent]
            } else if mode != .stopped {
                script += [inspectRoot, inspectParent]
            }
            switch mode {
            case .occupied:
                script += trash(trashRow(tag)) + [inspectRoot, occupant]
            case .changedTrash:
                script += admission + trash(trashRow(#""changed""#))
            case .changedParent:
                let replacement = Self.listing(Self.folder(parent, id: "15"))
                script += trash(trashRow(tag)) + [inspectRoot, missing, .init("PROPFIND", parent, replacement, next: .inspect)]
            case .restored, .lateCollision, .uncertain:
                let response: WebDAVHTTPResponse = switch mode {
                case .restored: differentName ? .init(status: 204) : .init(status: 201, createdFileID: "00000083oc-tested")
                case .lateCollision: .init(status: 412)
                default: .init(status: 502)
                }
                script += admission + admission + [.init("MOVE", retired, response, next: .restoreTrash(destination, tag: tag))]
                if mode == .lateCollision {
                    script += [inspectRoot, inspectParent, occupant] + trash(trashRow(tag)) + [inspectParent, inspectRoot]
                } else { script += proof }
            case .readOnly, .weakTag, .stopped: break
            }
        }
        let transport = ScriptedHTTP(script, login: "owncloud-user", secret: "generated-owncloud-token")
        let writes: WebDAVServerChanges = mode == .readOnly ? .readOnly : differentName ? .qualifiedWrites : .previewCheckedChanges
        let session = WebDAVSession(http: transport, serverChanges: writes)
        let page = try await session.connectOwnCloud(to: server, username: "owncloud-user", appPassword: "generated-owncloud-token")
        let displayed = try await session.showTrash(from: page)
        let file = try #require(displayed.items.first)
        #expect(displayed.canRestoreOwnCloudTrashFile(file) == allowsRestore)
        #expect(displayed.canRestoreOwnCloudTrashFileWithDifferentName(file) == (allowsRestore && differentName))
        #expect(displayed.canReviewOwnCloudRestores && !file.canDownload)
        let offer: OwnCloudTrashRestoreOffer?
        if differentName && allowsRestore {
            let observed = try await session.observeOwnCloudTrashRestore(file, in: displayed) { true }
            #expect(observed.folderName == "Reports")
            await #expect(throws: FileOperationFailure.invalidRequest) {
                try await session.restoreOwnCloudTrashFile(file, named: "OLD NOTES.TXT", using: observed, in: displayed, history: history) { true }
            }
            offer = observed
        } else {
            await #expect(throws: WebDAVFailure.trashUnavailable) {
                try await session.observeOwnCloudTrashRestore(file, in: displayed) { true }
            }
            offer = nil
        }
        func restore() async throws -> OwnCloudTrashRestoreOutcome {
            if let offer {
                return try await session.restoreOwnCloudTrashFile(file, named: restoredName, using: offer, in: displayed,
                    history: history) { mode != .stopped }
            }
            return try await session.restoreOwnCloudTrashFile(file, in: displayed, history: history) { mode != .stopped }
        }
        switch mode {
        case .restored:
            #expect(try await restore() == .restored)
        case .uncertain:
            #expect(try await restore() == .needsReview)
            let coldHistory = OwnCloudTrashRestoreHistory(stateDirectory: scope)
            let pending = try await session.pendingOwnCloudTrashRestores(in: displayed, history: coldHistory)
            let record = try #require(pending.first)
            #expect(pending.count == 1 && record.displayName == "Reports / " + restoredName)
            #expect(try await coldHistory.pending(account: Data(repeating: 0, count: 32)).isEmpty)
            #expect(try await session.checkOwnCloudTrashRestore(record, in: displayed, history: coldHistory) == .restored)
            try await session.forgetOwnCloudTrashRestore(record, in: displayed, history: coldHistory)
        case .readOnly, .weakTag, .occupied, .changedTrash, .changedParent, .stopped, .lateCollision:
            let expected: WebDAVFailure = switch mode {
            case .readOnly, .weakTag: .trashUnavailable
            case .occupied, .lateCollision: .nameInUse
            default: .changed
            }
            await #expect(throws: expected) { try await restore() }
        }
        #expect(try await session.pendingOwnCloudTrashRestores(in: displayed, history: history).isEmpty)
        #expect(await transport.restoreRequests == ([.restored, .lateCollision, .uncertain].contains(mode) ? 1 : 0))
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test(arguments: ClassicPreviewCreation.allCases)
    func classicOwnCloudPreviewCreatesOnlyInAnIdentifiedUnsharedFolder(_ mode: ClassicPreviewCreation) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let history = WebDAVFolderHistory(stateDirectory: scope)
        let server = try WebDAVServer(address: "https://cloud.example.test/owncloud")
        let root = "/owncloud/remote.php/dav/files/own-uid/"
        let profile = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"own-uid"}}}"#.utf8)
        var folder = Self.folder(root)
        if mode == .identityMissing { folder = folder.replacingOccurrences(of: "<o:id>00000010oc-tested</o:id>", with: "") }
        if mode == .sharedParent { folder = folder.replacingOccurrences(of: "RCK", with: "RCKS") }
        let file = Self.file(root + "Occupant.txt", extra: "<o:favorite>0</o:favorite><o:id>00000042oc-tested</o:id>")
        let parent = Self.listing(folder), child = root + "New%20Folder"
        var script: [ScriptedHTTP.Step] = [
            .init("GET", "/owncloud/ocs/v1.php/cloud/user?format=json", .init(status: 200, body: profile), next: .profile),
            .init("PROPFIND", root, Self.listing(folder + file), next: .listing),
        ]
        if mode == .allowed {
            script += [
                .init("PROPFIND", root, parent, next: .inspect),
                .init("PROPFIND", child, .init(status: 404), next: .inspect),
                .init("PROPFIND", root, parent, next: .inspect),
                .init("MKCOL", child, .init(status: 201, createdFileID: "00000020oc-tested"), next: .createFolder),
                .init("PROPFIND", child + "/", Self.listing(Self.folder(child + "/", id: "20")), next: .listing),
                .init("PROPFIND", root, parent, next: .inspect),
            ]
        }
        let transport = ScriptedHTTP(script, login: "owncloud-user", secret: "generated-owncloud-token")
        let session = WebDAVSession(http: transport, serverChanges: mode == .readOnly ? .readOnly : .previewCheckedChanges)
        let displayed = try await session.connectOwnCloud(to: server, username: "owncloud-user", appPassword: "generated-owncloud-token")
        let item = try #require(displayed.items.first)
        #expect(item.canSetFavorite && !displayed.canSetFavorite(item) && !displayed.canCreateFileCopy && !displayed.canRenameNextcloudFile(item))
        if mode == .allowed {
            #expect(displayed.canCreateFolder)
            await #expect(throws: WebDAVFailure.nameInUse) {
                try await session.createFolder(named: "occupant.TXT", in: displayed, history: history)
            }
            #expect(try await session.createFolder(named: "New Folder", in: displayed, history: history) == .created)
            #expect(try await session.pendingFolderReviews(in: displayed, history: history).isEmpty)
        } else {
            #expect(!displayed.canCreateFolder)
            await #expect(throws: WebDAVFailure.folderCreationUnavailable) {
                try await session.createFolder(named: "New Folder", in: displayed, history: history)
            }
        }
        #expect(await transport.folderRequests == (mode == .allowed ? 1 : 0))
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test func createsOneFolderAndMatchesTheQualifiedServerID() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = WebDAVFolderHistory(stateDirectory: root)
        let child = Self.ownRoot + "New%20Folder"
        let parent = Self.folder(Self.ownRoot)
        let transport = ScriptedHTTP(Self.connectedSteps(row: "") + Self.beforeFolderCreate(child) + [
            .init("MKCOL", child, .init(status: 201, createdFileID: "00000020oc-tested"), next: .createFolder),
            .init("PROPFIND", child + "/", Self.listing(Self.folder(child + "/", id: "20")), next: .listing),
            .init("PROPFIND", Self.ownRoot, Self.listing(parent), next: .inspect),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        #expect(page.canCreateFolder)
        #expect(try await session.createFolder(named: "New Folder", in: page, history: history) == .created)
        #expect(try await session.pendingFolderReviews(in: page, history: history).isEmpty)
        #expect(await transport.remaining == 0)
        #expect(await transport.folderRequests == 1)
    }

    @MainActor @Test func readOnlyNextcloudCanReadButNeverSubmitsFolderOrFavoriteChanges() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = WebDAVFolderHistory(stateDirectory: root)
        let path = Self.ownRoot + "Checked.txt", bytes = Data("Test\n".utf8)
        let row = Self.file(path, extra: "<d:getcontentlength>5</d:getcontentlength><o:favorite>0</o:favorite>")
        let inspected = Self.listing(row)
        let transport = ScriptedHTTP(Self.connectedSteps(row: row) + [
            .init("PROPFIND", path, inspected, next: .inspect),
            .init("GET", path, .init(status: 200, body: bytes, etag: "\"opaque\""), next: .download),
            .init("PROPFIND", path, inspected, next: .inspect),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero, serverChanges: .readOnly)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let item = try #require(page.items.first)
        #expect(!page.allowsFolderChanges && !page.canCreateFolder && item.canSetFavorite && !page.canSetFavorite(item))
        await #expect(throws: WebDAVFailure.folderCreationUnavailable) {
            try await session.createFolder(named: "New Folder", in: page, history: history)
        }
        await #expect(throws: WebDAVFailure.changed) { try await session.setFavorite(true, on: item, in: page) }
        await #expect(throws: WebDAVFailure.changed) { try await session.pendingFolderReviews(in: page, history: history) }
        #expect(try await session.readText(item, in: page).encoded == bytes)
        #expect(await transport.favoriteRequests == 0)
        #expect(await transport.folderRequests == 0)
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test func lateFolderConflictIsNotRetriedAndStopsBeforeSubmissionOnRetiredVisit() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = WebDAVFolderHistory(stateDirectory: root)
        let child = Self.ownRoot + "New%20Folder"
        let transport = ScriptedHTTP(Self.connectedSteps(row: "") + Self.beforeFolderCreate(child) + Self.beforeFolderCreate(child) + [
            .init("MKCOL", child, .init(status: 412), next: .createFolder),
            .init("PROPFIND", child, Self.listing(Self.file(child)), next: .inspect),
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        await #expect(throws: WebDAVFailure.changed) {
            try await session.createFolder(named: "New Folder", in: page, history: history) { false }
        }
        #expect(await transport.folderRequests == 0)
        #expect(try await session.pendingFolderReviews(in: page, history: history).isEmpty)
        #expect(try await session.createFolder(named: "New Folder", in: page, history: history) == .nameInUse)
        #expect(await transport.folderRequests == 1)
        #expect(try await session.pendingFolderReviews(in: page, history: history).isEmpty)
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test func stopAfterNextcloudFolderSubmissionDeliversTheUnconfirmedRecord() async throws {
        let fixture = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: fixture) }
        let history = WebDAVFolderHistory(stateDirectory: fixture)
        let child = Self.ownRoot + "Stopped"
        let http = ScriptedHTTP(Self.connectedSteps(row: "") + Self.beforeFolderCreate(child) + [
            .init("MKCOL", child, .init(status: 503), next: .heldFolderCreation),
        ])
        let session = WebDAVSession(http: http, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let request = Task { try await session.createFolder(named: "Stopped", in: page, history: history) }
        let end = ContinuousClock.now + .seconds(2)
        while await http.folderRequests == 0 && ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await http.folderRequests == 1)
        request.cancel()
        #expect(try await request.value == .needsReview)
        #expect(try await session.pendingFolderReviews(in: page, history: history).map(\.name) == ["Stopped"])
        #expect(await http.remaining == 0)
    }

    @MainActor @Test(arguments: [201, 503]) func unconfirmedFolderRequestSurvivesColdReviewWithoutAnotherWrite(status: Int) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = WebDAVFolderHistory(stateDirectory: root)
        let server = try WebDAVServer(address: Self.serverName)
        let child = Self.ownRoot + "Pending"
        // A 201 with a different child's instance ID is as unconfirmed as a lost response.
        let confirmation: [ScriptedHTTP.Step] = status == 201 ? [
            .init("PROPFIND", child + "/", Self.listing(Self.folder(child + "/", id: "79")), next: .listing),
        ] : []
        let transport = ScriptedHTTP(Self.connectedSteps(row: "") + Self.beforeFolderCreate(child) + [
            .init("MKCOL", child, .init(status: status, createdFileID: "00000078oc-tested"), next: .createFolder),
        ] + confirmation)
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let page = try await session.connect(to: server) { _ in true }
        #expect(try await session.createFolder(named: "Pending", in: page, history: history) == .needsReview)
        #expect(await transport.folderRequests == 1)
        #expect(await transport.remaining == 0)
        await session.disconnect()

        let parent = Self.listing(Self.folder(Self.ownRoot))
        let coldHTTP = ScriptedHTTP(Self.connectedSteps(row: "") + [
            .init("PROPFIND", Self.ownRoot, parent, next: .inspect),
            .init("PROPFIND", child, Self.listing(Self.folder(child + "/", id: "79")), next: .inspect),
            .init("PROPFIND", Self.ownRoot, parent, next: .inspect),
        ])
        let cold = WebDAVSession(http: coldHTTP, pollInterval: .zero)
        let resumed = try await cold.connect(to: server) { _ in true }
        let coldHistory = WebDAVFolderHistory(stateDirectory: root)
        let record = try #require(try await cold.pendingFolderReviews(in: resumed, history: coldHistory).first)
        await #expect(throws: WebDAVFailure.folderNeedsReview) {
            try await cold.createFolder(named: "pending", in: resumed, history: coldHistory)
        }
        #expect(try await cold.verifyFolderReview(record, in: resumed, history: coldHistory) == .folderVisible)
        #expect(try await cold.pendingFolderReviews(in: resumed, history: coldHistory).map(\.id) == [record.id])
        try await cold.forgetFolderReview(record, in: resumed, history: coldHistory)
        #expect(try await cold.pendingFolderReviews(in: resumed, history: coldHistory).isEmpty)
        #expect(await coldHTTP.remaining == 0)
        #expect(await coldHTTP.folderRequests == 0)
    }

    @MainActor @Test(arguments: [201, 503]) func createsInTheCheckedChildAndListsUnconfirmedWorkAtTheRoot(status: Int) async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = WebDAVFolderHistory(stateDirectory: directory)
        let server = try WebDAVServer(address: Self.serverName)
        let parent = Self.ownRoot + "Reports/"
        let target = parent + "New%20Folder"
        let rootRow = Self.folder(Self.ownRoot)
        let parentRow = Self.folder(parent, id: "31")
        let newRow = Self.folder(target + "/", id: "67")
        let openParent: ScriptedHTTP.Step = .init("PROPFIND", parent, Self.listing(parentRow), next: .listing)
        let inspectRoot: ScriptedHTTP.Step = .init("PROPFIND", Self.ownRoot, Self.listing(rootRow), next: .inspect)
        let inspectParent: ScriptedHTTP.Step = .init("PROPFIND", parent, Self.listing(parentRow), next: .inspect)
        var requests = Self.connectedSteps(row: parentRow)
        requests += [openParent, inspectRoot, inspectParent,
            .init("PROPFIND", target, .init(status: 404), next: .inspect), inspectRoot, inspectParent,
            .init("MKCOL", target, .init(status: status, createdFileID: "00000067oc-tested"), next: .createFolder)]
        if status == 201 {
            requests += [.init("PROPFIND", target + "/", Self.listing(newRow), next: .listing), inspectRoot, inspectParent]
        }
        let transport = ScriptedHTTP(requests)
        let session = WebDAVSession(http: transport, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let first = try await session.connect(to: server) { _ in true }
        let reports = try await session.openFolder(try #require(first.items.first), from: first)
        #expect(reports.folder.name == "Reports" && reports.canCreateFolder)
        let outcome = try await session.createFolder(named: "New Folder", in: reports, history: history)
        #expect(outcome == (status == 201 ? .created : .needsReview))
        #expect(await transport.remaining == 0)
        #expect(await transport.folderRequests == 1)
        if status == 201 { #expect(try await session.pendingFolderReviews(in: reports, history: history).isEmpty) }
        await session.disconnect()
        guard status == 503 else { return }

        let coldHTTP = ScriptedHTTP(Self.connectedSteps(row: parentRow) + [openParent, inspectParent,
            .init("PROPFIND", target, Self.listing(newRow), next: .inspect), inspectParent])
        let cold = WebDAVSession(http: coldHTTP, pollInterval: .zero)
        let connected = try await cold.connect(to: server) { _ in true }
        let pending = try await cold.pendingFolderReviews(in: connected, history: history)
        #expect(pending.count == 1)
        let reviewed = try #require(pending.first)
        #expect(reviewed.displayName == "Reports / New Folder")
        #expect(try await cold.verifyFolderReview(reviewed, in: connected, history: history) == .parentNotOpen)
        let reopen = try await cold.openFolder(try #require(connected.items.first), from: connected)
        await #expect(throws: WebDAVFailure.folderNeedsReview) {
            try await cold.createFolder(named: "new folder", in: reopen, history: history)
        }
        #expect(try await cold.verifyFolderReview(reviewed, in: reopen, history: history) == .folderVisible)
        try await cold.forgetFolderReview(reviewed, in: reopen, history: history)
        #expect(try await cold.pendingFolderReviews(in: reopen, history: history).isEmpty)
        #expect(await coldHTTP.folderRequests == 0)
        #expect(await coldHTTP.remaining == 0)
    }

    @MainActor @Test func aReplacedAncestorRefusesTheNestedFolderRequestBeforeMKCOL() async throws {
        let directory = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = WebDAVFolderHistory(stateDirectory: directory)
        let parent = Self.ownRoot + "Reports/"
        let row = Self.folder(parent, id: "31")
        let requests: [ScriptedHTTP.Step] = [
            .init("PROPFIND", parent, Self.listing(row), next: .listing),
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect),
            .init("PROPFIND", parent, Self.listing(row), next: .inspect),
            .init("PROPFIND", parent + "Refused", .init(status: 404), next: .inspect),
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot, id: "70")), next: .inspect),
        ]
        let wire = ScriptedHTTP(Self.connectedSteps(row: row) + requests)
        let session = WebDAVSession(http: wire, pollInterval: .zero)
        let root = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let page = try await session.openFolder(try #require(root.items.first), from: root)
        await #expect(throws: WebDAVFailure.changed) { try await session.createFolder(named: "Refused", in: page, history: history) }
        #expect(await wire.folderRequests == 0)
        #expect(await wire.remaining == 0)
        #expect(try await session.pendingFolderReviews(in: page, history: history).isEmpty)
    }

    @MainActor @Test func savedConnectionReopensTheExactProviderAccountWithoutBrowserApproval() async throws {
        let keychain = GeneratedLoginKeychain()
        let firstVault = WebDAVSavedConnections(backend: keychain)
        let fresh = ScriptedHTTP([
            .init("POST", Self.approvalPath, .init(status: 200, body: Self.approval())),
            .init("POST", Self.pollPath, .init(status: 200, body: Self.credentials), next: .poll),
            .init("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile),
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .listing),
        ])
        let first = WebDAVSession(http: fresh, pollInterval: .zero)
        let original = try await first.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        #expect(original.savedNickname == nil)
        #expect(try await !firstVault.hasSavedConnection(for: .nextcloud))
        let saved = try await first.rememberConnection(in: firstVault, nickname: "  Generated\nStudio  ")
        await #expect(throws: WebDAVFailure.savedConnectionExists) { try await first.rememberConnection(in: firstVault) }
        await first.disconnect()
        #expect(await fresh.remaining == 0)

        let coldVault = WebDAVSavedConnections(backend: keychain)
        #expect(try await coldVault.hasSavedConnection(for: .nextcloud))
        #expect(try await !coldVault.hasSavedConnection(for: .ownCloudServer))
        let shortcut = try #require(try await coldVault.savedShortcut(for: .nextcloud))
        #expect(shortcut == saved && shortcut.nickname == "GeneratedStudio")
        #expect(try await coldVault.matches(shortcut) && keychain.credentialReadCount == 0)
        await #expect(throws: WebDAVFailure.savedConnectionMissing) {
            try await WebDAVSession(http: ScriptedHTTP([])).connectSaved(.ownCloudServer, from: coldVault, shortcut: shortcut)
        }
        #expect(keychain.credentialReadCount == 0)
        let cold = ScriptedHTTP([
            .init("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile),
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .listing),
        ])
        let coldSession = WebDAVSession(http: cold)
        let restored = try await coldSession.connectSaved(.nextcloud, from: coldVault, matching: original.reconnectIdentity, shortcut: shortcut)
        #expect(restored.folder.provider == .nextcloud)
        #expect(restored.folder.connectionID != original.folder.connectionID)
        #expect(restored.reconnectIdentity == original.reconnectIdentity)
        #expect(restored.savedNickname == "GeneratedStudio")
        #expect(restored.serverChanges == .qualifiedWrites && restored.canCreateFolder)
        #expect(await cold.remaining == 0)

        let otherAccount = WebDAVReconnectIdentity(server: original.reconnectIdentity.server, provider: .nextcloud,
            account: "another-uid", personalSpace: nil)
        await #expect(throws: WebDAVFailure.reconnectAccountChanged) {
            try await WebDAVSession(http: ScriptedHTTP([])).connectSaved(.nextcloud, from: coldVault, matching: otherAccount)
        }
        let otherInstallation = try WebDAVServer(address: Self.serverName + "/another")
        await #expect(throws: WebDAVFailure.reconnectAccountChanged) {
            try await WebDAVSession(http: ScriptedHTTP([])).connect(to: otherInstallation, matching: original.reconnectIdentity) { _ in
                Issue.record("Wrong server invoked browser approval")
                return false
            }
        }
        let presentAnotherUser = ScriptedHTTP([
            .init("POST", Self.approvalPath, .init(status: 200, body: Self.approval())),
            .init("POST", Self.pollPath, .init(status: 200, body: Self.credentials), next: .poll),
            .init("GET", Self.profilePath, .init(status: 200,
                body: Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"another-uid"}}}"#.utf8)), next: .profile),
        ])
        await #expect(throws: WebDAVFailure.reconnectAccountChanged) {
            try await WebDAVSession(http: presentAnotherUser, pollInterval: .zero)
                .connect(to: original.reconnectIdentity.server, matching: original.reconnectIdentity) { _ in true }
        }
        #expect(await presentAnotherUser.remaining == 0)

        try await coldVault.forget(.ownCloudServer)
        #expect(try await coldVault.hasSavedConnection(for: .nextcloud))
        try await coldVault.forget(.nextcloud, matching: shortcut)
        #expect(try await !firstVault.hasSavedConnection(for: .nextcloud))
        await #expect(throws: WebDAVFailure.savedConnectionMissing) {
            try await WebDAVSession(http: ScriptedHTTP([])).connectSaved(.nextcloud, from: firstVault)
        }
        let reads = keychain.credentialReadCount
        let replacement = try await coldSession.rememberConnection(in: coldVault, nickname: "Replacement")
        #expect(replacement != shortcut)
        await #expect(throws: WebDAVFailure.savedConnectionMissing) {
            try await WebDAVSession(http: ScriptedHTTP([])).connectSaved(.nextcloud, from: firstVault, shortcut: shortcut)
        }
        await #expect(throws: WebDAVFailure.savedConnectionMissing) {
            try await coldVault.forget(.nextcloud, matching: shortcut)
        }
        #expect(keychain.credentialReadCount == reads)
        #expect(try await coldVault.matches(replacement))
    }

    @MainActor @Test func savedWebDAVCatalogueKeepsThreeConnectionsAndManagesAnExactRecord() async throws {
        let keychain = GeneratedLoginKeychain()
        let vault = WebDAVSavedConnections(backend: keychain)
        let server = try WebDAVServer(address: Self.serverName)
        var shortcuts: [WebDAVSavedConnections.SavedShortcut] = []
        for index in 0..<3 {
            let user = "generated-user-\(index)"
            let body = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"\#(user)"}}}"#.utf8)
            let path = "/nextcloud/remote.php/dav/files/\(user)/"
            let transport = ScriptedHTTP([
                .init("POST", Self.approvalPath, .init(status: 200, body: Self.approval())),
                .init("POST", Self.pollPath, .init(status: 200, body: Self.credentials), next: .poll),
                .init("GET", Self.profilePath, .init(status: 200, body: body), next: .profile),
                .init("PROPFIND", path, Self.listing(Self.folder(path)), next: .listing),
            ])
            let session = WebDAVSession(http: transport, pollInterval: .zero)
            _ = try await session.connect(to: server) { _ in true }
            shortcuts.append(try await session.rememberConnection(in: vault, nickname: "Connection \(index)", addingConnection: index > 0))
            await session.disconnect()
            #expect(await transport.remaining == 0)
        }
        let cold = WebDAVSavedConnections(backend: keychain)
        let catalogue = try await cold.savedShortcuts(for: .nextcloud)
        #expect(Set(catalogue.map(\.id)).count == 3 && catalogue.allSatisfy(shortcuts.contains))
        #expect(try await cold.savedShortcuts(for: .ownCloudServer).isEmpty)
        #expect(keychain.credentialReadCount == 0)
        let renamed = try await cold.rename(shortcuts[1], to: "Work")
        #expect(renamed.id == shortcuts[1].id && renamed.nickname == "Work")
        await #expect(throws: WebDAVFailure.savedConnectionMissing) { try await cold.forget(.nextcloud, matching: shortcuts[1]) }
        let exact = try await cold.load(.nextcloud, matching: renamed)
        #expect(exact.userID == "generated-user-1" && exact.nickname == "Work")
        try await cold.forget(.nextcloud, matching: renamed)
        let remaining = try await cold.savedShortcuts(for: .nextcloud)
        #expect(remaining.count == 2 && remaining.contains(shortcuts[0]) && remaining.contains(shortcuts[2]))
    }

    @MainActor @Test func savedPreviewConnectionStaysInItsOwnProfileAndKeepsReadOnlyOnReconnect() async throws {
        let keychain = GeneratedLoginKeychain(), profile = UUID()
        let development = WebDAVSavedConnections(backend: keychain)
        let preview = WebDAVSavedConnections(backend: keychain, namespace: .preview(profile: profile, storage: .privateUser))
        let otherStorage = WebDAVSavedConnections(backend: keychain, namespace: .preview(profile: profile, storage: .repository))
        let otherProfile = WebDAVSavedConnections(backend: keychain, namespace: .preview(profile: UUID(), storage: .privateUser))
        let first = WebDAVSession(http: ScriptedHTTP(Self.connectedSteps(row: "")), pollInterval: .zero, serverChanges: .readOnly)
        let original = try await first.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        try await first.rememberConnection(in: development)
        #expect(try await !preview.hasSavedConnection(for: .nextcloud))
        try await first.rememberConnection(in: preview)
        #expect(try await !otherStorage.hasSavedConnection(for: .nextcloud))
        #expect(try await !otherProfile.hasSavedConnection(for: .nextcloud))
        await first.disconnect()

        let coldVault = WebDAVSavedConnections(backend: keychain, namespace: .preview(profile: profile, storage: .privateUser))
        let cold = ScriptedHTTP([
            .init("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile),
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .listing),
        ])
        let reopened = try await WebDAVSession(http: cold, serverChanges: .previewCheckedChanges)
            .connectSaved(.nextcloud, from: coldVault, matching: original.reconnectIdentity)
        #expect(reopened.serverChanges == .readOnly && !reopened.canCreateFolder && !reopened.canCreateEmptyTextFile)
        #expect(reopened.reconnectIdentity == original.reconnectIdentity)
        #expect(reopened.savedNickname == nil)
        #expect(await cold.remaining == 0)
        try await coldVault.forget(.nextcloud)
        #expect(try await !preview.hasSavedConnection(for: .nextcloud))
        #expect(try await development.hasSavedConnection(for: .nextcloud))
    }

    @MainActor @Test(arguments: [WebDAVProvider.nextcloud, .ownCloudServer])
    func checkedReadOnlyChoiceSurvivesSavedWebDAVReconnect(_ provider: WebDAVProvider) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let folders = WebDAVFolderHistory(stateDirectory: area)
        let copies = provider == .nextcloud ? WebDAVFileCopyHistory(stateDirectory: area) : .ownCloudServer(stateDirectory: area)
        let keychain = GeneratedLoginKeychain()
        let vault = WebDAVSavedConnections(backend: keychain)
        let signInSteps = [
            ScriptedHTTP.Step("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile),
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .listing),
        ]
        let wire = ScriptedHTTP(provider == .nextcloud ? Self.connectedSteps(row: "") : signInSteps)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        try await session.setReadOnlyForNextConnection(true)
        let server = try WebDAVServer(address: Self.serverName)
        let initial = if provider == .nextcloud { try await session.connect(to: server) { _ in true } }
            else { try await session.connectOwnCloud(to: server, username: "generated@example.test", appPassword: "generated-app-password") }
        #expect(initial.serverChanges == .readOnly && !initial.canCreateFolder && !initial.canCreateEmptyTextFile)
        await #expect(throws: WebDAVFailure.changed) { try await session.setReadOnlyForNextConnection(false) }
        await #expect(throws: WebDAVFailure.folderCreationUnavailable) {
            try await session.createFolder(named: "Held", in: initial, history: folders)
        }
        try await session.rememberConnection(in: vault, nickname: "Read Only")
        await session.disconnect()
        #expect(await wire.remaining == 0)
        #expect(await wire.folderRequests == 0)

        let restoredWire = ScriptedHTTP(signInSteps)
        let restoredVault = WebDAVSavedConnections(backend: keychain)
        let reopened = WebDAVSession(http: restoredWire, serverChanges: .qualifiedWrites)
        let page = try await reopened.connectSaved(provider, from: restoredVault, matching: initial.reconnectIdentity)
        #expect(page.serverChanges == .readOnly && page.savedNickname == "Read Only")
        #expect(!page.canUploadOwnCloudFolder && !page.canUploadOwnCloudFile && !page.canCreateFileCopy && !page.canCreateFolder)
        await #expect(throws: WebDAVFailure.fileCopyUnavailable) {
            try await reopened.createEmptyTextFile(named: "Held.txt", in: page, history: copies, confirming: { true })
        }
        #expect(await restoredWire.remaining == 0)
        #expect(await restoredWire.folderRequests == 0)
    }

    @Test func savedOwnCloudConnectionRefusesADifferentUserBeforeDAV() async throws {
        let vault = WebDAVSavedConnections(backend: GeneratedLoginKeychain())
        let root = "/owncloud/remote.php/dav/files/own-uid/"
        let profile = "/owncloud/ocs/v1.php/cloud/user?format=json"
        let first = ScriptedHTTP([
            .init("GET", profile, .init(status: 200,
                body: Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"own-uid"}}}"#.utf8)), next: .profile),
            .init("PROPFIND", root, Self.listing(Self.folder(root)), next: .listing),
        ], login: "own-user", secret: "generated-own-token")
        let session = WebDAVSession(http: first)
        _ = try await session.connectOwnCloud(to: WebDAVServer(address: "https://cloud.example.test/owncloud"),
            username: "own-user", appPassword: "generated-own-token")
        try await session.rememberConnection(in: vault)
        await session.disconnect()
        let changed = ScriptedHTTP([
            .init("GET", profile, .init(status: 200, body: Self.profileBody), next: .profile)
        ], login: "own-user", secret: "generated-own-token")
        await #expect(throws: WebDAVFailure.savedAccountChanged) {
            try await WebDAVSession(http: changed).connectSaved(.ownCloudServer, from: vault)
        }
        #expect(try await vault.hasSavedConnection(for: .ownCloudServer))
        #expect(await changed.remaining == 0)
    }

    @Test func davChecksResourceAndPropertyStatusesSeparately() async throws {
        let file = Self.file(Self.ownRoot + "Mixed.txt", extra: "<d:getcontentlength>5</d:getcontentlength>",
            unavailable: "<d:getlastmodified/>")
        let blocked = """
            <d:response><d:href>\(Self.ownRoot)Denied.txt</d:href><d:status>HTTP/1.1 403 Forbidden</d:status></d:response>
            """
        let reply = Self.listing(file + blocked + Self.folder(Self.ownRoot))
        let page = try await Self.firstListing(reply)
        #expect(page.subject.isFolder)
        #expect(page.isIncomplete)
        #expect(page.children.count == 1 && page.children.first?.byteCount == 5)
        #expect(page.children.first?.modifiedAt == nil)
    }

    @MainActor @Test func storageCheckReadsOnlyTheCurrentFolderAndPreservesUnknownValues() async throws {
        let observed = Self.folder(Self.ownRoot).replacingOccurrences(of: "</d:prop>", with:
            "<d:quota-available-bytes>-3</d:quota-available-bytes><d:quota-used-bytes>1200</d:quota-used-bytes></d:prop>")
        let different = Self.folder(Self.ownRoot, id: "31").replacingOccurrences(of: "</d:prop>", with:
            "<d:quota-available-bytes>600</d:quota-available-bytes></d:prop>")
        let transport = ScriptedHTTP(Self.connectedSteps(row: "") + [
            .init("PROPFIND", Self.ownRoot, Self.listing(observed), next: .quota),
            .init("PROPFIND", Self.ownRoot, Self.listing(different), next: .quota),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let report = try await session.checkStorage(in: page)
        #expect(report.available == .unlimited && report.usedBytes == 1200)
        await #expect(throws: WebDAVFailure.changed) { try await session.checkStorage(in: page) }
        #expect(WebDAVStorageStatus(available: -3, usedBytes: nil, provider: .ownCloudServer).available == .unknown)
        #expect(WebDAVStorageStatus(available: -1, usedBytes: nil, provider: .nextcloud).available == .uncomputed)
        #expect(WebDAVStorageStatus(available: nil, usedBytes: nil, provider: .nextcloud).available == .unknown)
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test func favoritesBindNestedRowsToTheAccountAndRecheckMembershipBeforeARead() async throws {
        let url = Self.ownRoot + "Reports/Planning.txt"
        let bytes = Data("Plan\n".utf8)
        let favorite = Self.file(url, extra: "<d:getcontentlength>5</d:getcontentlength><o:favorite>1</o:favorite>")
        let other = Self.file(Self.ownRoot + "Other.txt", extra: "<o:favorite>0</o:favorite>")
        let root = Self.listing(Self.folder(Self.ownRoot))
        let transport = ScriptedHTTP(Self.connectedSteps(row: "") + [
            .init("PROPFIND", Self.ownRoot, root, next: .inspect),
            .init("REPORT", Self.ownRoot, Self.listing(favorite + other), next: .favorites),
            .init("PROPFIND", Self.ownRoot, root, next: .inspect),
            .init("PROPFIND", url, Self.listing(favorite), next: .inspect),
            .init("GET", url, .init(status: 200, body: bytes, etag: "\"opaque\""), next: .download),
            .init("PROPFIND", url, Self.listing(favorite), next: .inspect),
            .init("PROPFIND", url, Self.listing(favorite.replacingOccurrences(of: ">1</o:favorite>", with: ">0</o:favorite>")), next: .inspect),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let initial = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let favorites = try await session.showFavorites(from: initial)
        let item = try #require(favorites.items.first)
        #expect(favorites.isIncomplete && favorites.items.count == 1 && item.isFavorite == true)
        #expect(favorites.path == [initial.folder, favorites.folder] && favorites.folder.isFavorites)
        #expect(!favorites.canCreateFolder && !favorites.canCheckStorage && !favorites.folder.isRoot)
        #expect(item.containingFolderNames == ["Reports"] && item.name == "Planning.txt")
        #expect(try await session.readText(item, in: favorites).encoded == bytes)
        await #expect(throws: WebDAVFailure.changed) { try await session.readText(item, in: favorites) }
        #expect(await transport.remaining == 0)
        #expect(await transport.folderRequests == 0)
    }

    @MainActor @Test func favoritesRejectAProviderRowFromADifferentAccountRoot() async throws {
        let outside = Self.file("/nextcloud/remote.php/dav/files/another/Other.txt", extra: "<o:favorite>1</o:favorite>")
        let transport = ScriptedHTTP(Self.connectedSteps(row: "") + [
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect),
            .init("REPORT", Self.ownRoot, Self.listing(outside), next: .favorites),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let root = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        await #expect(throws: WebDAVFailure.unexpectedReply) { try await session.showFavorites(from: root) }
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test func filenameSearchBindsTheSelectedFolderAndChecksAnExplicitRead() async throws {
        let scope = Self.ownRoot + "Reports/"
        let folder = Self.folder(scope, id: "11")
        let path = scope + "Sub/Plan_%25%20%26%20Notes.txt"
        let selected = Self.file(path, extra: "<d:getcontentlength>5</d:getcontentlength><o:id>00000042oc-tested</o:id><o:favorite>0</o:favorite>")
        let nonmatch = Self.file(scope + "Other.txt", extra: "<o:id>00000043oc-tested</o:id>")
        let listing = Self.listing(folder)
        let inspect = ScriptedHTTP.Step("PROPFIND", scope, listing, next: .inspect)
        let file = ScriptedHTTP.Step("PROPFIND", path, Self.listing(selected), next: .inspect)
        let transport = ScriptedHTTP(Self.connectedSteps(row: folder) + [
            .init("PROPFIND", scope, listing, next: .listing),
            inspect,
            .init("SEARCH", Self.searchPath, Self.listing(selected + nonmatch),
                next: .search(scope: "/files/generated%2Buid/Reports", literal: #"%Plan\_\% &amp;%"#)),
            inspect, inspect, file,
            .init("GET", path, .init(status: 200, body: Data("Plan\n".utf8), etag: "\"opaque\""), next: .download),
            file, inspect,
            .init("PROPFIND", scope, Self.listing(Self.folder(scope, id: "12")), next: .inspect),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let root = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let folderPage = try await session.openFolder(try #require(root.items.first), from: root)
        let result = try await session.searchNames(" Plan_% & ", from: folderPage)
        let item = try #require(result.items.first)
        #expect(result.isIncomplete && result.items.count == 1 && item.name == "Plan_% & Notes.txt")
        #expect(result.folder.isSearch && result.path == [root.folder, folderPage.folder, result.folder])
        #expect(item.containingFolderNames == ["Reports", "Sub"] && !result.canCreateFolder && !result.canCheckStorage)
        await #expect(throws: WebDAVFailure.changed) { try await session.setFavorite(true, on: item, in: result) }
        #expect(try await session.readText(item, in: result).encoded == Data("Plan\n".utf8))
        await #expect(throws: WebDAVFailure.changed) { try await session.list(result.folder) }
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test(arguments: ["empty", "truncated", "foreign"])
    func filenameSearchChecksExactArbiterAndAccountResults(_ kind: String) async throws {
        let parent = Self.listing(Self.folder(Self.ownRoot))
        let inspect = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, parent, next: .inspect)
        var rows = ""
        if kind == "truncated" {
            rows = "<d:response><d:href>\(Self.searchPath)</d:href><d:status>HTTP/1.1 507 Insufficient Storage</d:status></d:response>"
        } else if kind == "foreign" {
            rows = Self.file("/nextcloud/remote.php/dav/files/another/Plan.txt")
        }
        var steps = [inspect, .init("SEARCH", Self.searchPath, Self.listing(rows),
            next: .search(scope: "/files/generated%2Buid", literal: "%Plan%"))]
        if kind != "foreign" { steps.append(inspect) }
        let transport = ScriptedHTTP(Self.connectedSteps(row: "") + steps)
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let root = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        if kind == "foreign" {
            await #expect(throws: WebDAVFailure.unexpectedReply) { try await session.searchNames("Plan", from: root) }
        } else {
            let result = try await session.searchNames("Plan", from: root)
            #expect(result.items.isEmpty && result.isIncomplete == (kind == "truncated"))
        }
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test(arguments: ["valid", "foreign", "disordered", "replaced"])
    func recentlyModifiedUsesDescendingFileMetadataAndChecksTheContainingFolder(_ kind: String) async throws {
        let scope = Self.ownRoot + "Reports/"
        let nested = scope + "Nested/"
        let folder = Self.folder(scope, id: "11")
        let parent = Self.folder(nested, id: "12")
        let inspect = ScriptedHTTP.Step("PROPFIND", scope, Self.listing(folder), next: .inspect)
        let recent = Self.file(scope + "New.txt", extra: "<o:id>00000042oc-tested</o:id>"
            + "<d:getlastmodified>Mon, 16 Jun 2025 15:06:40 GMT</d:getlastmodified>")
        let older = Self.response(nested + "Old.txt", properties: "<d:resourcetype/><o:fileid>43</o:fileid>"
            + "<o:id>00000043oc-tested</o:id><d:getlastmodified>Sun, 15 Jun 2025 15:06:40 GMT</d:getlastmodified>")
        let foreign = Self.file(Self.ownRoot + "Unrelated.txt")
        let rows = switch kind {
        case "foreign": recent + foreign
        case "disordered": older + recent
        default: recent + older
        }
        let admitted = kind != "foreign" && kind != "disordered"
        var steps = Self.connectedSteps(row: folder) + [
            .init("PROPFIND", scope, Self.listing(folder), next: .listing), inspect,
            .init("SEARCH", Self.searchPath, Self.listing(rows), next: .recentFiles(scope: "/files/generated%2Buid/Reports")),
        ]
        if admitted {
            let child = kind == "replaced" ? older.replacingOccurrences(of: "00000043oc-tested", with: "00000043oc-different") : older
            steps += [inspect, inspect, .init("PROPFIND", nested, Self.listing(parent + child), next: .listing), inspect]
        }
        let transport = ScriptedHTTP(steps)
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let root = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let selected = try await session.openFolder(try #require(root.items.first), from: root)
        if admitted {
            let result = try await session.showRecentFiles(from: selected)
            #expect(result.folder.isRecentFiles && result.folder.isMetadataSearch && !result.isIncomplete)
            #expect(result.items.map(\.name) == ["New.txt", "Old.txt"] && !result.canCreateFolder)
            let file = try #require(result.items.last)
            #expect(file.containingFolderNames == ["Reports", "Nested"] && !file.canReadText && !file.canDownload)
            await #expect(throws: WebDAVFailure.changed) { try await session.readText(file, in: result) }
            if kind == "replaced" {
                await #expect(throws: WebDAVFailure.changed) { try await session.openClassicSearchLocation(for: file, in: result) }
            } else {
                let opened = try await session.openClassicSearchLocation(for: file, in: result)
                #expect(opened.page.folder.name == "Nested" && opened.file == opened.page.items.first?.id)
            }
        } else {
            await #expect(throws: WebDAVFailure.unexpectedReply) { try await session.showRecentFiles(from: selected) }
        }
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test(arguments: ["file", "folder", "changedMount", "changedShare", "hidden", "cancelled"])
    func incomingNextcloudSharesOpenOnlyTheCheckedMountedItem(_ kind: String) async throws {
        let api = "/nextcloud/ocs/v2.php/apps/files_sharing/api/v1/shares"
        let target = kind == "folder" ? "/Team Notes/" : "/Shares/Incoming+File (2).txt"
        let parent = kind == "folder" ? "Team%20Notes/" : "Shares/"
        let leaf = kind == "folder" ? parent : parent + "Incoming%2BFile%20%282%29.txt"
        let route = Self.ownRoot + leaf
        let folder = kind == "folder"
        func share(_ target: String, hidden: Int = 0) -> String {
            #"{"id":"81","file_source":42,"file_target":"\#(target)","path":"/Owner File.txt","item_type":"\#(folder ? "folder" : "file")","share_type":0,"permissions":1,"hide_download":\#(hidden),"share_with":"generated+uid","uid_owner":"other-account"}"#
        }
        func reply(_ row: String) -> WebDAVHTTPResponse {
            .init(status: 200, body: Data(#"{"ocs":{"meta":{"status":"ok","statuscode":200},"data":[\#(row)]}}"#.utf8))
        }
        let binding = share(target, hidden: kind == "hidden" ? 1 : 0)
        let received = ScriptedHTTP.Step("GET", api + "?format=json&shared_with_me=true", reply(binding), next: .incomingShares(selected: false))
        let observed = folder ? Self.folder(route, id: "42").replacingOccurrences(of: "RCK", with: "RSG")
            : Self.file(route, extra: "<o:id>00000042oc-tested</o:id><o:permissions>RSG</o:permissions><d:getcontentlength>9</d:getcontentlength>")
        let chosen = ScriptedHTTP.Step("GET", api + "/81?format=json", reply(binding), next: .incomingShares(selected: true))
        var steps = Self.connectedSteps(row: "") + [received]
        if !["hidden", "cancelled"].contains(kind) {
            steps += [chosen, .init("PROPFIND", route, Self.listing(observed), next: .inspect)]
            let rows = folder ? observed : Self.folder(Self.ownRoot + parent, id: "11") + observed
            steps.append(.init("PROPFIND", Self.ownRoot + parent, Self.listing(rows), next: .listing))
            let second = kind == "changedShare" ? share("/Different.txt") : binding
            steps.append(.init("GET", api + "/81?format=json", reply(second), next: .incomingShares(selected: true)))
            if kind != "changedShare" {
                let mount = kind == "changedMount" ? observed.replacingOccurrences(of: "00000042oc-tested", with: "00000042oc-replaced") : observed
                steps.append(.init("PROPFIND", route, Self.listing(mount), next: .inspect))
            }
        }
        let transport = ScriptedHTTP(steps)
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let root = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let report = try await session.incomingClassicShares(in: root)
        if kind == "hidden" {
            #expect(report.items.isEmpty && report.isIncomplete)
        } else {
            let share = try #require(report.items.first)
            #expect(share.isFolder == folder && share.name == (folder ? "Team Notes" : "Incoming+File (2).txt"))
            if kind == "file" || kind == "folder" {
                let opened = try await session.openIncomingClassicShare(share.id, in: report, from: root)
                #expect(root.permitsIncomingShareTab(opened.page, for: share, selecting: opened.selectedID))
                #expect(opened.page.serverChanges == .readOnly && !opened.page.canCreateFolder && !opened.page.canCreateFileCopy)
                #expect(opened.page.folder.name == (folder ? "Team Notes" : "Shares"))
                #expect(opened.selectedID == opened.page.items.first?.id)
                await opened.session.disconnect()
            } else {
                await #expect(throws: WebDAVFailure.changed) {
                    try await session.openIncomingClassicShare(share.id, in: report, from: root) { kind != "cancelled" }
                }
            }
        }
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test func nextcloudTrashIsAccountBoundAndHasOnlyMetadataAuthority() async throws {
        let route = "/nextcloud/remote.php/dav/trashbin/generated%2Buid/trash/"
        let visible = Self.file(route + "Old%20Note.txt.d1725000000",
            extra: "<d:getcontentlength>12</d:getcontentlength><nc:trashbin-filename>Old Note.txt</nc:trashbin-filename>"
                + "<nc:trashbin-deletion-time>1725000000</nc:trashbin-deletion-time>"
                + "<nc:trashbin-original-location>Reports/Old Note.txt</nc:trashbin-original-location><o:favorite>0</o:favorite>")
        let mismatched = Self.folder(route + "Other.d1725000010/")
        let report = Self.listing(Self.folder(route) + visible + mismatched)
        let transport = ScriptedHTTP(Self.connectedSteps(row: "") + [
            .init("PROPFIND", route, report, next: .trashListing),
            .init("PROPFIND", route, report, next: .trashListing),
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .listing),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let root = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let trash = try await session.showTrash(from: root)
        let old = try #require(trash.items.first)
        #expect(trash.folder.isTrash && trash.folder != root.folder && trash.path == [root.folder, trash.folder])
        #expect(trash.items.count == 1 && trash.isIncomplete)
        #expect(old.name == "Old Note.txt" && old.originalLocation == "Reports/Old Note.txt" && old.byteCount == 12)
        #expect(old.deletedAt == Date(timeIntervalSince1970: 1_725_000_000) && old.modifiedAt == nil)
        #expect(!old.canDownload && !old.canReadText && !old.canSetFavorite && old.folder == nil && old.resource == nil)
        #expect(!trash.canCreateFolder && !trash.canCheckStorage && trash.observedFolder == nil)
        await #expect(throws: WebDAVFailure.changed) { try await session.readText(old, in: trash) }
        await #expect(throws: WebDAVFailure.changed) { try await session.setFavorite(true, on: old, in: trash) }
        await #expect(throws: WebDAVFailure.changed) { try await session.openFolder(old, from: trash) }
        await #expect(throws: WebDAVFailure.changed) { try await session.showFavorites(from: trash) }
        let refreshed = try await session.list(trash.folder)
        #expect(refreshed.folder == trash.folder && refreshed.id != trash.id)
        #expect(try await session.list(root.folder).folder.isRoot)
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test(arguments: [false, true])
    func opensCheckedNextcloudFormerFolderInAReadOnlyTab(_ replaceFolder: Bool) async throws {
        let trash = "/nextcloud/remote.php/dav/trashbin/generated%2Buid/trash/"
        let deletedPath = trash + "Deleted%20Note.txt.d1725000000"
        let deleted = Self.response(deletedPath, properties: """
            <d:resourcetype/><d:getcontentlength>12</d:getcontentlength><o:fileid>31</o:fileid><o:id>00000031oc-tested</o:id>
            <nc:trashbin-filename>Deleted Note.txt</nc:trashbin-filename><nc:trashbin-deletion-time>1725000000</nc:trashbin-deletion-time>
            <nc:trashbin-original-location>Reports/Deleted Note.txt</nc:trashbin-original-location>
            """)
        let folder = Self.ownRoot + "Reports/", root = Self.listing(Self.folder(Self.ownRoot))
        let transport = ScriptedHTTP(Self.connectedSteps(row: "") + [
            .init("PROPFIND", trash, Self.listing(Self.folder(trash) + deleted), next: .trashListing),
            .init("PROPFIND", deletedPath, Self.listing(deleted), next: .inspect),
            .init("PROPFIND", Self.ownRoot, root, next: .inspect),
            .init("PROPFIND", folder, Self.listing(Self.folder(folder, id: "14")), next: .listing),
            .init("PROPFIND", deletedPath, Self.listing(deleted), next: .inspect),
            .init("PROPFIND", Self.ownRoot, root, next: .inspect),
            .init("PROPFIND", folder, Self.listing(Self.folder(folder, id: replaceFolder ? "15" : "14")), next: .inspect),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let connected = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let page = try await session.showTrash(from: connected)
        let entry = try #require(page.items.first)
        #expect(page.canOpenTrashFormerFolder(entry) && page.canOpenFolderInNewTab(entry))
        if replaceFolder {
            await #expect(throws: WebDAVFailure.changed) { try await session.openFolderInNewTab(entry, in: page) }
        } else {
            let opened = try await session.openFolderInNewTab(entry, in: page)
            #expect(opened.page.folder.path == ["Reports"] && opened.page.serverChanges == .readOnly)
            #expect(!opened.page.canCreateFolder && opened.selectedID == nil)
            #expect(page.permitsFolderTab(opened.page, for: entry, selecting: nil))
            await opened.session.disconnect()
        }
        #expect(await transport.remaining == 0)
    }

    enum TrashBrowserLink: CaseIterable, Sendable { case valid, replaced, duplicate, unrepresentable }

    @Test(arguments: TrashBrowserLink.allCases)
    func nextcloudTrashBrowserLinksStayOnTheCurrentInstallation(_ mode: TrashBrowserLink) async throws {
        let trash = "/nextcloud/remote.php/dav/trashbin/generated%2Buid/trash/"
        let path = trash + "Private.txt.d1725000000"
        let number = mode == .unrepresentable ? "9007199254740992" : "31"
        let deleted = Self.response(path, properties: """
            <d:resourcetype/><d:getcontentlength>4</d:getcontentlength>
            <o:fileid>\(number)</o:fileid><o:id>00000031oc-test</o:id>
            <nc:trashbin-filename>Private.txt</nc:trashbin-filename><nc:trashbin-deletion-time>1725000000</nc:trashbin-deletion-time>
            <nc:trashbin-original-location>Reports/Private.txt</nc:trashbin-original-location>
            """)
        let duplicate = mode == .duplicate ? deleted.replacingOccurrences(of: "Private.txt", with: "Other.txt") : ""
        var steps = Self.connectedSteps(row: "") + [.init("PROPFIND", trash,
            Self.listing(Self.folder(trash) + deleted + duplicate), next: .trashListing)]
        if mode == .valid || mode == .replaced {
            let observed = mode == .replaced ? deleted.replacingOccurrences(of: "00000031oc-test", with: "00000032oc-test") : deleted
            steps.append(.init("PROPFIND", path, Self.listing(observed), next: .inspect))
        }
        let wire = ScriptedHTTP(steps)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: .readOnly)
        let start = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        await #expect(throws: WebDAVFailure.changed) { try await session.nextcloudTrashAddress(in: start) }
        let page = try await session.showTrash(from: start)
        let row = try #require(page.items.first)
        let expected = Self.serverName + "/index.php/apps/files/trashbin"
        #expect(try await session.nextcloudTrashAddress(in: page).absoluteString == expected)
        #expect(page.canShowInNextcloudTrash(row) == (mode == .valid || mode == .replaced))
        if mode == .valid {
            #expect(try await session.nextcloudTrashAddress(highlighting: row, in: page).absoluteString == expected + "/31")
        } else {
            await #expect(throws: WebDAVFailure.changed) { try await session.nextcloudTrashAddress(highlighting: row, in: page) }
        }
        await session.disconnect()
        await #expect(throws: WebDAVFailure.changed) { try await session.nextcloudTrashAddress(in: page) }
        #expect(await wire.remaining == 0)
    }

    enum TrashCopy: CaseIterable, Sendable {
        case stable, strongTag, missingID, replaced, changedBody
        case stagedUnquoted, stagedStrong, stagedChangedBody, stagingUnavailable
        var staged: Bool { [.stagedUnquoted, .stagedStrong, .stagedChangedBody, .stagingUnavailable].contains(self) }
    }

    @Test(arguments: TrashCopy.allCases)
    func checkedTrashCopyRequiresExactMetadataAndContent(_ mode: TrashCopy) async throws {
        let trash = "/nextcloud/remote.php/dav/trashbin/generated%2Buid/trash/"
        let path = trash + "Deleted%2Bnote.txt.d1725000000"
        let original = mode.staged ? Data(repeating: 0x7d, count: (4 << 20) + 17) : Data("Deleted generated content.\n".utf8)
        let tag = mode == .strongTag || mode == .stagedStrong ? "\"trash-version\"" : nil
        let ids = mode == .missingID ? "" : "<o:fileid>31</o:fileid><o:id>00000031oc-test</o:id>"
        let deleted = Self.response(path, properties: """
            <d:resourcetype/><d:getcontentlength>\(original.count)</d:getcontentlength>\(ids)
            <d:getetag>\(tag ?? "unquoted-server-tag")</d:getetag>
            <nc:trashbin-filename>Deleted+note.txt</nc:trashbin-filename><nc:trashbin-deletion-time>1725000000</nc:trashbin-deletion-time>
            <nc:trashbin-original-location>Reports/Deleted+note.txt</nc:trashbin-original-location>
            """)
        let file = Self.listing(deleted)
        let inspect = ScriptedHTTP.Step("PROPFIND", path, file, next: .inspect)
        let read = ScriptedHTTP.Step("GET", path, .init(status: 200, body: original, etag: tag), next: .download)
        var steps = Self.connectedSteps(row: "") + [.init("PROPFIND", trash,
            Self.listing(Self.folder(trash) + deleted), next: .trashListing)]
        switch mode {
        case .stable, .stagedUnquoted: steps += [inspect, read, inspect, read, inspect]
        case .strongTag, .stagedStrong: steps += [inspect, read, inspect]
        case .missingID, .stagingUnavailable: break
        case .replaced:
            steps += [.init("PROPFIND", path, Self.listing(deleted.replacingOccurrences(of: "00000031oc-test", with: "00000032oc-test")),
                            next: .inspect)]
        case .changedBody, .stagedChangedBody:
            let alternative = Data(repeating: 0x61, count: original.count)
            steps += [inspect, read, inspect, .init("GET", path, .init(status: 200, body: alternative), next: .download)]
        }
        let wire = ScriptedHTTP(steps)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: .readOnly)
        let start = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let page = try await session.showTrash(from: start)
        let row = try #require(page.items.first)
        #expect(row.canDownloadTrashCopy == (mode != .missingID) && !row.canDownload && !row.canReadText)
        #expect(row.requiresTrashDownloadStaging == mode.staged && !page.canCopyTrashToFormerFolder(row))

        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("Recovered.txt")
        let history = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let staging = mode.staged && mode != .stagingUnavailable ? root.appendingPathComponent("state", isDirectory: true) : nil
        if let staging { try await PrivateStateDirectory(directory: staging).prepare() }
        func prepare() async throws -> ReceivedFilePlan {
            try await session.prepareTrashCopy(row, in: page, to: target, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: staging) { true }
        }
        switch mode {
        case .stable, .strongTag, .stagedUnquoted, .stagedStrong:
            let plan = try await prepare()
            let saved = await engine.performReceivedFile(plan)
            #expect(saved.result.disposition == .succeeded)
            #expect(try Data(contentsOf: target) == original)
            #expect(try target.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
            let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(saved.recordID)).result.disposition == .succeeded)
        case .missingID: await #expect(throws: WebDAVFailure.unsupportedFile) { try await prepare() }
        case .replaced, .changedBody, .stagedChangedBody: await #expect(throws: WebDAVFailure.changed) { try await prepare() }
        case .stagingUnavailable: await #expect(throws: WebDAVFailure.downloadStagingUnavailable) { try await prepare() }
        }
        if let staging {
            let spool = staging.appendingPathComponent("nextcloud-download-staging", isDirectory: true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: spool.path).sorted() == [".record-lock", ".traverse-nextcloud-download-v1"])
        }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        #expect(await wire.remaining == 0)
        await session.disconnect()
    }

    enum TrashFolderCopy: CaseIterable, Sendable { case saved, replaced, changedBody, addedChildAfterRead, duplicateIdentity, occupied }

    @Test(arguments: TrashFolderCopy.allCases)
    func copiesOnlyAStableNextcloudTrashFolder(_ scenario: TrashFolderCopy) async throws {
        let trash = "/nextcloud/remote.php/dav/trashbin/generated%2Buid/trash/"
        let selected = trash + "Removed.d1725000000", empty = selected + "/Empty", member = selected + "/Body.txt"
        let bytes = Data("Exact removed draft.\n".utf8)
        func properties(_ name: String, id: String, asFolder: Bool) -> String {
            (asFolder ? "<d:resourcetype><d:collection/></d:resourcetype>" : "<d:resourcetype/><d:getcontentlength>\(bytes.count)</d:getcontentlength>")
                + "<o:fileid>\(id)</o:fileid><o:id>oc-fixture-\(id)</o:id><d:getetag>same-unquoted-tag</d:getetag>"
                + "<nc:trashbin-filename>\(name)</nc:trashbin-filename><nc:trashbin-deletion-time>1725000000</nc:trashbin-deletion-time>"
                + "<nc:trashbin-original-location>Former/\(name)</nc:trashbin-original-location>"
        }
        let root = Self.response(selected + "/", properties: properties("Removed", id: "31", asFolder: true))
        let folder = Self.response(empty + "/", properties: properties("Empty", id: "32", asFolder: true))
        let file = Self.response(member, properties: properties("Body.txt", id: scenario == .duplicateIdentity ? "32" : "33", asFolder: false))
        let extra = Self.response(selected + "/Late.txt", properties: properties("Late.txt", id: "34", asFolder: false))
        let rootInspect = ScriptedHTTP.Step("PROPFIND", selected, Self.listing(root), next: .inspect)
        let rootList = ScriptedHTTP.Step("PROPFIND", selected + "/", Self.listing(root + folder + file), next: .trashListing)
        let emptyList = ScriptedHTTP.Step("PROPFIND", empty + "/", Self.listing(folder), next: .trashListing)
        let completeInventory = [rootInspect, rootList, emptyList, rootInspect, rootInspect]
        let inspectFile = ScriptedHTTP.Step("PROPFIND", member, Self.listing(file), next: .inspect)
        let readFile = ScriptedHTTP.Step("GET", member, .init(status: 200, body: bytes), next: .download)
        var steps = Self.connectedSteps(row: "") + [.init("PROPFIND", trash, Self.listing(Self.folder(trash) + root), next: .trashListing)]
        if scenario == .duplicateIdentity {
            steps += [rootInspect, rootList, emptyList]
        } else {
            steps += completeInventory
            switch scenario {
            case .saved, .changedBody, .addedChildAfterRead:
                steps += completeInventory + [rootInspect, inspectFile, readFile, rootInspect, inspectFile]
                if scenario == .changedBody {
                    steps += [.init("GET", member, .init(status: 200, body: Data(repeating: 0x21, count: bytes.count)), next: .download)]
                } else {
                    steps += [readFile, rootInspect, inspectFile]
                    steps += scenario == .saved ? completeInventory
                        : [rootInspect, .init("PROPFIND", selected + "/", Self.listing(root + folder + file + extra), next: .trashListing),
                           emptyList, rootInspect, rootInspect]
                }
            case .replaced:
                steps += [.init("PROPFIND", selected, Self.listing(root.replacingOccurrences(of: "oc-fixture-31", with: "oc-fixture-41")),
                                next: .inspect)]
            case .occupied, .duplicateIdentity: break
            }
        }
        let wire = ScriptedHTTP(steps)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: .readOnly)
        let live = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let page = try await session.showTrash(from: live)
        let item = try #require(page.items.first)
        #expect(page.canDownloadFolder(item) && !item.canDownloadTrashCopy && !item.canDownload && !page.canCreateFolder)
        if scenario == .duplicateIdentity {
            await #expect(throws: WebDAVFailure.folderDownloadUnavailable) { try await session.inspectFolderDownload(item, in: page) }
        } else {
            let reviewed = try await session.inspectFolderDownload(item, in: page)
            #expect(reviewed.name == "Removed" && reviewed.fileCount == 1 && reviewed.folderCount == 1 && !reviewed.requiresStaging)
            let home = try LocalStorageTestFixtures.directory()
            defer { try? FileManager.default.removeItem(at: home) }
            let output = home.appendingPathComponent("Removed", isDirectory: true)
            let history = home.appendingPathComponent("History")
            let operations = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
            func prepare() async throws -> ReceivedDirectoryPlan {
                try await session.prepareFolderDownload(reviewed, in: page, to: output, using: operations,
                    chosenCloudRoots: [], retaining: true, confirming: { true })
            }
            if scenario == .occupied {
                try Data("Occupied".utf8).write(to: output, options: .withoutOverwriting)
                await #expect(throws: FileOperationFailure.conflict) { try await prepare() }
                #expect(try Data(contentsOf: output) == Data("Occupied".utf8))
            } else if scenario == .saved {
                let result = await operations.performReceivedDirectory(try await prepare())
                try #require(result.result.disposition == .succeeded)
                let file = output.appendingPathComponent("Body.txt"), folder = output.appendingPathComponent("Empty", isDirectory: true)
                let saved = try Data(contentsOf: file)
                let directories = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                #expect(saved == bytes && directories.isEmpty)
                for url in [output, file, folder] {
                    #expect(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
                }
                let cold = RecoverableFileOperations(journalDirectory: history, receivedFolderPublicQuarantinePolicy: .sourceQualification)
                #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
                #expect(!FileManager.default.fileExists(atPath: output.path))
            } else {
                await #expect(throws: WebDAVFailure.changed) { try await prepare() }
                #expect(!FileManager.default.fileExists(atPath: output.path))
            }
        }
        await session.disconnect()
        #expect(await wire.remaining == 0)
    }

    @MainActor @Test func nextcloudTrashRefusesForeignRowsAndReportsUnavailableExplicitly() async throws {
        let route = "/nextcloud/remote.php/dav/trashbin/generated%2Buid/trash/"
        let other = Self.file("/nextcloud/remote.php/dav/trashbin/another/trash/Other.txt.d1725000000")
        let transport = ScriptedHTTP(Self.connectedSteps(row: "") + [
            .init("PROPFIND", route, Self.listing(Self.folder(route) + other), next: .trashListing),
            .init("PROPFIND", route, .init(status: 404), next: .trashListing),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let root = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        await #expect(throws: WebDAVFailure.unexpectedReply) { try await session.showTrash(from: root) }
        await #expect(throws: WebDAVFailure.trashUnavailable) { try await session.showTrash(from: root) }
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test(arguments: [207, 412, 503]) func favoriteChangesUseOnlyTheSelectedPropertyAndCheckItsReply(status: Int) async throws {
        let url = Self.ownRoot + "Planning.txt"
        let opening = Self.file(url, extra: "<d:getcontentlength>5</d:getcontentlength><o:favorite>0</o:favorite>")
        let closed = opening.replacingOccurrences(of: ">0</o:favorite>", with: ">1</o:favorite>")
        let ack = status == 207 ? Self.listing(Self.response(url, properties: "<o:favorite/>")) : .init(status: status)
        var steps = Self.connectedSteps(row: opening)
        steps += [ .init("PROPFIND", url, Self.listing(opening), next: .inspect),
                   .init("PROPPATCH", url, ack, next: .favoriteChange) ]
        if status == 207 { steps.append(.init("PROPFIND", url, Self.listing(closed), next: .inspect)) }
        let transport = ScriptedHTTP(steps)
        let session = WebDAVSession(http: transport, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let item = try #require(page.items.first)
        #expect(item.isFavorite == false && item.canSetFavorite)
        let result = try await session.setFavorite(true, on: item, in: page)
        #expect(result == (status == 207 ? .updated : status == 412 ? .changed : .needsRefresh))
        #expect(await transport.favoriteRequests == 1)
        #expect(await transport.remaining == 0)
    }

    @MainActor @Test func stoppingSubmittedFavoriteReportsUnconfirmedWithoutRetry() async throws {
        let url = Self.ownRoot + "Planning.txt"
        let original = Self.file(url, extra: "<d:getcontentlength>5</d:getcontentlength><o:favorite>0</o:favorite>")
        let http = ScriptedHTTP(Self.connectedSteps(row: original) + [
            .init("PROPFIND", url, Self.listing(original), next: .inspect),
            .init("PROPPATCH", url, .init(status: 503), next: .heldFavoriteChange),
        ])
        let session = WebDAVSession(http: http, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let item = try #require(page.items.first)
        let task = Task { try await session.setFavorite(true, on: item, in: page) }
        let limit = ContinuousClock.now + .seconds(2)
        while await http.favoriteRequests == 0, ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await http.favoriteRequests == 1)
        task.cancel()
        #expect(try await task.value == .needsRefresh)
        #expect(await http.remaining == 0)
    }

    @MainActor @Test func changedWebDAVSelectionOrRevisionStopsBeforeChangingFavorites() async throws {
        let url = Self.ownRoot + "Planning.txt"
        let original = Self.file(url, extra: "<d:getcontentlength>5</d:getcontentlength><o:favorite>0</o:favorite>")
        let replaced = original.replacingOccurrences(of: "<o:fileid>42", with: "<o:fileid>43")
        let transport = ScriptedHTTP(Self.connectedSteps(row: original) + [
            .init("PROPFIND", url, Self.listing(replaced), next: .inspect),
            .init("PROPFIND", url, Self.listing(original), next: .inspect),
        ])
        let session = WebDAVSession(http: transport, pollInterval: .zero)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let item = try #require(page.items.first)
        await #expect(throws: WebDAVFailure.changed) { try await session.setFavorite(true, on: item, in: page) }
        await #expect(throws: WebDAVFailure.changed) { try await session.setFavorite(true, on: item, in: page) { false } }
        #expect(await transport.favoriteRequests == 0)
        #expect(await transport.remaining == 0)
    }

    @Test func davRefusesDuplicatesForeignHrefsUndeclaredTypesAndEntities() async throws {
        let folder = Self.folder(Self.ownRoot)
        let escaped = Self.file(Self.ownRoot + "deep%252Fhidden.txt")
        let unknownType = """
            <d:response><d:href>\(Self.ownRoot)None.txt</d:href>
            <d:propstat><d:prop><d:resourcetype/></d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat></d:response>
            """
        for body in [
            folder + Self.file(Self.ownRoot + "A.txt") + Self.file(Self.ownRoot + "%41.txt"),
            folder + Self.file(Self.ownRoot + "folder/Nested.txt"),
            folder + Self.file("/nextcloud/remote.php/dav/files/another/Other.txt"),
            folder + escaped,
            folder + unknownType,
        ] {
            await #expect(throws: WebDAVFailure.unexpectedReply) { try await Self.firstListing(Self.listing(body)) }
        }
        let foreign = Self.listing(folder + Self.file("https://another.example.test" + Self.ownRoot + "A.txt"))
        await #expect(throws: WebDAVFailure.differentServer) { try await Self.firstListing(foreign) }
        let entity = Data(#"<!DOCTYPE multistatus [<!ENTITY show "text">]><multistatus xmlns="DAV:"/>"#.utf8)
        await #expect(throws: WebDAVFailure.unexpectedReply) {
            try await Self.firstListing(.init(status: 207, body: entity))
        }
        let oversized = Self.listing((0...2_001).map { Self.file(Self.ownRoot + "A\($0).txt") }.joined())
        await #expect(throws: WebDAVFailure.responseLimit) { try await Self.firstListing(oversized) }
    }

    @Test func validatesStrongAndWeakTagsWithoutTreatingEitherAsDigests() {
        #expect(WebDAVETag("\"opaque-value\"")?.isStrong == true)
        #expect(WebDAVETag("W/\"opaque-value\"")?.isStrong == false)
        #expect(WebDAVETag("\"with space\"") == nil)
        #expect(WebDAVETag("invalid") == nil)
    }

    @Test func exactVersionIsRequiredBeforeAndAfterAFileRead() async throws {
        let path = Self.ownRoot + "Checked.txt"
        let row = Self.file(path, extra: "<d:getcontentlength>5</d:getcontentlength>")
        let checked = Self.listing(row)
        let changed = Self.listing(row.replacingOccurrences(of: "<o:fileid>42</o:fileid>", with: "<o:fileid>99</o:fileid>"))
        let bytes = Data("Test\n".utf8)
        let fetched = WebDAVHTTPResponse(status: 200, body: bytes, etag: "\"opaque\"")
        let beforeChange = ScriptedHTTP(Self.connectedSteps(row: row) + [
            .init("PROPFIND", path, changed, next: .inspect),
        ])
        let first = WebDAVSession(http: beforeChange)
        let initial = try await first.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let selected = try #require(initial.items.first)
        await #expect(throws: WebDAVFailure.changed) { try await first.readText(selected, in: initial) }
        #expect(await beforeChange.remaining == 0)

        let afterChange = ScriptedHTTP(Self.connectedSteps(row: row) + [
            .init("PROPFIND", path, checked, next: .inspect),
            .init("GET", path, fetched, next: .download),
            .init("PROPFIND", path, changed, next: .inspect),
        ])
        let second = WebDAVSession(http: afterChange)
        let page = try await second.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let another = try #require(page.items.first)
        await #expect(throws: WebDAVFailure.changed) { try await second.readText(another, in: page) }
        #expect(await afterChange.remaining == 0)

        let successful = ScriptedHTTP(Self.connectedSteps(row: row) + [
            .init("PROPFIND", path, checked, next: .inspect),
            .init("GET", path, fetched, next: .download),
            .init("PROPFIND", path, checked, next: .inspect),
        ])
        let third = WebDAVSession(http: successful)
        let ready = try await third.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let input = try #require(ready.items.first)
        let text = try await third.readText(input, in: ready)
        #expect(text.encoded == bytes)
        #expect(await successful.remaining == 0)
    }

    @Test func downloadChecksDestinationBeforeGETAndUsesMarkedColdUndo() async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let history = scope.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let path = Self.ownRoot + "Checked.txt"
        let bytes = Data("Checked Nextcloud file\n".utf8)
        let row = Self.file(path, extra: "<d:getcontentlength>\(bytes.count)</d:getcontentlength>")
        let observed = Self.listing(row)
        let transport = ScriptedHTTP(Self.connectedSteps(row: row) + [
            .init("PROPFIND", path, observed, next: .inspect),
            .init("GET", path, .init(status: 200, body: bytes, etag: "\"opaque\""), next: .download),
            .init("PROPFIND", path, observed, next: .inspect),
        ])
        let session = WebDAVSession(http: transport)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let rowItem = try #require(page.items.first)
        let original = scope.appendingPathComponent("Existing.txt")
        let occupied = Data("Keep the original".utf8)
        try occupied.write(to: original, options: .withoutOverwriting)
        let output = scope.appendingPathComponent("Received.txt")
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareDownload(rowItem, in: page, to: original, using: engine, chosenCloudRoots: [], retaining: true)
        }
        await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
            try await session.prepareDownload(rowItem, in: page, to: output, using: engine, chosenCloudRoots: [scope], retaining: true)
        }
        #expect(await transport.remaining == 3)
        #expect(try Data(contentsOf: original) == occupied)
        let plan = try await session.prepareDownload(rowItem, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(try Data(contentsOf: output) == bytes)
        #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let undone = await cold.undo(recordID: try #require(result.recordID))
        #expect(undone.result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: original) == occupied)
        #expect(await transport.remaining == 0)
    }

    @Test func nextcloudLargeDownloadStagesAndVerifiesBeforeMarkedPublication() async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("private-download-state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let journal = root.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let bytes = Data(repeating: 0x5e, count: (16 << 20) + 257)
        let path = Self.ownRoot + "Generated.bin"
        let row = Self.file(path, extra: "<d:getcontentlength>\(bytes.count)</d:getcontentlength>"
            + "<o:id>00000042oc-test-file</o:id><o:permissions>G</o:permissions>")
        let inspectFolder = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let inspectFile = ScriptedHTTP.Step("PROPFIND", path, Self.listing(row), next: .inspect)
        let replaced = ScriptedHTTP.Step("PROPFIND", path,
            Self.listing(row.replacingOccurrences(of: "00000042oc-test-file", with: "00000043oc-test-file")), next: .inspect)
        let read = ScriptedHTTP.Step("GET", path, .init(status: 200, body: bytes, etag: "\"opaque\""), next: .download)
        let partial = ScriptedHTTP.Step("GET", path, .init(status: 200, body: bytes, etag: "\"opaque\"",
            contentRange: "bytes 0-16777472/16777473"), next: .download)
        let http = ScriptedHTTP(Self.connectedSteps(row: row) + [inspectFolder, inspectFile, partial,
            inspectFolder, inspectFile, read,
            inspectFolder, inspectFile, read, inspectFolder, replaced,
            inspectFolder, inspectFile, read, inspectFolder, inspectFile])
        let session = WebDAVSession(http: http, pollInterval: .zero)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let item = try #require(page.items.first)
        #expect(item.canDownload && item.requiresDownloadStaging && !item.canReadText)
        let output = root.appendingPathComponent("Received.bin")
        await #expect(throws: WebDAVFailure.downloadStagingUnavailable) {
            try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true)
        }
        await #expect(throws: WebDAVFailure.changed) {
            try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true, stagingIn: state)
        }
        let cancelled = Task {
            try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true,
                stagingIn: state, receivedBytes: { _, _ in withUnsafeCurrentTask { $0?.cancel() } })
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await #expect(throws: WebDAVFailure.changed) {
            try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true, stagingIn: state)
        }
        let spool = state.appendingPathComponent("nextcloud-download-staging", isDirectory: true)
        let expectedStaging = [".record-lock", ".traverse-nextcloud-download-v1"]
        #expect(try FileManager.default.contentsOfDirectory(atPath: spool.path).sorted() == expectedStaging)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        let plan = try await session.prepareDownload(item, in: page, to: output, using: engine, chosenCloudRoots: [], retaining: true, stagingIn: state)
        #expect(plan.logicalBytes == UInt64(bytes.count) && !FileManager.default.fileExists(atPath: output.path))
        let result = await engine.performReceivedFile(plan)
        #expect(result.result.disposition == .succeeded)
        #expect(try Data(contentsOf: output) == bytes)
        #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: spool.path).sorted() == expectedStaging)
        let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(await http.remaining == 0)
    }

    @Test func versionHistoryBindsTheRawFileIDAndComparesOnlyTheCheckedSelectedVersion() async throws {
        let bytes = Data("Current generated text\n".utf8)
        let saved = Data("Earlier generated text\n".utf8)
        let currentRoute = Self.ownRoot + "Notes.txt"
        let currentRow = Self.versionSource(currentRoute, size: bytes.count)
        let current = ScriptedHTTP.Step("PROPFIND", currentRoute, Self.listing(currentRow), next: .inspect)
        let record = Self.versionRow(size: saved.count)
        let moving = Self.versionRow(size: bytes.count, stamp: Self.currentRevision)
        let history = ScriptedHTTP.Step("PROPFIND", Self.versionRoot, Self.listing(Self.folder(Self.versionRoot) + moving + record),
            next: .versionListing)
        let earlier = ScriptedHTTP.Step("PROPFIND", Self.versionPath, Self.listing(record), next: .versionInspect)
        let historicalBody = ScriptedHTTP.Step("GET", Self.versionPath,
            .init(status: 200, body: saved, etag: Self.revision), next: .rawVersionRead)
        let currentBody = ScriptedHTTP.Step("GET", currentRoute, .init(status: 200, body: bytes, etag: "\"opaque\""), next: .download)
        let compare = [current, earlier, historicalBody, earlier, current, current, currentBody, current, earlier, current]
        let transport = ScriptedHTTP(Self.connectedSteps(row: currentRow) + [current, history, current] + compare)
        let session = WebDAVSession(http: transport)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let item = try #require(page.items.first)
        #expect(item.canBrowseVersions(on: .nextcloud))
        let report = try await session.versionHistory(for: item, in: page)
        let version = try #require(report.versions.first)
        #expect(report.fileName == "Notes.txt" && report.canCompare && !report.isIncomplete)
        #expect(report.versions.map(\.id) == [Self.revision])
        #expect(version.id == Self.revision && version.label == "Reviewed" && version.canReadText)
        await #expect(throws: WebDAVFailure.changed) { try await session.readTextVersion(id: "1234", from: report, in: page) }
        await #expect(throws: WebDAVFailure.changed) {
            try await session.readTextVersion(id: Self.currentRevision, from: report, in: page)
        }
        let comparison = try await session.compareTextVersion(id: version.id, from: report, in: page)
        #expect(comparison.saved.encoded == saved && comparison.current.encoded == bytes)
        await session.disconnect()
        await #expect(throws: WebDAVFailure.changed) { try await session.readTextVersion(id: version.id, from: report, in: page) }
        #expect(await transport.remaining == 0)
    }

    enum ClassicVersion: CaseIterable, Sendable { case exact, weakTag, wrongObject, changedBeforeRead }

    enum VersionLabel: CaseIterable, Sendable { case verified, unlabelled, lateLabel, refusedValidator, lostReply, cancelled, preview, unreported }

    @MainActor @Test(arguments: VersionLabel.allCases)
    func nextcloudLabelsOneEarlierVersionAndRetainsUnconfirmedMetadata(_ mode: VersionLabel) async throws {
        let path = Self.ownRoot + "Notes.txt", proposed = "Review & release <QA>"
        let current = Self.versionSource(path, size: 21).replacingOccurrences(of: ">RG<", with: ">RGW<")
        let original = ScriptedHTTP.Step("PROPFIND", path, Self.listing(current), next: .inspect)
        let beforeLabel = Self.versionRow(size: 12)
        func revision(_ label: String) -> String {
            if mode == .unlabelled && label == "Reviewed" {
                return Self.response(Self.versionPath,
                    properties: "<d:resourcetype/><d:getcontentlength>12</d:getcontentlength><d:getetag>\(Self.revision)</d:getetag>",
                    unavailable: "<nc:version-label/>")
            }
            if mode == .unreported { return beforeLabel.replacingOccurrences(of: "<nc:version-label>Reviewed</nc:version-label>", with: "") }
            return beforeLabel.replacingOccurrences(of: ">Reviewed<", with: ">\(label)<")
        }
        let available = ScriptedHTTP.Step("PROPFIND", Self.versionRoot,
            Self.listing(Self.folder(Self.versionRoot) + revision("Reviewed") + Self.versionRow(size: 21, stamp: Self.currentRevision)),
            next: .versionListing)
        func owned(_ row: String) -> String {
            row.replacingOccurrences(of: "</d:prop>", with: "<o:owner-id>generated+uid</o:owner-id><o:share-types/><nc:mount-type/></d:prop>")
        }
        let pinnedParent = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(owned(Self.folder(Self.ownRoot))), next: .inspect)
        let pinnedFile = ScriptedHTTP.Step("PROPFIND", path, Self.listing(owned(current)), next: .inspect)
        func readVersion(_ label: String) -> [ScriptedHTTP.Step] {
            [pinnedParent, pinnedFile, .init("PROPFIND", Self.versionPath, Self.listing(revision(label)), next: .versionInspect)]
        }
        let signedIn = Self.connectedSteps(row: current)
        let report = signedIn + [original, available, original]
        var steps = report
        let receivesConfirmation = mode == .verified || mode == .unlabelled
        let expectsWrite = receivesConfirmation || mode == .refusedValidator || mode == .lostReply
        if expectsWrite || mode == .lateLabel {
            steps += readVersion("Reviewed") + readVersion(mode == .lateLabel ? "Another client changed it" : "Reviewed")
        }
        let escaped = "Review &amp; release &lt;QA&gt;"
        if expectsWrite {
            let reply: WebDAVHTTPResponse = switch mode {
            case .verified, .unlabelled: Self.listing(Self.response(Self.versionPath, properties: "<nc:version-label/>"))
            case .refusedValidator: .init(status: 412)
            default: .init(status: 503)
            }
            steps.append(.init("PROPPATCH", Self.versionPath, reply, next: .versionLabel(escaped)))
            if receivesConfirmation { steps += readVersion(escaped) }
        }
        let wire = ScriptedHTTP(steps)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: mode == .preview ? .previewCheckedChanges : .qualifiedWrites)
        let server = try WebDAVServer(address: Self.serverName)
        let page = try await session.connect(to: server) { _ in true }
        let item = try #require(page.items.first)
        let versions = try await session.versionHistory(for: item, in: page)
        let selected = try #require(versions.versions.first)
        let admitsLabel = mode != .preview && mode != .unreported
        #expect(versions.versions.map(\.id) == [Self.revision] && versions.canLabel(selected) == admitsLabel)
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        try await PrivateStateDirectory(directory: state).prepare()
        let history = NextcloudVersionLabelHistory(stateDirectory: state)
        func submit() async throws -> NextcloudVersionLabelOutcome {
            try await session.labelNextcloudVersion(id: selected.id, from: versions, in: page, as: proposed, recording: history) {
                mode != .cancelled
            }
        }
        if expectsWrite {
            let outcome = try await submit()
            #expect(outcome == (receivesConfirmation ? .verified : mode == .refusedValidator ? .changed : .needsReview))
        } else {
            await #expect(throws: admitsLabel ? WebDAVFailure.changed : .versionLabelUnavailable) { try await submit() }
        }
        #expect(await wire.versionLabelRequests == (expectsWrite ? 1 : 0))
        #expect(await wire.remaining == 0)
        if mode != .preview {
            #expect(try await session.pendingNextcloudVersionLabels(in: page, history: history).count == (mode == .lostReply ? 1 : 0))
        }
        if mode == .lostReply {
            let nextWire = ScriptedHTTP(report + readVersion("Reviewed") + readVersion(escaped))
            let cold = WebDAVSession(http: nextWire, pollInterval: .zero)
            let fresh = try await cold.connect(to: server) { _ in true }
            let selectedItem = try #require(fresh.items.first)
            let freshVersions = try await cold.versionHistory(for: selectedItem, in: fresh)
            let review = try #require(try await cold.pendingNextcloudVersionLabels(in: fresh, history: history).first)
            await #expect(throws: WebDAVFailure.versionLabelNeedsReview) {
                try await cold.labelNextcloudVersion(id: selected.id, from: freshVersions, in: fresh,
                    as: "Do not resubmit", recording: history) { true }
            }
            #expect(try await cold.checkNextcloudVersionLabel(review, in: fresh, history: history) == .matchingLabel)
            try await cold.clearNextcloudVersionLabel(review, in: fresh, history: history)
            #expect(try await cold.pendingNextcloudVersionLabels(in: fresh, history: history).isEmpty)
            #expect(await nextWire.versionLabelRequests == 0)
            #expect(await nextWire.remaining == 0)
        }
    }

    @Test(arguments: ClassicVersion.allCases)
    func classicOwnCloudUsesTheSelectedHistoricalFileAndExactTag(_ mode: ClassicVersion) async throws {
        let account = "generated-uid"
        let fileRoot = "/owncloud/remote.php/dav/files/\(account)/", currentPath = fileRoot + "Notes.txt"
        let catalog = "/owncloud/remote.php/dav/meta/42/v/", revision = "1725000000"
        let current = Data("Current generated ownCloud file\n".utf8)
        let previous = Data("Previous generated ownCloud file\n".utf8)
        let currentRow = Self.versionSource(currentPath, size: current.count)
            .replacingOccurrences(of: "<o:permissions>RG</o:permissions>", with: "<o:permissions>RDNVW</o:permissions>")
        let probe = ScriptedHTTP.Step("PROPFIND", currentPath, Self.listing(currentRow), next: .inspect)
        let tag = "\"prior-strong-validator\""
        func entry(_ path: String, tag: String, count: Int) -> String {
            Self.response(path, properties: "<d:resourcetype/><d:getetag>\(tag)</d:getetag><d:getcontentlength>\(count)</d:getcontentlength>"
                + "<d:getlastmodified>Fri, 30 Aug 2024 06:40:00 GMT</d:getlastmodified>")
        }
        func versions(_ row: String) -> ScriptedHTTP.Step {
            .init("PROPFIND", catalog, Self.listing(Self.folder(catalog) + row), next: .classicVersionListing)
        }
        let enteredCatalog = mode == .wrongObject ? catalog.replacingOccurrences(of: "/42/", with: "/43/") : catalog
        let stored = versions(entry(enteredCatalog + revision, tag: mode == .weakTag ? "W/" + tag : tag, count: previous.count))
        let profile = WebDAVHTTPResponse(status: 200,
            body: Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"generated-uid"}}}"#.utf8))
        var script: [ScriptedHTTP.Step] = [
            .init("GET", "/owncloud/ocs/v1.php/cloud/user?format=json", profile, next: .profile),
            .init("PROPFIND", fileRoot, Self.listing(Self.folder(fileRoot) + currentRow), next: .listing),
            probe, stored,
        ]
        if mode != .wrongObject { script.append(probe) }
        if mode == .exact {
            script += [probe, stored, .init("GET", catalog + revision, .init(status: 200, body: previous, etag: tag), next: .download), stored, probe]
        } else if mode == .changedBeforeRead {
            script += [probe, versions(entry(catalog + revision, tag: "\"changed\"", count: previous.count))]
        }
        let transport = ScriptedHTTP(script, login: account, secret: "generated-local-token")
        let session = WebDAVSession(http: transport)
        let page = try await session.connectOwnCloud(to: WebDAVServer(address: "https://cloud.example.test/owncloud"),
                                                      username: account, appPassword: "generated-local-token")
        let item = try #require(page.items.first)
        #expect(item.canBrowseVersions(on: .ownCloudServer))
        if mode == .wrongObject {
            await #expect(throws: WebDAVFailure.unexpectedReply) { try await session.versionHistory(for: item, in: page) }
        } else {
            let history = try await session.versionHistory(for: item, in: page)
            #expect(history.versions.map(\.id) == [revision] && history.stagedDownloadScope == nil)
            if mode == .exact {
                let saved = try await session.readTextVersion(id: revision, from: history, in: page)
                #expect(saved.encoded == previous)
            } else {
                if mode == .weakTag { #expect(history.versions.first?.canReadText == false) }
                await #expect(throws: WebDAVFailure.changed) { try await session.readTextVersion(id: revision, from: history, in: page) }
            }
        }
        await session.disconnect()
        #expect(await transport.remaining == 0)
    }

    enum EarlierCopy: CaseIterable, Sendable { case verified, changedBytesWithSameTag, readOnly }

    @MainActor @Test(arguments: EarlierCopy.allCases)
    func earlierVersionCopyRequiresExactHistoricalBytesAndDoesNotReplaceCurrent(_ mode: EarlierCopy) async throws {
        let saved = Data("Earlier generated text\n".utf8)
        let currentPath = Self.ownRoot + "Notes.txt"
        let current = Self.versionSource(currentPath, size: 6)
        let original = ScriptedHTTP.Step("PROPFIND", currentPath, Self.listing(current), next: .inspect)
        let earlier = Self.versionRow(size: saved.count)
        let listed = ScriptedHTTP.Step("PROPFIND", Self.versionRoot,
            Self.listing(Self.folder(Self.versionRoot) + earlier), next: .versionListing)
        let metadata = ScriptedHTTP.Step("PROPFIND", Self.versionPath, Self.listing(earlier), next: .versionInspect)
        let folder = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        func read(_ body: Data) -> [ScriptedHTTP.Step] {
            [folder, original, metadata, .init("GET", Self.versionPath,
                .init(status: 200, body: body, etag: Self.revision), next: .rawVersionRead), metadata, original, folder]
        }
        let route = Self.ownRoot + "Earlier%20Copy.txt"
        let vacant = ScriptedHTTP.Step("PROPFIND", route, .init(status: 404), next: .inspect)
        let createdRow = Self.file(route,
            extra: "<d:getcontentlength>\(saved.count)</d:getcontentlength><o:id>00000043oc-tested</o:id><o:permissions>RG</o:permissions>")
            .replacingOccurrences(of: "<o:fileid>42</o:fileid>", with: "<o:fileid>43</o:fileid>")
        let created = ScriptedHTTP.Step("PROPFIND", route, Self.listing(createdRow), next: .inspect)
        let readback = ScriptedHTTP.Step("GET", route, .init(status: 200, body: saved, etag: #""opaque""#), next: .download)
        var steps = Self.connectedSteps(row: current) + [original, listed, original]
        if mode != .readOnly {
            var later = saved
            if mode == .changedBytesWithSameTag { later[0] ^= 1 }
            steps += [folder, vacant] + read(saved) + [folder, vacant] + read(later)
            if mode == .verified {
                steps += [.init("PUT", route, .init(status: 201, createdFileID: "00000043oc-tested"), next: .createFile(saved, hold: false)),
                          created, created, readback, created, folder]
            }
        }
        let wire = ScriptedHTTP(steps)
        let session = WebDAVSession(http: wire, pollInterval: .zero,
            serverChanges: mode == .readOnly ? .readOnly : .previewCheckedChanges)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let item = try #require(page.items.first)
        #expect(page.canCopyEarlierVersionOnServer(of: item) == (mode != .readOnly))
        let versions = try await session.versionHistory(for: item, in: page)
        let selected = try #require(versions.versions.first)
        #expect(selected.canCopyOnServer)
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let history = WebDAVFileCopyHistory(stateDirectory: area)
        if mode == .verified {
            let result = try await session.copyEarlierVersionOnServer(id: selected.id, from: versions, named: "Earlier Copy.txt",
                in: page, history: history) { true }
            #expect(result == .created)
        } else {
            let refusal: WebDAVFailure = mode == .readOnly ? .fileCopyUnavailable : .changed
            await #expect(throws: refusal) {
                try await session.copyEarlierVersionOnServer(id: selected.id, from: versions, named: "Earlier Copy.txt",
                    in: page, history: history) { true }
            }
        }
        #expect(await wire.fileRequests == (mode == .verified ? 1 : 0))
        #expect(await wire.remaining == 0)
        if mode != .readOnly { #expect(try await session.pendingFileCopies(in: page, history: history).isEmpty) }
    }

    @Test func versionHistoryRejectsForeignRowsAndChangedCurrentFileBeforeFetchingABody() async throws {
        let path = Self.ownRoot + "Notes.txt"
        let currentRow = Self.versionSource(path, size: 6)
        let current = ScriptedHTTP.Step("PROPFIND", path, Self.listing(currentRow), next: .inspect)
        let foreign = Self.versionRow(size: 5).replacingOccurrences(of: Self.versionPath, with: "https://outside.example/" + Self.revision)
        let first = ScriptedHTTP(Self.connectedSteps(row: currentRow) + [current,
            .init("PROPFIND", Self.versionRoot, Self.listing(Self.folder(Self.versionRoot) + foreign), next: .versionListing)])
        let one = WebDAVSession(http: first)
        let server = try WebDAVServer(address: Self.serverName)
        let page = try await one.connect(to: server) { _ in true }
        let selected = try #require(page.items.first)
        await #expect(throws: WebDAVFailure.differentServer) { try await one.versionHistory(for: selected, in: page) }
        #expect(await first.remaining == 0)

        let record = Self.versionRow(size: 5)
        let report = ScriptedHTTP.Step("PROPFIND", Self.versionRoot, Self.listing(Self.folder(Self.versionRoot) + record), next: .versionListing)
        let changedIdentity = currentRow.replacingOccurrences(of: "00000042oc-tested", with: "00000099oc-tested")
        let changedDate = currentRow.replacingOccurrences(of: "Sun, 15 Jun 2025 15:06:40 GMT", with: "Fri, 30 Aug 2024 06:40:00 GMT")
        for changed in [changedIdentity, changedDate] {
            let second = ScriptedHTTP(Self.connectedSteps(row: currentRow) + [current, report, current,
                .init("PROPFIND", path, Self.listing(changed), next: .inspect)])
            let two = WebDAVSession(http: second)
            let next = try await two.connect(to: server) { _ in true }
            let loaded = try await two.versionHistory(for: try #require(next.items.first), in: next)
            await #expect(throws: WebDAVFailure.changed) {
                try await two.readTextVersion(id: Self.revision, from: loaded, in: next)
            }
            #expect(await second.remaining == 0)
        }
    }

    @Test(arguments: [false, true])
    func versionDownloadChecksTheLocalNameAndWritesOnlyTheSelectedBinaryVersion(changesDuringRead: Bool) async throws {
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let history = scope.appendingPathComponent("history")
        let operations = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let occupied = scope.appendingPathComponent("Existing.bin"), output = scope.appendingPathComponent("Earlier.bin")
        let canary = Data([1, 2, 3]), saved = Data(repeating: 0xe7, count: (64 << 10) + 1)
        try canary.write(to: occupied, options: .withoutOverwriting)
        let currentRoute = Self.ownRoot + "Notes.txt"
        let currentRow = Self.versionSource(currentRoute, size: 6)
        let current = ScriptedHTTP.Step("PROPFIND", currentRoute, Self.listing(currentRow), next: .inspect)
        let record = Self.versionRow(size: saved.count)
        let catalog = ScriptedHTTP.Step("PROPFIND", Self.versionRoot, Self.listing(Self.folder(Self.versionRoot) + record), next: .versionListing)
        let earlier = ScriptedHTTP.Step("PROPFIND", Self.versionPath, Self.listing(record), next: .versionInspect)
        let body = ScriptedHTTP.Step("GET", Self.versionPath, .init(status: 200, body: saved, etag: Self.revision), next: .rawVersionRead)
        let replaced = ScriptedHTTP.Step("PROPFIND", Self.versionPath, Self.listing(Self.versionRow(size: saved.count - 1)), next: .versionInspect)
        let verify = changesDuringRead ? [replaced] : [earlier, current]
        let transport = ScriptedHTTP(Self.connectedSteps(row: currentRow) + [current, catalog, current, current, earlier, body] + verify)
        let session = WebDAVSession(http: transport)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let report = try await session.versionHistory(for: #require(page.items.first), in: page)
        let selected = try #require(report.versions.first)
        #expect(selected.canDownload && !selected.canReadText)
        let remaining = await transport.remaining
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareVersionDownload(id: selected.id, from: report, in: page, to: occupied, using: operations,
                chosenCloudRoots: [], retaining: true)
        }
        await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
            try await session.prepareVersionDownload(id: selected.id, from: report, in: page, to: output, using: operations,
                chosenCloudRoots: [scope], retaining: true)
        }
        await #expect(throws: FileOperationFailure.sourceChanged) {
            try await session.prepareVersionDownload(id: selected.id, from: report, in: page, to: output, using: operations,
                chosenCloudRoots: [], retaining: true, confirming: { false })
        }
        #expect(await transport.remaining == remaining)
        let prepare = {
            try await session.prepareVersionDownload(id: selected.id, from: report, in: page, to: output, using: operations,
                chosenCloudRoots: [], retaining: true)
        }
        if changesDuringRead {
            await #expect(throws: WebDAVFailure.changed) { try await prepare() }
        } else {
            let accepted = await operations.performReceivedFile(try await prepare())
            #expect(accepted.result.disposition == .succeeded)
            #expect(try Data(contentsOf: output) == saved)
            #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
            let cold = RecoverableFileOperations(journalDirectory: history, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            let undone = await cold.undo(recordID: try #require(accepted.recordID))
            #expect(undone.result.disposition == .succeeded)
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: occupied) == canary)
        #expect(await transport.remaining == 0)
    }

    enum LargeVersionRead: CaseIterable, Sendable { case rawTimestamp, mismatchedBytes, conditional }

    @Test(arguments: LargeVersionRead.allCases)
    func largerNextcloudVersionsStageBoundedBytesAndCheckTheirValidator(_ mode: LargeVersionRead) async throws {
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state", isDirectory: true), journal = root.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
        let saved = Data(repeating: 0xb7, count: (16 << 20) + 73)
        let path = Self.ownRoot + "Notes.txt"
        let currentRow = Self.versionSource(path, size: 6)
        let current = ScriptedHTTP.Step("PROPFIND", path, Self.listing(currentRow), next: .inspect)
        let parent = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let tag = mode == .conditional ? "\"\(Self.revision)\"" : Self.revision
        let row = Self.versionRow(size: saved.count).replacingOccurrences(of: "<d:getetag>\(Self.revision)</d:getetag>",
            with: "<d:getetag>\(tag)</d:getetag>")
        let catalog = ScriptedHTTP.Step("PROPFIND", Self.versionRoot, Self.listing(Self.folder(Self.versionRoot) + row), next: .versionListing)
        let historical = ScriptedHTTP.Step("PROPFIND", Self.versionPath, Self.listing(row), next: .versionInspect)
        func receive(_ body: Data) -> ScriptedHTTP.Step {
            .init("GET", Self.versionPath, .init(status: 200, body: body, etag: tag), next: mode == .conditional ? .download : .rawVersionRead)
        }
        let checks = [parent, current, historical]
        var script = Self.connectedSteps(row: currentRow) + [current, catalog, current] + checks + [receive(saved)] + checks
        if mode == .rawTimestamp { script += [receive(saved)] + checks }
        if mode == .mismatchedBytes {
            var changed = saved
            changed[changed.count - 1] ^= 1
            script += [receive(changed)]
        }
        let fixture = ScriptedHTTP(script)
        let session = WebDAVSession(http: fixture, pollInterval: .zero, serverChanges: .readOnly)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let report = try await session.versionHistory(for: #require(page.items.first), in: page)
        let revision = try #require(report.versions.first)
        #expect(!revision.canDownload && report.canDownload(revision, stagingAvailable: true)
            && !report.canDownload(revision, stagingAvailable: false))

        let output = root.appendingPathComponent("Earlier.bin"), occupied = root.appendingPathComponent("Occupied.bin")
        try Data([7]).write(to: occupied, options: .withoutOverwriting)
        await #expect(throws: FileOperationFailure.conflict) {
            try await session.prepareVersionDownload(id: revision.id, from: report, in: page, to: occupied, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: state)
        }
        let prepare: @Sendable () async throws -> ReceivedFilePlan = {
            try await session.prepareVersionDownload(id: revision.id, from: report, in: page, to: output, using: engine,
                chosenCloudRoots: [], retaining: true, stagingIn: state)
        }
        if mode == .mismatchedBytes {
            await #expect(throws: WebDAVFailure.changed) { try await prepare() }
        } else {
            let result = await engine.performReceivedFile(try await prepare())
            #expect(result.result.disposition == .succeeded)
            #expect(try Data(contentsOf: output) == saved)
            #expect(try output.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
            let cold = RecoverableFileOperations(journalDirectory: journal, receivedDownloadPublicQuarantinePolicy: .sourceQualification)
            #expect(await cold.undo(recordID: try #require(result.recordID)).result.disposition == .succeeded)
        }
        let spool = state.appendingPathComponent("nextcloud-download-staging", isDirectory: true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: spool.path).sorted() == [".record-lock", ".traverse-nextcloud-download-v1"])
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: occupied) == Data([7]))
        #expect(await fixture.remaining == 0)
    }

    enum FolderDownloadReply: CaseIterable, Sendable {
        case checked, nested, listingChanged, depthLimit, stagingUnavailable, totalLimit, classic, classicMounted
    }

    @Test(arguments: FolderDownloadReply.allCases)
    func folderDownloadUsesTheReviewedManifestAndOrdinaryLocalDestination(_ outcome: FolderDownloadReply) async throws {
        let classic = outcome == .classic || outcome == .classicMounted
        let scope = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: scope) }
        let journal = scope.appendingPathComponent("history")
        let engine = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
        let occupied = scope.appendingPathComponent("Existing"), output = scope.appendingPathComponent("Reports")
        let original = Data([7, 9]), body = Data([3, 4, 6, 1])
        try original.write(to: occupied, options: .withoutOverwriting)

        let route = Self.ownRoot + "Reports/"
        let nestedRoute = route + "Charts/"
        let emptyRoute = route + "Empty/"
        let memberRoute = (outcome == .nested ? nestedRoute : route) + "Report.bin"
        let parent = Self.folder(Self.ownRoot)
        let folder = Self.folder(route, id: "12")
        let nested = Self.folder(nestedRoute, id: "13")
        let empty = Self.folder(emptyRoute, id: "14")
        let memberBytes = switch outcome {
        case .stagingUnavailable: (16 << 20) + 1
        case .totalLimit: (64 << 20) + 1
        default: body.count
        }
        let permissions = switch outcome {
        case .classic: "RDNVW"
        case .classicMounted: "MRDNVW"
        default: "RG"
        }
        let member = Self.file(memberRoute, extra: "<o:id>00000042oc-tested</o:id><o:permissions>\(permissions)</o:permissions>"
            + "<d:getcontentlength>\(memberBytes)</d:getcontentlength>")
        let parentCheck = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(parent), next: .inspect)
        let inventory = ScriptedHTTP.Step("PROPFIND", route, Self.listing(folder + member), next: .listing)
        let changed = ScriptedHTTP.Step("PROPFIND", route,
            Self.listing(folder + member.replacingOccurrences(of: "\"opaque\"", with: "\"changed\"")), next: .listing)
        let inspect = ScriptedHTTP.Step("PROPFIND", memberRoute, Self.listing(member), next: .inspect)
        let media = ScriptedHTTP.Step("GET", memberRoute, .init(status: 200, body: body, etag: "\"opaque\""), next: .download)
        let reviewed: [ScriptedHTTP.Step] = if outcome == .nested {
            [parentCheck, .init("PROPFIND", route, Self.listing(folder + nested + empty), next: .listing),
                .init("PROPFIND", nestedRoute, Self.listing(nested + member), next: .listing),
                .init("PROPFIND", emptyRoute, Self.listing(empty), next: .listing)]
        } else { [parentCheck, inventory] }
        let profile = WebDAVHTTPResponse(status: 200,
            body: Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"generated+uid"}}}"#.utf8))
        let before: [ScriptedHTTP.Step] = classic ? [
            .init("GET", "/nextcloud/ocs/v1.php/cloud/user?format=json", profile, next: .profile),
            .init("PROPFIND", Self.ownRoot, Self.listing(parent + folder), next: .listing),
        ] : Self.connectedSteps(row: folder)
        let tail: [ScriptedHTTP.Step]
        if outcome == .depthLimit {
            let routes = (0...5).map { route + String(repeating: "More/", count: $0) }
            tail = [parentCheck] + (0..<5).map { depth in
                let listing = Self.folder(routes[depth], id: String(12 + depth))
                    + Self.folder(routes[depth + 1], id: String(13 + depth))
                return .init("PROPFIND", routes[depth], Self.listing(listing), next: .listing)
            }
        } else if outcome == .stagingUnavailable || outcome == .totalLimit || outcome == .classicMounted {
            tail = reviewed
        } else {
            tail = reviewed + reviewed + [inspect, media, inspect] + (outcome == .listingChanged ? [parentCheck, changed] : reviewed)
        }
        let transport = ScriptedHTTP(before + tail)
        let session = WebDAVSession(http: transport)
        let server = try WebDAVServer(address: Self.serverName)
        let page = if classic {
            try await session.connectOwnCloud(to: server, username: "generated@example.test", appPassword: "generated-app-password")
        } else { try await session.connect(to: server) { _ in true } }
        let item = try #require(page.items.first)
        #expect(page.canDownloadFolder(item))
        if outcome == .depthLimit || outcome == .classicMounted {
            await #expect(throws: WebDAVFailure.folderDownloadUnavailable) { try await session.inspectFolderDownload(item, in: page) }
        } else if outcome == .stagingUnavailable {
            await #expect(throws: WebDAVFailure.downloadStagingUnavailable) { try await session.inspectFolderDownload(item, in: page) }
        } else if outcome == .totalLimit {
            await #expect(throws: WebDAVFailure.folderDownloadSizeLimit(maximumMiB: 64)) {
                try await session.inspectFolderDownload(item, in: page, allowingStaging: true)
            }
        } else {
            let folder = try await session.inspectFolderDownload(item, in: page)
            #expect(folder.fileCount == 1 && folder.folderCount == (outcome == .nested ? 2 : 0)
                && folder.logicalBytes == Int64(body.count))
            let remaining = await transport.remaining
            await #expect(throws: FileOperationFailure.conflict) {
                try await session.prepareFolderDownload(folder, in: page, to: occupied, using: engine, chosenCloudRoots: [],
                    retaining: true, confirming: { true })
            }
            await #expect(throws: FileOperationFailure.cloudTextDestinationUnsupported) {
                try await session.prepareFolderDownload(folder, in: page, to: output, using: engine, chosenCloudRoots: [scope],
                    retaining: true, confirming: { true })
            }
            await #expect(throws: FileOperationFailure.sourceChanged) {
                try await session.prepareFolderDownload(folder, in: page, to: output, using: engine, chosenCloudRoots: [],
                    retaining: true, confirming: { false })
            }
            #expect(await transport.remaining == remaining)
            let prepare = {
                try await session.prepareFolderDownload(folder, in: page, to: output, using: engine, chosenCloudRoots: [],
                    retaining: true, confirming: { true })
            }
            if outcome == .listingChanged {
                await #expect(throws: WebDAVFailure.changed) { try await prepare() }
            } else {
                let result = await engine.performReceivedDirectory(try await prepare())
                #expect(result.result.disposition == .succeeded)
                let file = output.appendingPathComponent(outcome == .nested ? "Charts/Report.bin" : "Report.bin")
                #expect(try Data(contentsOf: file) == body)
                let folders = outcome == .nested ? [output.appendingPathComponent("Charts"), output.appendingPathComponent("Empty")] : []
                for url in [output, file] + folders {
                    #expect(try url.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties?.isEmpty == false)
                }
                if outcome == .nested {
                    #expect(try FileManager.default.contentsOfDirectory(atPath: output.appendingPathComponent("Empty").path).isEmpty)
                }
                let cold = RecoverableFileOperations(journalDirectory: journal, receivedFolderPublicQuarantinePolicy: .sourceQualification)
                let undo = await cold.undo(recordID: try #require(result.recordID))
                #expect(undo.result.disposition == .succeeded)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
        #expect(try Data(contentsOf: occupied) == original)
        #expect(await transport.remaining == 0)
    }

    private static let versionRoot = "/nextcloud/remote.php/dav/versions/generated%2Buid/versions/42/"
    private static let revision = "1725000000"
    private static let versionPath = versionRoot + revision
    private static let currentRevision = "1750000000"

    private static func versionSource(_ path: String, size: Int) -> String {
        file(path, extra: "<d:getcontentlength>\(size)</d:getcontentlength><o:id>00000042oc-tested</o:id><o:permissions>RG</o:permissions>"
            + "<d:getlastmodified>Sun, 15 Jun 2025 15:06:40 GMT</d:getlastmodified>")
    }

    private static func versionRow(size: Int, stamp: String = revision) -> String {
        response(versionRoot + stamp, properties: "<d:resourcetype/><d:getcontentlength>\(size)</d:getcontentlength>"
            + "<d:getetag>\(stamp)</d:getetag><nc:version-label>Reviewed</nc:version-label>")
    }

    @MainActor @Test(arguments: [(201, false), (412, false), (503, false), (201, true), (503, true)])
    func fileCopyUsesOneConditionalPutAndKeepsAnUnconfirmedRecord(reply: (status: Int, large: Bool)) async throws {
        let (status, large) = reply
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let sourceURL = area.appendingPathComponent("Generated.txt")
        let bytes = large ? Data(repeating: 0x28, count: 16 << 20) : Data("Generated bytes.\n".utf8)
        try bytes.write(to: sourceURL, options: .withoutOverwriting)
        let source = try await NextcloudUploadSource.observe(sourceURL, excluding: [], retaining: true)
        let history = WebDAVFileCopyHistory(stateDirectory: area)
        let route = Self.ownRoot + "Reviewed%20Copy.txt"
        let rootInspect = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let missing = ScriptedHTTP.Step("PROPFIND", route, .init(status: 404), next: .inspect)
        let readback = Self.listing(Self.file(route, extra: "<d:getcontentlength>\(bytes.count)</d:getcontentlength><o:id>00000042oc-tested</o:id><o:permissions>GDRVW</o:permissions>"))
        let observed = ScriptedHTTP.Step("PROPFIND", route, readback, next: .inspect)
        let read = ScriptedHTTP.Step("GET", route, .init(status: 200, body: bytes, etag: "\"opaque\""), next: .download)
        var steps = Self.connectedSteps(row: "") + [rootInspect, missing, rootInspect, missing,
            .init("PUT", route, .init(status: status, createdFileID: "00000042oc-tested"), next: .createFile(bytes, hold: false))]
        if status == 201 { steps += [observed, observed, read, observed, rootInspect] }
        let fixture = ScriptedHTTP(steps)
        let session = WebDAVSession(http: fixture, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let server = try WebDAVServer(address: Self.serverName)
        let page = try await session.connect(to: server) { _ in true }
        #expect(page.canCreateFileCopy)
        if large {
            let smallURL = area.appendingPathComponent("Small.txt")
            try Data().write(to: smallURL, options: .withoutOverwriting)
            let small = try await NextcloudUploadSource.observe(smallURL, excluding: [], retaining: true)
            await #expect(throws: WebDAVFailure.invalidUploadGroup) {
                try await session.uploadFileCopies([small, source], in: page, excluding: [], history: history,
                    confirming: { true }, reporting: { _, _ in })
            }
            await #expect(throws: WebDAVFailure.localUploadUnavailable) {
                try await NextcloudUploadFolder.observe(area, excluding: [], retaining: true)
            }
            #expect(await fixture.fileRequests == 0)
        }
        let outcome = try await session.uploadFileCopy(source, named: "Reviewed Copy.txt", in: page, excluding: [], history: history) { true }
        #expect(outcome == (status == 201 ? .created : .needsReview))
        #expect(await fixture.fileRequests == 1)
        #expect(await fixture.remaining == 0)
        #expect(try Data(contentsOf: sourceURL) == bytes)
        if status == 201 {
            #expect(try await session.pendingFileCopies(in: page, history: history).isEmpty)
        } else {
            await session.disconnect()
            let coldFixture = ScriptedHTTP(Self.connectedSteps(row: "") + [rootInspect, observed, observed, read, observed, rootInspect])
            let cold = WebDAVSession(http: coldFixture, pollInterval: .zero, serverChanges: .previewCheckedChanges)
            let reopened = try await cold.connect(to: server) { _ in true }
            let pending = try await cold.pendingFileCopies(in: reopened, history: history)
            let item = try #require(pending.first)
            let version = if case .classic(let intent) = item.record { intent.version } else { 0 }
            #expect(pending.count == 1 && item.displayName == "Reviewed Copy.txt" && version == (large ? 2 : 1))
            #expect(try await cold.checkFileCopy(item, in: reopened, history: history) == .matchingBytes)
            try await cold.clearFileCopy(item, in: reopened, history: history)
            #expect(try await cold.pendingFileCopies(in: reopened, history: history).isEmpty)
            #expect(await coldFixture.fileRequests == 0)
            #expect(await coldFixture.remaining == 0)
        }
    }

    enum DescendantCopyReviewCase: CaseIterable, Sendable {
        case matching, vacant, foreignAccount, changedAnchor, replacedParent, sharedAncestor, lateAncestorChange
    }

    @MainActor @Test(arguments: [false, true])
    func classicOwnCloudRefusesStagedUploadsBeforeAnyRequest(large: Bool) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let folder = area.appendingPathComponent("Local Upload", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([0x61]).write(to: folder.appendingPathComponent("Member.txt"), options: .withoutOverwriting)
        let file = area.appendingPathComponent("Upload.txt")
        let bytes = Data(repeating: 0x61, count: large ? WebDAVSession.maximumOwnCloudUploadBytes + 1 : 4)
        try bytes.write(to: file, options: .withoutOverwriting)
        let source = try await NextcloudUploadSource.observe(file, excluding: [], retaining: true, allowingChunked: true)
        let tree = try await NextcloudUploadFolder.observe(folder, excluding: [], retaining: true)
        let wire = ScriptedHTTP([
            .init("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile),
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .listing),
        ])
        let server = try WebDAVServer(address: Self.serverName)
        let session = WebDAVSession(http: wire, serverChanges: .previewCheckedChanges)
        let page = try await session.connectOwnCloud(to: server, username: "generated@example.test", appPassword: "generated-app-password")
        let copies = WebDAVFileCopyHistory.ownCloudServer(stateDirectory: area)
        let folders = WebDAVFolderHistory(stateDirectory: area)
        #expect(page.canCreateFolder && page.canReviewFileCopies && page.canReceiveOwnCloudFileCopy && page.canReceiveMovedFile)
        #expect(!page.allowsOwnCloudUploads && !page.canUploadOwnCloudFile && !page.canUploadOwnCloudFolder && !page.canCreateEmptyTextFile)
        await #expect(throws: WebDAVFailure.fileCopyUnavailable) {
            try await session.createEmptyTextFile(named: "Held.txt", in: page, history: copies) { true }
        }
        await #expect(throws: WebDAVFailure.fileCopyUnavailable) {
            try await session.uploadFileCopy(source, named: "Held.txt", in: page, excluding: [], history: copies, stagingIn: area) { true }
        }
        await #expect(throws: WebDAVFailure.fileCopyUnavailable) {
            try await session.uploadLocalFolder(tree, named: "Held folder", in: page, excluding: [], folders: folders, copies: copies,
                confirming: { true }, reporting: { _, _ in })
        }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try await session.pendingFileCopies(in: page, history: copies).isEmpty)
        #expect(try await session.pendingFolderReviews(in: page, history: folders).isEmpty)
        #expect(await wire.remaining == 0)
    }

    @Test func classicOwnCloudChunkTransportRefusesEachStageRequest() async throws {
        let wire = ScriptedHTTP([])
        let server = try WebDAVServer(address: Self.serverName)
        let credential = try WebDAVCredential(login: "generated@example.test", secret: "generated-app-password")
        let client = WebDAVClient(server: server, credential: credential, userID: "generated%2Buid", http: wire)
        let tag = try #require(WebDAVETag("\"stage\""))
        let steps: [WebDAVChunkedUpload.Step] = [.start, .part(number: 1, bytes: Data([1])), .publish(stagedTag: tag)]
        for step in steps {
            await #expect(throws: WebDAVFailure.fileCopyUnavailable) {
                try await client.sendChunkedUpload(step, id: UUID(), to: ["Held.txt"], byteCount: 1, via: .ownCloudServer)
            }
        }
    }

    @MainActor @Test(arguments: [.nextcloud, .ownCloudServer] as [WebDAVProvider], DescendantCopyReviewCase.allCases)
    func copyActivityChecksOneRecordedDescendantFromTheConnectedRoot(provider: WebDAVProvider,
        mode: DescendantCopyReviewCase) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let history = provider == .nextcloud ? WebDAVFileCopyHistory(stateDirectory: area)
            : WebDAVFileCopyHistory.ownCloudServer(stateDirectory: area)
        let server = try WebDAVServer(address: Self.serverName)
        let root = Self.ownRoot, branch = root + "Projects/", parent = branch + "Reports/"
        let target = parent + "Reviewed.txt"
        // Include a persisted Classic staged receipt as well as the original small-receipt cases.
        let staged = provider == .ownCloudServer && mode == .matching
        let bytes = staged ? Data(repeating: 0x61, count: WebDAVSession.maximumOwnCloudUploadBytes + 1)
            : Data("Generated checked copy.\n".utf8)
        func folder(_ path: String, id: String = "10", shared: Bool = false) -> ScriptedHTTP.Step {
            let row = Self.folder(path, id: id)
            let displayed = shared ? row.replacingOccurrences(of: "RCK", with: "RCKS") : row
            return .init("PROPFIND", path, Self.listing(displayed), next: .inspect)
        }
        let rootInspect = folder(root), branchInspect = folder(branch, id: "11"), parentInspect = folder(parent, id: "12")
        let outputRow = Self.file(target, extra: "<d:getcontentlength>\(bytes.count)</d:getcontentlength>"
            + "<o:id>00000042oc-tested</o:id><o:permissions>GDRVW</o:permissions>")
        let output = ScriptedHTTP.Step("PROPFIND", target, Self.listing(outputRow), next: .inspect)
        let download = ScriptedHTTP.Step("GET", target, .init(status: 200, body: bytes, etag: "\"opaque\""), next: .download)
        var steps: [ScriptedHTTP.Step] = [
            .init("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile),
            .init("PROPFIND", root, Self.listing(Self.folder(root)), next: .listing),
        ]
        switch mode {
        case .matching:
            steps += [rootInspect, branchInspect, parentInspect, output]
            steps += staged ? [parentInspect, output, download, parentInspect, output] : [output, download, output]
            steps += [rootInspect, branchInspect, parentInspect]
        case .vacant: steps += [rootInspect, branchInspect, parentInspect, .init("PROPFIND", target, .init(status: 404), next: .inspect),
            rootInspect, branchInspect, parentInspect]
        case .foreignAccount: break
        case .changedAnchor: steps += [folder(root, id: "13"), branchInspect, parentInspect]
        case .replacedParent: steps += [rootInspect, branchInspect, folder(parent, id: "13")]
        case .sharedAncestor: steps += [rootInspect, folder(branch, id: "11", shared: true)]
        case .lateAncestorChange: steps += [rootInspect, branchInspect, parentInspect, output, output, download, output,
            rootInspect, folder(branch, id: "13")]
        }
        let wire = ScriptedHTTP(steps)
        let login = "generated@example.test", secret = "generated-app-password"
        let credential = try WebDAVCredential(login: login, secret: secret)
        let userID = try #require(WebDAVServer.wireSegment(mode == .foreignAccount ? "another-account" : "generated+uid"))
        let binding = WebDAVClient(server: server, credential: credential, userID: userID, http: wire)
        let intent = WebDAVFileCopyIntent(version: staged ? 4 : 1, id: UUID(), account: try WebDAVFolderIntent.accountBinding(binding, provider: provider),
            path: ["Projects", "Reports"], parentID: "12", parentInstanceID: "00000012oc-tested", name: "Reviewed.txt",
            bytes: bytes.count, digest: WebDAVOriginalSaveIntent.digest(bytes))
        do {
            let reservation = try await history.add(intent)
            withExtendedLifetime(reservation) {}
        }
        let session = WebDAVSession(http: wire, serverChanges: .previewCheckedChanges)
        let page = if provider == .nextcloud {
            try await session.connectNextcloud(to: server, username: login, appPassword: secret)
        } else {
            try await session.connectOwnCloud(to: server, username: login, appPassword: secret)
        }
        let records = try await session.pendingFileCopies(in: page, history: history)
        #expect(records.map(\.displayName) == (mode == .foreignAccount ? [] : ["Projects / Reports / Reviewed.txt"]))
        let review = mode == .foreignAccount ? WebDAVFileCopyReview(intent: intent) : try #require(records.first)
        switch mode {
        case .matching: #expect(try await session.checkFileCopy(review, in: page, history: history) == .matchingBytes)
        case .vacant: #expect(try await session.checkFileCopy(review, in: page, history: history) == .nameVacant)
        default:
            let failure: WebDAVFailure = mode == .sharedAncestor ? .folderCreationUnavailable : .changed
            await #expect(throws: failure) { try await session.checkFileCopy(review, in: page, history: history) }
        }
        #expect(try await session.pendingFileCopies(in: page, history: history).map(\.id) == records.map(\.id))
        #expect(await wire.fileRequests == 0)
        #expect(await wire.remaining == 0)
    }

    @MainActor @Test func folderUploadRefusesAnIncompleteOrChangedLocalSnapshotBeforeCreating() async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let directory = area.appendingPathComponent("Selection", isDirectory: true)
        let child = directory.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let shown = try await NextcloudUploadFolder.observe(directory, excluding: [], retaining: true)
        #expect(shown.entryPaths == ["Nested/"])
        let deeper = child.appendingPathComponent("Deeper", isDirectory: true)
        try FileManager.default.createDirectory(at: deeper, withIntermediateDirectories: false)
        let nested = try await NextcloudUploadFolder.observe(directory, excluding: [], retaining: true)
        #expect(nested.entryPaths == ["Nested/", "Nested/Deeper/"])
        await #expect(throws: WebDAVFailure.localUploadUnavailable) {
            _ = try await NextcloudUploadFolder.observe(directory, excluding: [], retaining: true, allowingSubfolders: false)
        }
        let beyondLimit = deeper.appendingPathComponent("Another Level", isDirectory: true)
        try FileManager.default.createDirectory(at: beyondLimit, withIntermediateDirectories: false)
        await #expect(throws: WebDAVFailure.localUploadUnavailable) {
            _ = try await NextcloudUploadFolder.observe(directory, excluding: [], retaining: true)
        }
        try FileManager.default.removeItem(at: beyondLimit)
        for index in 1...3 {
            try FileManager.default.createDirectory(at: child.appendingPathComponent("Other \(index)", isDirectory: true), withIntermediateDirectories: false)
        }
        await #expect(throws: WebDAVFailure.localUploadUnavailable) {
            _ = try await NextcloudUploadFolder.observe(directory, excluding: [], retaining: true)
        }
        try FileManager.default.removeItem(at: child)
        let original = directory.appendingPathComponent("First.txt")
        try Data("Generated.\n".utf8).write(to: original, options: .withoutOverwriting)
        await #expect(throws: WebDAVFailure.localUploadUnavailable) {
            _ = try await NextcloudUploadFolder.observe(directory, excluding: [directory], retaining: true)
        }
        let source = try await NextcloudUploadFolder.observe(directory, excluding: [], retaining: true)
        #expect(source.entryPaths == ["First.txt"])
        let fixture = ScriptedHTTP(Self.connectedSteps(row: ""))
        let session = WebDAVSession(http: fixture, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let server = try WebDAVServer(address: Self.serverName)
        let page = try await session.connect(to: server) { _ in true }
        try Data().write(to: directory.appendingPathComponent("Added.txt"), options: .withoutOverwriting)
        let folders = WebDAVFolderHistory(stateDirectory: area), copies = WebDAVFileCopyHistory(stateDirectory: area)
        await #expect(throws: WebDAVFailure.changed) {
            _ = try await session.uploadLocalFolder(source, named: "New Folder", in: page, excluding: [], folders: folders, copies: copies,
                confirming: { true }, reporting: { _, _ in })
        }
        let remaining = await fixture.remaining, writes = await fixture.fileRequests
        #expect(remaining == 0 && writes == 0)
        #expect(try await session.pendingFolderReviews(in: page, history: folders).isEmpty)
        #expect(try await session.pendingFileCopies(in: page, history: copies).isEmpty)
        await session.disconnect()
    }

    @MainActor @Test(arguments: [true, false]) func fileCopyGroupChecksAllNamesAndStopsAtUnconfirmedItem(occupied: Bool) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let bytes = Data("Generated batch bytes.\n".utf8)
        let names = ["First.txt", "Second.txt", "Later.txt"]
        let history = WebDAVFileCopyHistory(stateDirectory: area)
        var sources: [NextcloudUploadSource] = []
        for name in names {
            let url = area.appendingPathComponent(name)
            try bytes.write(to: url, options: .withoutOverwriting)
            sources.append(try await NextcloudUploadSource.observe(url, excluding: [], retaining: true))
        }
        let paths = names.map { Self.ownRoot + $0 }
        let parent = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        func missing(_ path: String) -> ScriptedHTTP.Step { .init("PROPFIND", path, .init(status: 404), next: .inspect) }
        func observed(_ path: String) -> ScriptedHTTP.Step {
            let row = Self.file(path, extra: "<d:getcontentlength>\(bytes.count)</d:getcontentlength>"
                + "<o:id>00000042oc-tested</o:id><o:permissions>GDRVW</o:permissions>")
            return .init("PROPFIND", path, Self.listing(row), next: .inspect)
        }
        func put(_ path: String, status: Int) -> ScriptedHTTP.Step {
            .init("PUT", path, .init(status: status, createdFileID: "00000042oc-tested"), next: .createFile(bytes, hold: false))
        }
        let first = paths[0], second = paths[1], later = paths[2]
        var steps = Self.connectedSteps(row: "") + [parent, missing(first)]
        if occupied {
            steps.append(observed(second))
        } else {
            steps += [missing(second), missing(later), parent, missing(first), parent, missing(first), put(first, status: 201),
                      observed(first), observed(first), .init("GET", first, .init(status: 200, body: bytes, etag: "\"opaque\""), next: .download),
                      observed(first), parent, parent, missing(second), parent, missing(second), put(second, status: 503)]
        }
        let wire = ScriptedHTTP(steps)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        var progress: [Int] = []
        let result = try await session.uploadFileCopies(sources, in: page, excluding: [], history: history,
            confirming: { true }, reporting: { completed, _ in progress.append(completed) })
        #expect(result.total == 3 && result.verified == (occupied ? 0 : 1))
        switch result.stop {
        case .refused(let name, _) where occupied: #expect(name == names[1])
        case .unconfirmed(let name) where !occupied: #expect(name == names[1])
        default: Issue.record("Unexpected Nextcloud group result")
        }
        #expect(progress == (occupied ? [] : [0, 1]))
        #expect(await wire.fileRequests == (occupied ? 0 : 2))
        #expect(await wire.remaining == 0)
        #expect(try await session.pendingFileCopies(in: page, history: history).map(\.displayName) == (occupied ? [] : [names[1]]))
        for name in names { #expect(try Data(contentsOf: area.appendingPathComponent(name)) == bytes) }
    }

    @MainActor @Test func stoppingSubmittedEmptyNextcloudFileKeepsItsSingleUnconfirmedIntent() async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let history = WebDAVFileCopyHistory(stateDirectory: area)
        let route = Self.ownRoot + "Blank.txt"
        let parent = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let vacant = ScriptedHTTP.Step("PROPFIND", route, .init(status: 404), next: .inspect)
        let wire = ScriptedHTTP(Self.connectedSteps(row: "") + [parent, vacant, parent, vacant,
            .init("PUT", route, .init(status: 201), next: .createFile(Data(), hold: true))])
        let server = try WebDAVServer(address: Self.serverName)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let current = try await session.connect(to: server) { _ in true }
        let task = Task { try await session.createEmptyTextFile(named: "Blank.txt", in: current, history: history) { true } }
        let deadline = ContinuousClock.now + .seconds(2)
        while await wire.fileRequests == 0, .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        task.cancel()
        #expect(try await task.value == .needsReview)
        #expect(await wire.fileRequests == 1)
        #expect(await wire.remaining == 0)
        #expect(try await session.pendingFileCopies(in: current, history: history).count == 1)
        let readOnly = WebDAVSession(http: ScriptedHTTP(Self.connectedSteps(row: "")), pollInterval: .zero, serverChanges: .readOnly)
        let readOnlyPage = try await readOnly.connect(to: server) { _ in true }
        await #expect(throws: WebDAVFailure.fileCopyUnavailable) {
            try await readOnly.createEmptyTextFile(named: "Blank.txt", in: readOnlyPage, history: history) { true }
        }
    }

    @MainActor @Test(arguments: [true, false]) func draftCopyChecksTheExactOriginalBytesBeforeCreatingNewName(originalMatches: Bool) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let original = Data("Original\n".utf8), modified = Data("Modified\n".utf8), submitted = Data("Edited draft\n".utf8)
        let originalRoute = Self.ownRoot + "Original.txt", destination = Self.ownRoot + "Draft%20Copy.txt"
        let originalRow = Self.file(originalRoute, extra: "<d:getcontentlength>\(original.count)</d:getcontentlength><o:id>00000042oc-original</o:id><o:permissions>GRNW</o:permissions>")
        let outputRow = Self.file(destination, extra: "<d:getcontentlength>\(submitted.count)</d:getcontentlength><o:id>00000052oc-new</o:id><o:permissions>GRNW</o:permissions>")
            .replacingOccurrences(of: "<o:fileid>42", with: "<o:fileid>52")
        let root = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let source = ScriptedHTTP.Step("PROPFIND", originalRoute, Self.listing(originalRow), next: .inspect)
        let vacant = ScriptedHTTP.Step("PROPFIND", destination, .init(status: 404), next: .inspect)
        let output = ScriptedHTTP.Step("PROPFIND", destination, Self.listing(outputRow), next: .inspect)
        func body(_ route: String, _ bytes: Data) -> ScriptedHTTP.Step {
            .init("GET", route, .init(status: 200, body: bytes, etag: "\"opaque\""), next: .download)
        }
        var steps = Self.connectedSteps(row: originalRow) + [root, source, body(originalRoute, original), source, root,
            root, vacant, root, vacant, root, source, body(originalRoute, originalMatches ? original : modified), source]
        if originalMatches {
            steps += [root, .init("PUT", destination, .init(status: 201, createdFileID: "00000052oc-new"),
                next: .createFile(submitted, hold: false)), output, output, body(destination, submitted), output, root]
        }
        let wire = ScriptedHTTP(steps)
        let history = WebDAVFileCopyHistory(stateDirectory: area)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let snapshot = try await session.readTextForEditing(try #require(page.items.first), in: page)
        #expect(snapshot.contents.encoded == original)
        let draft = try #require(snapshot.draft)
        #expect(draft.showsOriginal(in: page))
        let value = try TextDocumentValue.original(submitted)
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await session.publishDraftCopy(value, named: "oRIGINAL.txt", of: draft, in: page, history: history) { true }
        }
        if originalMatches {
            #expect(try await session.publishDraftCopy(value, named: "Draft Copy.txt", of: draft, in: page, history: history) { true } == .created)
        } else {
            await #expect(throws: WebDAVFailure.changed) {
                try await session.publishDraftCopy(value, named: "Draft Copy.txt", of: draft, in: page, history: history) { true }
            }
        }
        #expect(await wire.fileRequests == (originalMatches ? 1 : 0))
        #expect(try await session.pendingFileCopies(in: page, history: history).isEmpty)
        #expect(await wire.remaining == 0)
    }

    enum DraftOriginalReply: CaseIterable, Sendable { case edited, replaced, shared, changedDuringRead }

    @MainActor @Test(arguments: DraftOriginalReply.allCases) func comparesOnlyTheCurrentRevisionOfTheSameDraftOriginal(
        reply: DraftOriginalReply
    ) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let before = Data("Original\n".utf8), after = Data("Changed on server\n".utf8)
        let path = Self.ownRoot + "Draft.txt"
        let parent = Self.folder(Self.ownRoot)
        let folder = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(parent), next: .inspect)
        func row(_ body: Data, tag: String, id: String = "42", permissions: String = "G") -> String {
            Self.file(path, extra: "<d:getcontentlength>\(body.count)</d:getcontentlength><o:id>000000\(id)oc-file</o:id><o:permissions>\(permissions)</o:permissions>")
                .replacingOccurrences(of: "\"opaque\"", with: tag)
                .replacingOccurrences(of: "<o:fileid>42</o:fileid>", with: "<o:fileid>\(id)</o:fileid>")
        }
        func observed(_ row: String) -> ScriptedHTTP.Step {
            .init("PROPFIND", path, Self.listing(row), next: .inspect)
        }
        func body(_ data: Data, tag: String) -> ScriptedHTTP.Step {
            .init("GET", path, .init(status: 200, body: data, etag: tag), next: .download)
        }
        let original = row(before, tag: "\"opaque\"")
        let current = row(after, tag: "\"edited\"", id: reply == .replaced ? "61" : "42", permissions: reply == .shared ? "GS" : "G")
        var steps = Self.connectedSteps(row: original) + [folder, observed(original), body(before, tag: "\"opaque\""), observed(original), folder,
            folder, observed(current)]
        if reply == .edited || reply == .changedDuringRead {
            steps += [observed(current), body(after, tag: "\"edited\""),
                      observed(reply == .edited ? current : row(after, tag: "\"later\""))]
        }
        if reply == .edited { steps.append(folder) }
        steps.append(.init("PROPFIND", Self.ownRoot, Self.listing(parent + current), next: .listing))
        let http = ScriptedHTTP(steps)
        let session = WebDAVSession(http: http, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let selected = try #require(page.items.first)
        let opened = try await session.readTextForEditing(selected, in: page)
        let draft = try #require(opened.draft)
        #expect(opened.contents.encoded == before && draft.showsCurrentOriginal(in: page))
        if reply == .edited {
            #expect(try await session.readDraftOriginal(draft, in: page).encoded == after)
        } else {
            await #expect(throws: WebDAVFailure.changed) { try await session.readDraftOriginal(draft, in: page) }
        }
        let refreshed = try await session.list(page.folder)
        #expect(draft.showsCurrentOriginal(in: refreshed) == (reply == .edited || reply == .changedDuringRead))
        #expect(!draft.showsOriginal(in: refreshed))
        await #expect(throws: WebDAVFailure.changed) {
            try await session.publishDraftCopy(opened.contents, named: "New Copy.txt", of: draft, in: refreshed,
                history: WebDAVFileCopyHistory(stateDirectory: area)) { true }
        }
        #expect(await http.remaining == 0)
        #expect(await http.fileRequests == 0)
    }

    enum DuplicateReply: String, CaseIterable, Sendable { case created, larger, lostLargeReply, sourceChanged, reusedIdentity, exceedsLimit }

    @MainActor @Test(arguments: DuplicateReply.allCases) func nextcloudDuplicateRequiresNewIdentityAndExactData(reply: DuplicateReply) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let source = Self.ownRoot + "Source.txt", destination = Self.ownRoot + "Source%20Copy.txt"
        let body = reply == .larger || reply == .lostLargeReply ? Data(repeating: 0x75, count: 5 << 20) : Data("Verified bytes\n".utf8)
        let different = Data("Replaced bytes\n".utf8)
        let observedSize = reply == .exceedsLimit ? NextcloudUploadSource.maximumBytes + 1 : body.count
        let sourceRow = Self.file(source, extra: "<d:getcontentlength>\(observedSize)</d:getcontentlength><o:id>00000042oc-source</o:id><o:permissions>G</o:permissions>")
        let newID = reply == .reusedIdentity ? "00000042oc-source" : "00000052oc-copy"
        let targetRow = Self.file(destination, extra: "<d:getcontentlength>\(body.count)</d:getcontentlength><o:id>\(newID)</o:id><o:permissions>G</o:permissions>")
            .replacingOccurrences(of: "<o:fileid>42", with: "<o:fileid>52")
        let root = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let original = ScriptedHTTP.Step("PROPFIND", source, Self.listing(sourceRow), next: .inspect)
        let missing = ScriptedHTTP.Step("PROPFIND", destination, .init(status: 404), next: .inspect)
        let output = ScriptedHTTP.Step("PROPFIND", destination, Self.listing(targetRow), next: .inspect)
        func get(_ path: String, _ bytes: Data) -> ScriptedHTTP.Step {
            .init("GET", path, .init(status: 200, body: bytes, etag: "\"opaque\""), next: .download)
        }
        let copied = reply == .created || reply == .larger
        var steps = Self.connectedSteps(row: sourceRow)
        if reply != .exceedsLimit {
            steps += [root, missing, original, get(source, body), original, root, missing,
                original, get(source, reply == .sourceChanged ? different : body), original]
            if reply != .sourceChanged {
                let result: WebDAVHTTPResponse = reply == .lostLargeReply ? .init(status: 503) : .init(status: 201, createdFileID: newID)
                steps.append(.init("COPY", source, result, next: .duplicateFile(destination)))
                if reply != .lostLargeReply { steps.append(output) }
            }
        }
        if copied { steps += [output, get(destination, body), output, root] }
        if reply == .lostLargeReply { steps += [root, output, output, get(destination, body), output, root] }
        let wire = ScriptedHTTP(steps)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let history = WebDAVFileCopyHistory(stateDirectory: area)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let row = try #require(page.items.first)
        #expect(page.canDuplicateNextcloudFile(row) == (reply != .exceedsLimit))
        if reply == .sourceChanged || reply == .exceedsLimit {
            let issue: WebDAVFailure = reply == .sourceChanged ? .changed : .unsupportedFile
            await #expect(throws: issue) {
                try await session.duplicateNextcloudFile(row, named: "Source Copy.txt", in: page, history: history) { true }
            }
        } else {
            let outcome = try await session.duplicateNextcloudFile(row, named: "Source Copy.txt", in: page, history: history) { true }
            #expect(outcome == (copied ? .created : .needsReview))
        }
        let receipts = try await session.pendingFileCopies(in: page, history: history)
        #expect(receipts.map(\.displayName) == ([.reusedIdentity, .lostLargeReply].contains(reply) ? ["Source Copy.txt"] : []))
        if reply == .lostLargeReply {
            let review = try #require(receipts.first)
            let valid = if case .classic(let intent) = review.record { intent.version == 2 && intent.bytes == body.count }
                else { false }
            #expect(valid)
            #expect(try await session.checkFileCopy(review, in: page, history: history) == .matchingBytes)
        }
        #expect(await wire.remaining == 0)
        #expect(await wire.fileRequests == ([.sourceChanged, .exceedsLimit].contains(reply) ? 0 : 1))
    }

    enum OwnCloudDuplicateReply: String, CaseIterable, Sendable { case copied, lostResponse, occupied }

    @MainActor @Test(arguments: OwnCloudDuplicateReply.allCases)
    func ownCloudServerDuplicateKeepsOriginalAndChecksTheSeparateCopy(reply: OwnCloudDuplicateReply) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let original = Self.ownRoot + "Original.txt", target = Self.ownRoot + "New%20Copy.txt"
        let body = Data("Exact generated bytes.\n".utf8), newID = "00000052oc-copy"
        let row = Self.file(original, extra: "<d:getcontentlength>\(body.count)</d:getcontentlength><o:id>00000042oc-source</o:id><o:permissions>RDNVW</o:permissions>")
        let copy = row.replacingOccurrences(of: original, with: target)
            .replacingOccurrences(of: "<o:fileid>42", with: "<o:fileid>52")
            .replacingOccurrences(of: "00000042oc-source", with: newID)
        let root = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let source = ScriptedHTTP.Step("PROPFIND", original, Self.listing(row), next: .inspect)
        let absent = ScriptedHTTP.Step("PROPFIND", target, .init(status: 404), next: .inspect)
        let installed = ScriptedHTTP.Step("PROPFIND", target, Self.listing(copy), next: .inspect)
        func get(_ path: String) -> ScriptedHTTP.Step {
            .init("GET", path, .init(status: 200, body: body, etag: "\"opaque\""), next: .download)
        }
        var steps: [ScriptedHTTP.Step] = [
            .init("GET", "/nextcloud/ocs/v1.php/cloud/user?format=json", .init(status: 200,
                body: Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"generated+uid"}}}"#.utf8)), next: .profile),
            .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot) + row), next: .listing), root,
        ]
        if reply == .occupied { steps.append(installed) }
        else {
            steps += [absent, source, get(original), source, root, absent, source, get(original), source,
                .init("COPY", original, .init(status: reply == .copied ? 201 : 503, createdFileID: reply == .copied ? newID : nil),
                    next: .duplicateFile(target))]
            if reply == .copied { steps += [installed, installed, get(target), installed, source, root] }
            else { steps += [root, installed, installed, get(target), installed, root] }
        }
        let wire = ScriptedHTTP(steps)
        let session = WebDAVSession(http: wire, serverChanges: .previewCheckedChanges)
        let page = try await session.connectOwnCloud(to: WebDAVServer(address: Self.serverName), username: "generated@example.test",
            appPassword: "generated-app-password")
        let selected = try #require(page.items.first)
        let history = WebDAVFileCopyHistory.ownCloudServer(stateDirectory: area)
        let other = WebDAVFileCopyHistory(stateDirectory: area)
        #expect(page.canDuplicateFile(selected) && page.canReviewFileCopies && !page.canCreateEmptyTextFile && !page.canCreateFileCopy)
        await #expect(throws: WebDAVFailure.fileCopyUnavailable) {
            try await session.duplicateFile(selected, named: "New Copy.txt", in: page, history: other) { true }
        }
        await #expect(throws: WebDAVFailure.fileCopyUnavailable) {
            try await session.createEmptyTextFile(named: "Blank.txt", in: page, history: other) { true }
        }
        if reply == .occupied {
            await #expect(throws: WebDAVFailure.nameInUse) {
                try await session.duplicateFile(selected, named: "New Copy.txt", in: page, history: history) { true }
            }
        } else {
            #expect(try await session.duplicateFile(selected, named: "New Copy.txt", in: page, history: history) { true }
                == (reply == .copied ? .created : .needsReview))
        }
        let cold = WebDAVFileCopyHistory.ownCloudServer(stateDirectory: area)
        let activity = try await session.pendingFileCopies(in: page, history: cold)
        #expect(activity.map(\.displayName) == (reply == .lostResponse ? ["New Copy.txt"] : []))
        if let ambiguous = activity.first {
            #expect(try await session.checkFileCopy(ambiguous, in: page, history: cold) == .matchingBytes)
        }
        #expect(await wire.fileRequests == (reply == .occupied ? 0 : 1))
        #expect(await wire.remaining == 0)
    }

    enum RenameReply: String, CaseIterable, Sendable { case renamed, lateConflict, stopped, sourceReplaced }

    @MainActor @Test(arguments: [.nextcloud, .ownCloudServer] as [WebDAVProvider], RenameReply.allCases)
    func classicDAVRenameIsExclusiveAndKeepsUncertainActivity(provider: WebDAVProvider, reply: RenameReply) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let classic = provider == .ownCloudServer
        let history: WebDAVFileRenameHistory = classic ? .ownCloudServer(stateDirectory: area) : .init(stateDirectory: area)
        let alternate: WebDAVFileRenameHistory = classic ? .init(stateDirectory: area) : .ownCloudServer(stateDirectory: area)
        let original = Self.ownRoot + "Original.txt", renamed = Self.ownRoot + "Renamed%20%CE%A9.txt"
        let permissions = classic ? "RDNVW" : "GNRW"
        let properties = "<d:getcontentlength>131072000</d:getcontentlength><o:id>00000042oc-tested</o:id><o:permissions>\(permissions)</o:permissions>"
        let oldRow = Self.file(original, extra: properties), newRow = Self.file(renamed, extra: properties)
        let root = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let vacant = ScriptedHTTP.Step("PROPFIND", renamed, .init(status: 404), next: .inspect)
        let source = ScriptedHTTP.Step("PROPFIND", original, Self.listing(oldRow), next: .inspect)
        let noOriginal = ScriptedHTTP.Step("PROPFIND", original, .init(status: 404), next: .inspect)
        let target = ScriptedHTTP.Step("PROPFIND", renamed, Self.listing(newRow), next: .inspect)
        let replaced = ScriptedHTTP.Step("PROPFIND", original,
            Self.listing(oldRow.replacingOccurrences(of: "00000042oc-tested", with: "00000042oc-replaced")), next: .inspect)
        func connected(row: String) -> [ScriptedHTTP.Step] {
            guard classic else { return Self.connectedSteps(row: row) }
            let profile = Data(#"{"ocs":{"meta":{"status":"ok","statuscode":100},"data":{"id":"generated+uid"}}}"#.utf8)
            return [
                .init("GET", "/nextcloud/ocs/v1.php/cloud/user?format=json", .init(status: 200, body: profile), next: .profile),
                .init("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot) + row), next: .listing)
            ]
        }
        let server = try WebDAVServer(address: Self.serverName)
        func connect(_ session: WebDAVSession) async throws -> WebDAVFolderPage {
            if classic {
                return try await session.connectOwnCloud(to: server, username: "generated@example.test", appPassword: "generated-app-password")
            }
            return try await session.connect(to: server) { _ in true }
        }
        var steps = connected(row: oldRow) + [root, vacant, source, root, vacant, reply == .sourceReplaced ? replaced : source]
        if reply != .sourceReplaced {
            steps.append(.init("MOVE", original, .init(status: reply == .lateConflict ? 412 : 201, createdFileID: "00000042oc-tested"),
                next: .renameFile(renamed, hold: reply == .stopped)))
        }
        if reply == .renamed { steps += [noOriginal, target, root] }
        let wire = ScriptedHTTP(steps)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let page = try await connect(session)
        let row = try #require(page.items.first)
        #expect(page.canRenameFile(row) && page.canRenameNextcloudFile(row) == !classic)
        if classic { #expect(!page.canCreateFileCopy && !page.canDuplicateNextcloudFile(row)) }
        await #expect(throws: WebDAVFailure.renameUnavailable) {
            try await session.renameFile(row, to: "Alternate.txt", in: page, history: alternate) { true }
        }
        await #expect(throws: FileOperationFailure.invalidRequest) {
            try await session.renameFile(row, to: "ORIGINAL.txt", in: page, history: history) { true }
        }
        let task = Task { try await session.renameFile(row, to: "Renamed Ω.txt", in: page, history: history) { true } }
        if reply == .stopped {
            let deadline = ContinuousClock.now + .seconds(2)
            while await wire.renameRequests == 0, .now < deadline { try await Task.sleep(for: .milliseconds(5)) }
            task.cancel()
        }
        if reply == .sourceReplaced {
            await #expect(throws: WebDAVFailure.changed) { try await task.value }
            #expect(await wire.renameRequests == 0)
        } else {
            #expect(try await task.value == (reply == .renamed ? .renamed : .needsReview))
            #expect(await wire.renameRequests == 1)
        }
        #expect(await wire.remaining == 0)
        if reply == .renamed || reply == .sourceReplaced {
            #expect(try await session.pendingFileRenames(in: page, history: history).isEmpty)
            return
        }
        await session.disconnect()
        let moved = reply == .stopped
        let coldWire = ScriptedHTTP(connected(row: moved ? newRow : oldRow)
            + [root, moved ? noOriginal : source, moved ? target : vacant, root])
        let cold = WebDAVSession(http: coldWire, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let reopened = try await connect(cold)
        let records = try await cold.pendingFileRenames(in: reopened, history: history)
        let record = try #require(records.first)
        #expect(records.count == 1 && record.displayName == "Original.txt → Renamed Ω.txt")
        await #expect(throws: WebDAVFailure.changed) {
            try await cold.checkFileRename(record, in: reopened, history: alternate)
        }
        #expect(try await cold.checkFileRename(record, in: reopened, history: history) == (moved ? .newNameVisible : .originalVisible))
        try await cold.clearFileRename(record, in: reopened, history: history)
        #expect(try await cold.pendingFileRenames(in: reopened, history: history).isEmpty)
        #expect(await coldWire.remaining == 0)
        #expect(await coldWire.renameRequests == 0)
    }

    @MainActor @Test(arguments: [false, true], [false, true])
    func tagSearchChecksTagNamespaceAndOpensOnlyTheListedIdentity(replaced: Bool, separateTab: Bool) async throws {
        let folderPath = Self.ownRoot + "Folder/", selectedPath = folderPath + "WithTag.txt"
        var wire = Self.tagCatalogSteps()
        let tag = #"<n:system-tags xmlns:n="http://nextcloud.org/ns" xmlns:opt="http://owncloud.org/ns"><n:system-tag opt:id="7">Generated Tag &amp; More</n:system-tag></n:system-tags>"#
        let incorrectID = tag.replacingOccurrences(of: "opt:id=\"7\"", with: "opt:id=\"9\"")
        let wrongNamespace = tag.replacingOccurrences(of: "xmlns:opt=\"http://owncloud.org/ns\"", with: "xmlns:opt=\"urn:other\"")
        let facts = "<o:id>00000042oc-tested</o:id><o:permissions>GNR</o:permissions><d:getcontentlength>5</d:getcontentlength>"
        let expected = Self.file(selectedPath, extra: facts)
        let taggedRows = Self.file(selectedPath, extra: facts + tag)
            + Self.file(folderPath + "WrongID.txt", extra: facts + incorrectID)
            + Self.file(folderPath + "WrongNamespace.txt", extra: facts + wrongNamespace)
        let root = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let catalog = Self.tagCatalogStep(name: "Generated Tag &amp; More")
        let replacement = expected.replacingOccurrences(of: "42", with: "43")
        wire += [root, catalog, .init("REPORT", Self.ownRoot, Self.listing(taggedRows), next: .tagReport), root, root,
                 .init("PROPFIND", folderPath, Self.listing(Self.folder(folderPath, id: "52") + (replaced ? replacement : expected)), next: .listing), root]
        let fixture = ScriptedHTTP(wire)
        let session = WebDAVSession(http: fixture, pollInterval: .zero, serverChanges: .previewCheckedChanges)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        #expect(page.canBrowseTags)
        let tags = try await session.assignedTags(in: page)
        #expect(tags.tags.map(\.name) == ["Generated Tag & More"] && !tags.isIncomplete)
        let tagSelection = try #require(tags.tags.first)
        let report = try await session.showTaggedFiles(tagSelection.id, from: tags, in: page)
        #expect(report.items.map(\.name) == ["WithTag.txt"] && report.isIncomplete && report.folder.isTagSearch && !report.allowsFileCopies)
        let selected = try #require(report.items.first)
        #expect(!selected.canReadText && !selected.canOpenInNextcloud && !report.canBrowseTags)
        await #expect(throws: WebDAVFailure.changed) { try await session.readText(selected, in: report) }
        if separateTab && replaced {
            await #expect(throws: WebDAVFailure.changed) { try await session.openFolderInNewTab(selected, in: report) }
        } else if separateTab {
            let opened = try await session.openFolderInNewTab(selected, in: report)
            #expect(opened.page.folder.name == "Folder" && opened.selectedID == opened.page.items.first?.id)
            #expect(report.permitsFolderTab(opened.page, for: selected, selecting: opened.selectedID))
            #expect(!report.permitsFolderTab(opened.page, for: selected, selecting: nil))
            await opened.session.disconnect()
        } else if replaced {
            await #expect(throws: WebDAVFailure.changed) { try await session.openTaggedLocation(for: selected, in: report) }
        } else {
            let result = try await session.openTaggedLocation(for: selected, in: report)
            #expect(result.page.folder.isFiles && result.page.folder.name == "Folder")
            #expect(result.file == result.page.items.first?.id && result.page.items.first?.canReadText == true)
        }
        #expect(await fixture.remaining == 0)
    }

    @MainActor @Test func tagSearchRefusesRenamedTagBeforeReport() async throws {
        let root = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let fixture = ScriptedHTTP(Self.tagCatalogSteps() + [root, Self.tagCatalogStep(name: "Renamed Tag")])
        let session = WebDAVSession(http: fixture, pollInterval: .zero, serverChanges: .readOnly)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let catalog = try await session.assignedTags(in: page)
        let selected = try #require(catalog.tags.first)
        await #expect(throws: WebDAVFailure.changed) { try await session.showTaggedFiles(selected.id, from: catalog, in: page) }
        #expect(await fixture.remaining == 0)
    }

    enum NextcloudPaneCopy: CaseIterable, Sendable { case verified, changed, sameFolder, occupied }

    @MainActor @Test(arguments: NextcloudPaneCopy.allCases)
    func nextcloudPaneCopyChecksBothFoldersAndKeepsTheOriginal(_ mode: NextcloudPaneCopy) async throws {
        let bytes = Data("Generated sibling folder copy.\n".utf8)
        let parent = Self.ownRoot + "Incoming/"
        let original = Self.ownRoot + "Source.txt", target = parent + "New.txt"
        let sourceRow = Self.file(original, extra: "<o:id>00000042oc-tested</o:id><o:permissions>RG</o:permissions>"
            + "<d:getcontentlength>\(bytes.count)</d:getcontentlength>")
        let targetRow = sourceRow.replacingOccurrences(of: original, with: target)
            .replacingOccurrences(of: "42", with: "43")
        let incoming = Self.folder(parent, id: "52")
        let rootRow = Self.folder(Self.ownRoot)
        func inspect(_ path: String, _ row: String) -> ScriptedHTTP.Step {
            .init("PROPFIND", path, Self.listing(row), next: .inspect)
        }
        func read(_ path: String) -> ScriptedHTTP.Step {
            .init("GET", path, .init(status: 200, body: bytes, etag: #""opaque""#), next: .download)
        }
        let root = inspect(Self.ownRoot, rootRow), child = inspect(parent, incoming)
        let selected = inspect(original, sourceRow), result = inspect(target, targetRow)
        let vacant = ScriptedHTTP.Step("PROPFIND", target, .init(status: 404), next: .inspect)
        let profile = ScriptedHTTP.Step("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile)
        func connect(_ children: String) -> [ScriptedHTTP.Step] {
            [profile, .init("PROPFIND", Self.ownRoot, Self.listing(rootRow + children), next: .listing)]
        }
        var sourceSteps = connect(sourceRow)
        var targetSteps = connect(incoming)
        if mode != .sameFolder {
            targetSteps += [.init("PROPFIND", parent, Self.listing(incoming), next: .listing), root, child,
                            mode == .occupied ? result : vacant]
        }
        if mode == .verified || mode == .changed {
            let last = mode == .verified ? selected : inspect(original, sourceRow.replacingOccurrences(of: "opaque", with: "later"))
            sourceSteps += [root, selected, read(original), selected, root, root, last]
            targetSteps += [root, child, vacant]
            if mode == .verified {
                targetSteps += [child, .init("PUT", target, .init(status: 201, createdFileID: "00000043oc-tested"),
                    next: .createFile(bytes, hold: false)), result, result, read(target), result, root, child]
            }
        }
        let sourceWire = ScriptedHTTP(sourceSteps), targetWire = ScriptedHTTP(targetSteps)
        let source = WebDAVSession(http: sourceWire, serverChanges: .readOnly)
        let receiver = WebDAVSession(http: targetWire, serverChanges: .previewCheckedChanges)
        let server = try WebDAVServer(address: Self.serverName)
        let start = try await source.connectNextcloud(to: server,
            username: "generated@example.test", appPassword: "generated-app-password")
        let other = try await receiver.connectNextcloud(to: server,
            username: "generated@example.test", appPassword: "generated-app-password")
        let item = try #require(start.items.first), folder = try #require(other.items.first)
        #expect(!start.canCopyToNextcloudFolder(item, destination: other))
        if mode == .sameFolder {
            await #expect(throws: WebDAVFailure.fileCopyUnavailable) {
                try await source.nextcloudCopySource(item, in: start, to: other)
            }
        } else {
            let destination = try await receiver.openFolder(folder, from: other)
            #expect(start.canCopyToNextcloudFolder(item, destination: destination))
            let token = try await source.nextcloudCopySource(item, in: start, to: destination)
            let area = try LocalStorageTestFixtures.directory()
            defer { try? FileManager.default.removeItem(at: area) }
            let history = WebDAVFileCopyHistory(stateDirectory: area)
            if mode == .verified {
                #expect(try await receiver.copyFromNextcloud(token, named: "New.txt", in: destination, history: history) { true } == .created)
            } else {
                let refusal = mode == .occupied ? WebDAVFailure.nameInUse : WebDAVFailure.changed
                await #expect(throws: refusal) {
                    try await receiver.copyFromNextcloud(token, named: "New.txt", in: destination, history: history) { true }
                }
            }
            #expect(try await receiver.pendingFileCopies(in: destination, history: history).isEmpty)
        }
        #expect(await sourceWire.remaining == 0)
        #expect(await sourceWire.fileRequests == 0)
        #expect(await targetWire.remaining == 0)
        #expect(await targetWire.fileRequests == (mode == .verified ? 1 : 0))
    }

    enum FolderPaneCopyCase: CaseIterable, Sendable {
        case verified, stopped, occupied, tooDeep, changedBeforeCreate, aliasedRoot, childReplaced, lostSecondReply
    }

    @MainActor @Test(arguments: FolderPaneCopyCase.allCases)
    func copiesACheckedFlatNextcloudFolderToAnIndependentPane(_ mode: FolderPaneCopyCase) async throws {
        let state = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: state) }
        let folders = WebDAVFolderHistory(stateDirectory: state), copies = WebDAVFileCopyHistory(stateDirectory: state)
        let sourceFolder = Self.ownRoot + "Source/", targetFolder = Self.ownRoot + "Incoming/"
        let newSlot = targetFolder + "Folder%20Copy", newFolder = newSlot + "/"
        let before = Data("Generated file for the copied folder.\n".utf8)
        func prop(_ path: String, _ body: String) -> ScriptedHTTP.Step {
            .init("PROPFIND", path, Self.listing(body), next: .inspect)
        }
        func list(_ path: String, _ body: String) -> ScriptedHTTP.Step {
            .init("PROPFIND", path, Self.listing(body), next: .listing)
        }
        func vacant(_ route: String) -> ScriptedHTTP.Step {
            .init("PROPFIND", route, .init(status: 404), next: .inspect)
        }
        func file(_ route: String, id: String) -> String {
            Self.file(route, extra: "<o:id>000000\(id)oc-tested</o:id><o:permissions>RG</o:permissions>"
                + "<d:getcontentlength>\(before.count)</d:getcontentlength>")
                .replacingOccurrences(of: "<o:fileid>42</o:fileid>", with: "<o:fileid>\(id)</o:fileid>")
        }
        func fetch(_ path: String, row: String) -> [ScriptedHTTP.Step] {
            let metadata = prop(path, row)
            return [metadata, .init("GET", path, .init(status: 200, body: before, etag: #""opaque""#), next: .download), metadata]
        }
        let rootRow = Self.folder(Self.ownRoot)
        let source = Self.folder(sourceFolder, id: "40"), target = Self.folder(targetFolder, id: "50"), new = Self.folder(newFolder, id: "60")
        let root = prop(Self.ownRoot, rootRow), inbox = prop(targetFolder, target), created = prop(newFolder, new)
        let entryNames = mode == .lostSecondReply ? ["A.txt", "B.txt"] : ["A.txt"]
        let sourceFiles = entryNames.enumerated().map { file(sourceFolder + $0.element, id: String(41 + $0.offset)) }
        let sourceRows = sourceFiles.joined()
        let folderListing = list(sourceFolder, source + sourceRows)
        let scope = [root, folderListing]
        let profile = ScriptedHTTP.Step("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile)
        var sourceSteps: [ScriptedHTTP.Step] = [profile, list(Self.ownRoot, rootRow + source)]
        var targetSteps: [ScriptedHTTP.Step] = [profile, list(Self.ownRoot, rootRow + target), list(targetFolder, target)]
        if mode == .tooDeep {
            let nested = sourceFolder + "Nested/", child = Self.folder(nested, id: "41")
            sourceSteps += [root, list(sourceFolder, source + child),
                list(nested, child + Self.folder(nested + "Too%20Deep/", id: "42"))]
        } else {
            sourceSteps += scope
            targetSteps += [inbox, mode == .occupied ? prop(newSlot, new) : vacant(newSlot)]
        }
        if [.verified, .changedBeforeCreate, .aliasedRoot, .childReplaced, .lostSecondReply].contains(mode) {
            sourceSteps += scope
            for (name, row) in zip(entryNames, sourceFiles) { sourceSteps += fetch(sourceFolder + name, row: row) }
            sourceSteps += scope
            targetSteps += [root, inbox, vacant(newSlot), root, inbox]
            if mode == .changedBeforeCreate {
                sourceSteps += [root, list(sourceFolder, source + sourceRows.replacingOccurrences(of: "opaque", with: "changed"))]
            } else if mode == .aliasedRoot {
                sourceSteps += scope
                targetSteps += [inbox, .init("MKCOL", newSlot, .init(status: 201, createdFileID: "00000040oc-tested"), next: .createFolder),
                    list(newFolder, Self.folder(newFolder, id: "40"))]
            } else {
                sourceSteps += scope
                targetSteps += [inbox, .init("MKCOL", newSlot, .init(status: 201, createdFileID: "00000060oc-tested"), next: .createFolder),
                    list(newFolder, new), root, inbox]
                if mode == .childReplaced {
                    targetSteps += [root, inbox, prop(newFolder, Self.folder(newFolder, id: "90"))]
                } else {
                    for (index, name) in entryNames.enumerated() {
                        let path = newFolder + name, id = String(61 + index)
                        let result = file(path, id: id)
                        sourceSteps += scope
                        targetSteps += [root, inbox, created, vacant(path), inbox, root, inbox, created, vacant(path), inbox, created]
                        let status = index == 1 ? 503 : 201
                        targetSteps.append(.init("PUT", path, .init(status: status, createdFileID: status == 201 ? "000000\(id)oc-tested" : nil),
                            next: .createFile(before, hold: false)))
                        if status == 201 { targetSteps += [prop(path, result)] + fetch(path, row: result) + [root, inbox, created] }
                    }
                }
            }
        }
        let sourceWire = ScriptedHTTP(sourceSteps), targetWire = ScriptedHTTP(targetSteps)
        let sender = WebDAVSession(http: sourceWire, serverChanges: .readOnly)
        let receiver = WebDAVSession(http: targetWire, serverChanges: .previewCheckedChanges)
        let server = try WebDAVServer(address: Self.serverName)
        let start = try await sender.connectNextcloud(to: server, username: "generated@example.test", appPassword: "generated-app-password")
        let other = try await receiver.connectNextcloud(to: server, username: "generated@example.test", appPassword: "generated-app-password")
        let item = try #require(start.items.first)
        let destination = try await receiver.openFolder(#require(other.items.first), from: other)
        #expect(!start.canCopyFolderToNextcloudFolder(item, destination: start))
        #expect(start.canCopyFolderToNextcloudFolder(item, destination: destination))
        if mode == .tooDeep {
            await #expect(throws: WebDAVFailure.folderPaneCopyUnavailable) {
                _ = try await sender.nextcloudFolderCopySource(item, in: start, to: destination)
            }
        } else {
            let selection = try await sender.nextcloudFolderCopySource(item, in: start, to: destination)
            #expect(selection.name == "Source" && selection.fileCount == entryNames.count)
            let copy = {
                try await receiver.copyFolderFromNextcloud(selection, named: "Folder Copy", in: destination,
                    folders: folders, copies: copies, confirming: { mode != .stopped }, reporting: { _, _ in })
            }
            if [.occupied, .stopped, .changedBeforeCreate].contains(mode) {
                await #expect(throws: mode == .occupied ? WebDAVFailure.nameInUse : .changed) { try await copy() }
            } else if mode == .aliasedRoot {
                let report = try await copy()
                #expect(report.folder == .needsReview && report.contents == nil)
            } else {
                let report = try await copy()
                #expect(report.folder == .created)
                let files = try #require(report.contents)
                #expect(files.verified == (mode == .childReplaced ? 0 : 1))
                switch (mode, files.stop) {
                case (.verified, nil), (.childReplaced, .refused), (.lostSecondReply, .unconfirmed(name: "B.txt")): break
                default: Issue.record("Unexpected folder copy settlement")
                }
            }
            let activity = try await receiver.pendingFileCopies(in: destination, history: copies)
            #expect(activity.map(\.displayName) == (mode == .lostSecondReply ? ["Incoming / Folder Copy / B.txt"] : []))
            #expect(try await receiver.pendingFolderReviews(in: destination, history: folders).count == (mode == .aliasedRoot ? 1 : 0))
        }
        let sourceCounts = await (sourceWire.remaining, sourceWire.fileRequests, sourceWire.folderRequests)
        #expect(sourceCounts == (0, 0, 0))
        #expect(await targetWire.remaining == 0)
        #expect(await targetWire.folderRequests == ([.verified, .aliasedRoot, .childReplaced, .lostSecondReply].contains(mode) ? 1 : 0))
        #expect(await targetWire.fileRequests == (mode == .lostSecondReply ? 2 : mode == .verified ? 1 : 0))
    }

    enum PaneMoveCase: CaseIterable, Sendable { case verified, stopped, occupied, laterShare, lostReply, sameFolder }

    @MainActor @Test(arguments: PaneMoveCase.allCases, [WebDAVProvider.nextcloud, .ownCloudServer])
    func movesAnOwnedClassicFileBetweenCheckedPanesOnce(_ mode: PaneMoveCase, provider: WebDAVProvider) async throws {
        let area = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: area) }
        let classic = provider == .ownCloudServer
        let history: WebDAVFileRenameHistory = classic ? .ownCloudServer(stateDirectory: area) : .init(stateDirectory: area)
        let incoming = Self.ownRoot + "Inbox/", source = Self.ownRoot + "Checked.txt", target = incoming + "Checked.txt"
        let permissions = classic ? "RNVD" : "RGNVD"
        let original = Self.file(source, extra: "<o:id>00000042oc-tested</o:id><o:permissions>\(permissions)</o:permissions><d:getcontentlength>100663296</d:getcontentlength>")
        let moved = original.replacingOccurrences(of: source, with: target)
        let root = Self.folder(Self.ownRoot), receiver = Self.folder(incoming, id: "52")
        func prop(_ path: String, row: String, owned: Bool = false, shared: Bool = false) -> ScriptedHTTP.Step {
            let roles = shared ? "<o:share-type>3</o:share-type>" : ""
            let mount = classic ? "" : "<nc:mount-type/>"
            let properties = "<o:owner-id>generated+uid</o:owner-id><o:share-types>\(roles)</o:share-types>\(mount)"
            let payload = owned ? row.replacingOccurrences(of: "</d:prop>", with: properties + "</d:prop>") : row
            return .init("PROPFIND", path, Self.listing(payload), next: .inspect)
        }
        func missing(_ path: String) -> ScriptedHTTP.Step { .init("PROPFIND", path, .init(status: 404), next: .inspect) }
        let parents = [prop(Self.ownRoot, row: root, owned: true), prop(incoming, row: receiver, owned: true)]
        let vacancy = missing(target), sourceWitness = prop(source, row: original, owned: true)
        let targetWitness = prop(target, row: moved, owned: true)
        let profile = ScriptedHTTP.Step("GET", Self.profilePath, .init(status: 200, body: Self.profileBody), next: .profile)
        func connect(_ rows: String) -> [ScriptedHTTP.Step] {
            [profile, .init("PROPFIND", Self.ownRoot, Self.listing(root + rows), next: .listing)]
        }
        var sourceSteps = connect(original)
        var targetSteps = connect(receiver)
        if mode != .sameFolder { targetSteps += [.init("PROPFIND", incoming, Self.listing(receiver), next: .listing)] }
        switch mode {
        case .verified, .lostReply:
            let result = mode == .verified ? WebDAVHTTPResponse(status: 201, createdFileID: "00000042oc-tested") : .init(status: 503)
            sourceSteps += parents + parents + [vacancy, sourceWitness] + parents + [vacancy, sourceWitness]
            sourceSteps += [.init("MOVE", source, result, next: .renameFile(target, hold: false))]
            if mode == .verified { sourceSteps += [missing(source), targetWitness] + parents }
            else { targetSteps += parents + [missing(source), targetWitness] + parents }
        case .occupied:
            sourceSteps += parents + parents + [prop(target, row: moved)]
        case .laterShare:
            sourceSteps += parents + parents + [vacancy, sourceWitness, parents[0], prop(incoming, row: receiver, owned: true, shared: true)]
        case .sameFolder, .stopped: break
        }
        let originWire = ScriptedHTTP(sourceSteps), receivingWire = ScriptedHTTP(targetSteps)
        let origin = WebDAVSession(http: originWire, serverChanges: .previewCheckedChanges)
        let receiving = WebDAVSession(http: receivingWire, serverChanges: .previewCheckedChanges)
        let server = try WebDAVServer(address: Self.serverName)
        func connect(_ session: WebDAVSession) async throws -> WebDAVFolderPage {
            if classic {
                return try await session.connectOwnCloud(to: server, username: "generated@example.test", appPassword: "generated-app-password")
            }
            return try await session.connectNextcloud(to: server, username: "generated@example.test", appPassword: "generated-app-password")
        }
        let start = try await connect(origin)
        let rootPage = try await connect(receiving)
        let destination = if mode == .sameFolder { rootPage }
            else { try await receiving.openFolder(try #require(rootPage.items.first), from: rootPage) }
        let item = try #require(start.items.first)
        #expect(start.canMoveFile(item, to: destination) == (mode != .sameFolder))
        let submit = { try await origin.moveFile(item, in: start, to: destination, history: history) { mode != .stopped } }
        if mode == .verified || mode == .lostReply {
            #expect(try await submit() == (mode == .verified ? .renamed : .needsReview))
            let reopened: WebDAVFileRenameHistory = classic ? .ownCloudServer(stateDirectory: area) : .init(stateDirectory: area)
            let records = try await receiving.pendingFileRenames(in: destination, history: reopened)
            if mode == .lostReply {
                let record = try #require(records.first)
                #expect(records.count == 1 && record.isMove && record.displayName == "Checked.txt → Inbox / Checked.txt")
                #expect(try await receiving.checkFileRename(record, in: destination, history: reopened) == .newNameVisible)
                try await receiving.clearFileRename(record, in: destination, history: reopened)
            } else { #expect(records.isEmpty) }
        } else {
            let refusal: WebDAVFailure = mode == .sameFolder ? .renameUnavailable : mode == .occupied ? .nameInUse : .changed
            await #expect(throws: refusal) { _ = try await submit() }
        }
        #expect(try await origin.pendingFileRenames(in: start, history: history).isEmpty)
        #expect(await originWire.renameRequests == ([.verified, .lostReply].contains(mode) ? 1 : 0))
        #expect(await originWire.remaining == 0)
        #expect(await receivingWire.remaining == 0)
        #expect(await receivingWire.renameRequests == 0)
    }

    #if DEBUG
    enum AmazonCopy: CaseIterable, Sendable { case verified, shared, changedAtSubmission, occupied, lostResponse }

    @MainActor @Test(arguments: AmazonCopy.allCases)
    func nextcloudCopyToAmazonS3RequiresTheSameUnsharedVersion(_ mode: AmazonCopy) async throws {
        let bytes = Data("Generated checked provider copy.\n".utf8)
        let path = Self.ownRoot + "Checked.txt"
        let permissions = mode == .shared ? "RGS" : "RG"
        let file = Self.file(path, extra: "<o:id>00000042oc-tested</o:id><o:permissions>\(permissions)</o:permissions>"
            + "<d:getcontentlength>\(bytes.count)</d:getcontentlength>")
        let parent = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let selected = ScriptedHTTP.Step("PROPFIND", path, Self.listing(file), next: .inspect)
        let stale = ScriptedHTTP.Step("PROPFIND", path,
            Self.listing(file.replacingOccurrences(of: "opaque", with: "different")), next: .inspect)
        var steps = Self.connectedSteps(row: file)
        if mode != .shared && mode != .occupied {
            steps += [parent, selected, .init("GET", path, .init(status: 200, body: bytes, etag: #""opaque""#), next: .download),
                      selected, parent, parent, mode == .changedAtSubmission ? stale : selected]
        }
        let wire = ScriptedHTTP(steps)
        let sourceSession = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: .readOnly)
        let initial = try await sourceSession.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let item = try #require(initial.items.first)
        #expect(initial.canCopyToAmazonS3(item) == (mode != .shared))
        if mode == .shared {
            await #expect(throws: WebDAVFailure.unsupportedFile) {
                try await sourceSession.amazonS3CopySource(item, in: initial)
            }
            #expect(await wire.remaining == 0)
            return
        }
        let source = try await sourceSession.amazonS3CopySource(item, in: initial)
        let aws = S3BucketTests.UploadFixture(mode: mode == .occupied ? .preExisting : mode == .lostResponse ? .lostResponse : .created,
                                               uploadBytes: bytes)
        let location = try S3BucketTarget(endpoint: "", bucket: "generated-bucket", prefix: "Chosen+Folder",
            region: "us-east-1", expectedBucketOwner: "000000000001", service: .amazon)
        let key = try S3AccessKey(id: "generated-key", secret: "generated-secret", sessionToken: "")
        let receiver = S3BucketSession(generatedRequest: { try await aws.send($0, maximum: $1) })
        let destination = try await receiver.connect(to: location, using: key)
        let root = try LocalStorageTestFixtures.directory()
        defer { try? FileManager.default.removeItem(at: root) }
        let history = S3UploadHistory(stateDirectory: root)
        let name = S3BucketTests.objectName
        switch mode {
        case .occupied:
            await #expect(throws: S3Failure.nameInUse) {
                try await receiver.copyFromNextcloud(source, named: name, in: destination, history: history) { true }
            }
            #expect(await aws.puts == 0)
        case .changedAtSubmission:
            await #expect(throws: WebDAVFailure.changed) {
                try await receiver.copyFromNextcloud(source, named: name, in: destination, history: history) { true }
            }
            let remaining = try await receiver.pendingUploads(in: destination, history: history)
            #expect(await aws.puts == 0)
            #expect(remaining.isEmpty)
        case .verified, .lostResponse:
            let outcome = try await receiver.copyFromNextcloud(source, named: name, in: destination, history: history) { true }
            if mode == .lostResponse {
                #expect(outcome == .needsReview)
                await receiver.disconnect()
                let cold = S3BucketSession(generatedRequest: { try await aws.send($0, maximum: $1) })
                let reopened = try await cold.connect(to: location, using: key)
                let record = try #require(try await cold.pendingUploads(in: reopened, history: history).first)
                #expect(try await cold.checkUpload(record, in: reopened, history: history) == .matchingObject)
            } else { #expect(outcome == .created) }
            #expect(await aws.puts == 1)
        case .shared: break
        }
        #expect(await wire.remaining == 0)
    }
    #endif

    enum EditTag: CaseIterable, Sendable { case apply, remove, changedDefinition, refused, lostReply, readOnly }

    @Test(arguments: EditTag.allCases)
    func selectedNextcloudTagChangesRequireTheReviewedFileAndOneExactRelation(_ mode: EditTag) async throws {
        let path = Self.ownRoot + "Checked.txt"
        let file = Self.file(path, extra: "<d:getcontentlength>4</d:getcontentlength><o:id>00000042oc-tested</o:id><o:permissions>RGW</o:permissions>")
        let parent = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        let selected = ScriptedHTTP.Step("PROPFIND", path, Self.listing(file), next: .inspect)
        let catalog = Self.searchPath + "systemtags/", relation = Self.searchPath + "systemtags-relations/files/42/"
        let collection = "<d:resourcetype><d:collection/></d:resourcetype>"
        func tag(_ route: String, id: Int, allowed: Bool = true) -> String {
            Self.response(route + String(id), properties: "<d:resourcetype/><o:id>\(id)</o:id><o:display-name>Project \(id)</o:display-name>"
                + "<o:user-visible>true</o:user-visible><o:user-assignable>\(allowed)</o:user-assignable><o:can-assign>true</o:can-assign>")
        }
        func membership(_ assigned: Bool) -> ScriptedHTTP.Step {
            .init("PROPFIND", relation, Self.listing(Self.response(relation, properties: collection) + (assigned ? tag(relation, id: 7) : "")),
                next: .tagState(depth: "1"))
        }
        let definition = ScriptedHTTP.Step("PROPFIND", catalog + "7", Self.listing(tag(catalog, id: 7, allowed: mode != .changedDefinition)),
            next: .tagState(depth: "0"))
        let list = ScriptedHTTP.Step("PROPFIND", catalog, Self.listing(Self.response(catalog, properties: collection)
            + tag(catalog, id: 7) + tag(catalog, id: 11, allowed: false)), next: .tagState(depth: "1"))
        let alreadyAssigned = mode == .remove
        let reply = switch mode { case .lostReply: 503; case .refused: 412; default: alreadyAssigned ? 204 : 201 }
        var steps = Self.connectedSteps(row: file)
        if mode != .readOnly {
            steps += [parent, selected, list, membership(alreadyAssigned), parent, selected, parent, selected, definition]
            if mode != .changedDefinition {
                steps += [membership(alreadyAssigned), parent, selected,
                    .init(alreadyAssigned ? "DELETE" : "PUT", relation + "7", .init(status: reply), next: .changeTag(removing: alreadyAssigned))]
            }
            if mode == .apply || mode == .remove { steps += [membership(!alreadyAssigned), parent, selected] }
        }
        let wire = ScriptedHTTP(steps)
        let session = WebDAVSession(http: wire, pollInterval: .zero, serverChanges: mode == .readOnly ? .readOnly : .previewCheckedChanges)
        let page = try await session.connect(to: WebDAVServer(address: Self.serverName)) { _ in true }
        let row = try #require(page.items.first)
        #expect(page.canEditTags(for: row) == (mode != .readOnly))
        if mode == .readOnly {
            await #expect(throws: WebDAVFailure.tagsUnavailable) { try await session.inspectEditableTags(for: row, in: page) }
        } else {
            let review = try await session.inspectEditableTags(for: row, in: page)
            let choice = try #require(review.tags.first)
            #expect(review.fileName == "Checked.txt" && review.tags.map(\.name) == ["Project 7"] && choice.isAssigned == alreadyAssigned)
            if mode == .changedDefinition {
                await #expect(throws: WebDAVFailure.changed) { try await session.changeTag(choice.id, from: review, in: page) { true } }
            } else {
                let outcome = try await session.changeTag(choice.id, from: review, in: page) { true }
                #expect(outcome == (mode == .refused ? .changed : mode == .lostReply ? .needsRefresh : .updated))
            }
            await #expect(throws: WebDAVFailure.changed) { try await session.changeTag(choice.id, from: review, in: page) { true } }
        }
        #expect(await wire.remaining == 0)
    }

    private static func tagCatalogSteps() -> [ScriptedHTTP.Step] {
        let root = ScriptedHTTP.Step("PROPFIND", Self.ownRoot, Self.listing(Self.folder(Self.ownRoot)), next: .inspect)
        return Self.connectedSteps(row: "") + [root, Self.tagCatalogStep(name: "Generated Tag &amp; More"), root]
    }

    private static func tagCatalogStep(name: String) -> ScriptedHTTP.Step {
        let root = Self.searchPath + "systemtags-assigned/"
        let collection = "<d:resourcetype><d:collection/></d:resourcetype>"
        let body = Self.response(root, properties: collection)
            + Self.response(Self.searchPath + "systemtags/7/", properties: collection
                + "<o:id>7</o:id><o:display-name>\(name)</o:display-name><o:user-visible>true</o:user-visible>")
        return .init("PROPFIND", root, Self.listing(body), next: .tagCatalog)
    }

    private static func connectedSteps(row: String) -> [ScriptedHTTP.Step] {
        [
            .init("POST", approvalPath, .init(status: 200, body: approval())),
            .init("POST", pollPath, .init(status: 200, body: credentials), next: .poll),
            .init("GET", profilePath, .init(status: 200, body: profileBody), next: .profile),
            .init("PROPFIND", ownRoot, listing(folder(ownRoot) + row), next: .listing),
        ]
    }

    private static func beforeFolderCreate(_ child: String) -> [ScriptedHTTP.Step] {
        let parent = listing(folder(ownRoot))
        return [
            .init("PROPFIND", ownRoot, parent, next: .inspect),
            .init("PROPFIND", child, .init(status: 404), next: .inspect),
            .init("PROPFIND", ownRoot, parent, next: .inspect),
        ]
    }

    private static func approval(poll: String = Self.serverName + "/index.php/login/v2/poll") -> Data {
        Data("""
            {"poll":{"token":"generated+poll&code","endpoint":"\(poll)"},
            "login":"\(Self.serverName)/index.php/login/v2/flow/generated"}
            """.utf8)
    }

    private static func folder(_ href: String, id: String = "10") -> String {
        let formatted = String(repeating: "0", count: max(0, 8 - id.count)) + id + "oc-tested"
        return response(href, properties: "<d:resourcetype><d:collection/></d:resourcetype>"
            + "<o:permissions>RCK</o:permissions><o:fileid>\(id)</o:fileid><o:id>\(formatted)</o:id>")
    }

    private static func file(_ href: String, extra: String = "", unavailable: String = "") -> String {
        response(href, properties: "<d:resourcetype/><d:getetag>\"opaque\"</d:getetag><o:fileid>42</o:fileid>" + extra,
                 unavailable: unavailable)
    }

    private static func response(_ href: String, properties: String, unavailable: String = "") -> String {
        let missing = unavailable.isEmpty ? "" : """
            <d:propstat><d:prop>\(unavailable)</d:prop><d:status>HTTP/1.1 404 Not Found</d:status></d:propstat>
            """
        return """
            <d:response><d:href>\(href)</d:href><d:propstat><d:prop>\(properties)</d:prop>
            <d:status>HTTP/1.1 200 OK</d:status></d:propstat>\(missing)</d:response>
            """
    }

    private static func listing(_ contents: String) -> WebDAVHTTPResponse {
        .init(status: 207, body: Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <d:multistatus xmlns:d="DAV:" xmlns:o="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns"
              xmlns:ocs="http://open-collaboration-services.org/ns">\(contents)</d:multistatus>
            """.utf8))
    }

    private static func firstListing(_ reply: WebDAVHTTPResponse) async throws -> WebDAVListing {
        let server = try WebDAVServer(address: serverName)
        let client = try WebDAVCredential(login: "generated@example.test", secret: "generated-app-password")
        let wire = ScriptedHTTP([.init("PROPFIND", ownRoot, reply, next: .listing)])
        return try await WebDAVClient(server: server, credential: client, userID: "generated%2Buid", http: wire).list([])
    }

    private actor ScriptedHTTP: WebDAVHTTP {
        struct Step: Sendable {
            enum Check: Equatable, Sendable {
                case anonymous, poll, profile, listing, inspect, sharing, ownedShares, download, createFolder, heldFolderCreation, quota, favorites
                case favoriteChange, heldFavoriteChange
                case versionListing, versionInspect, classicVersionListing, rawVersionRead, trashListing, classicTrashListing
                case versionLabel(String)
                case search(scope: String, literal: String), recentFiles(scope: String)
                case incomingShares(selected: Bool)
                case createFile(Data, hold: Bool)
                case duplicateFile(String)
                case renameFile(String, hold: Bool)
                case restoreTrash(String, tag: String)
                case tagCatalog, tagReport
                case tagState(depth: String), changeTag(removing: Bool)
            }
            let method: String
            let route: String
            let response: WebDAVHTTPResponse
            let check: Check
            init(_ method: String, _ route: String, _ response: WebDAVHTTPResponse, next: Check = .anonymous) {
                self.method = method
                self.route = route
                self.response = response
                self.check = next
            }
        }

        var script: [Step]
        private(set) var folderRequests = 0
        private(set) var favoriteRequests = 0
        private(set) var fileRequests = 0
        private(set) var renameRequests = 0
        private(set) var restoreRequests = 0
        private(set) var versionLabelRequests = 0
        let expectedAuthorization: String
        let beforePollReply: (@Sendable () async -> Void)?
        var remaining: Int { script.count }
        init(_ script: [Step], login: String = "generated@example.test", secret: String = "generated-app-password",
             beforePollReply: (@Sendable () async -> Void)? = nil) {
            self.script = script
            expectedAuthorization = "Basic " + Data((login + ":" + secret).utf8).base64EncodedString()
            self.beforePollReply = beforePollReply
        }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) async throws -> WebDAVHTTPResponse {
            guard !script.isEmpty else { Issue.record("Unexpected Nextcloud request"); throw WebDAVFailure.unexpectedReply }
            let step = script.removeFirst()
            #expect(request.httpMethod == step.method)
            #expect(request.url?.absoluteString == "https://cloud.example.test" + step.route)
            #expect(limit >= 0)
            switch step.check {
            case .anonymous:
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            case .poll:
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(request.httpBody == Data("token=generated%2Bpoll%26code".utf8))
                await beforePollReply?()
            case .profile, .listing, .inspect, .sharing, .ownedShares, .download, .createFolder, .heldFolderCreation, .quota, .favorites,
                 .favoriteChange, .heldFavoriteChange,
                 .versionListing, .versionInspect, .versionLabel, .classicVersionListing, .rawVersionRead, .trashListing, .classicTrashListing,
                 .search, .recentFiles, .incomingShares, .createFile, .duplicateFile,
                 .tagState, .changeTag,
                 .renameFile, .restoreTrash, .tagCatalog, .tagReport:
                #expect(request.value(forHTTPHeaderField: "Authorization") == expectedAuthorization)
                switch step.check {
                case .profile:
                    #expect(request.value(forHTTPHeaderField: "OCS-APIRequest") == "true")
                case .listing:
                    #expect(request.value(forHTTPHeaderField: "Depth") == "1")
                    #expect(statuses == [207])
                    #expect(request.httpBody.flatMap { String(data: $0, encoding: .utf8) }?.contains("quota-used-bytes") == false)
                case .inspect:
                    #expect(request.value(forHTTPHeaderField: "Depth") == "0")
                    #expect(statuses == [207])
                case .sharing:
                    #expect(request.value(forHTTPHeaderField: "Depth") == "0" && statuses == [207] && limit == 16 << 10)
                    let body = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
                    #expect(body.contains("<oc:share-types/>") && body.contains("<nc:mount-type/>") && body.contains("<ocs:share-permissions/>")
                        && body.contains("<nc:system-tags/>") && body.contains("<nc:lock/>") && body.contains("<nc:lock-owner-type/>")
                        && body.contains("<nc:lock-owner-displayname/>") && body.contains("<nc:lock-time/>")
                        && body.contains("<nc:lock-timeout/>"))
                    #expect(!body.contains("sharees") && !body.contains("token") && !body.contains("share-attributes"))
                case .ownedShares:
                    #expect(request.value(forHTTPHeaderField: "OCS-APIRequest") == "true")
                    #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
                    #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
                    #expect(request.httpBody == nil && statuses == [200] && limit == 128 << 10)
                case .incomingShares(let selected):
                    #expect(request.value(forHTTPHeaderField: "OCS-APIRequest") == "true")
                    #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
                    #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
                    #expect(request.httpBody == nil && statuses == [200] && limit == (selected ? 16 << 10 : 512 << 10))
                case .download:
                    #expect(request.value(forHTTPHeaderField: "If-Match") == step.response.etag)
                    #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
                    #expect(limit == step.response.body.count)
                case .createFolder, .heldFolderCreation:
                    folderRequests += 1
                    #expect(request.httpBody == nil && request.value(forHTTPHeaderField: "If-None-Match") == "*")
                    #expect(statuses.isEmpty && limit == 0)
                    if step.check == .heldFolderCreation { try await Task.sleep(for: .seconds(5)) }
                case .createFile(let bytes, let hold):
                    fileRequests += 1
                    #expect(request.httpBody == bytes && request.value(forHTTPHeaderField: "If-None-Match") == "*")
                    #expect(request.value(forHTTPHeaderField: "If-Match") == nil && statuses.isEmpty && limit == 0)
                    if hold { try await Task.sleep(for: .seconds(5)) }
                case .renameFile(let destination, let hold):
                    renameRequests += 1
                    #expect(request.value(forHTTPHeaderField: "Destination") == "https://cloud.example.test" + destination)
                    #expect(request.value(forHTTPHeaderField: "Overwrite") == "F" && request.value(forHTTPHeaderField: "If-Match") == "\"opaque\"")
                    #expect(request.httpBody == nil && statuses.isEmpty && limit == 0)
                    if hold { try await Task.sleep(for: .seconds(5)) }
                case .duplicateFile(let destination):
                    fileRequests += 1
                    #expect(request.value(forHTTPHeaderField: "Destination") == "https://cloud.example.test" + destination)
                    #expect(request.value(forHTTPHeaderField: "Overwrite") == "F" && request.value(forHTTPHeaderField: "If-Match") == "\"opaque\"")
                    #expect(request.httpBody == nil && statuses.isEmpty && limit == 0)
                case .quota:
                    #expect(request.value(forHTTPHeaderField: "Depth") == "0" && statuses == [207])
                    let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    #expect(body?.contains("<d:quota-used-bytes/>") == true && body?.contains("<d:quota-available-bytes/>") == true)
                case .favorites:
                    let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    #expect(request.value(forHTTPHeaderField: "Depth") == nil && statuses == [207])
                    #expect(body?.contains("<oc:filter-rules><oc:favorite>1</oc:favorite></oc:filter-rules>") == true)
                case .favoriteChange, .heldFavoriteChange:
                    favoriteRequests += 1
                    let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    #expect(request.value(forHTTPHeaderField: "If-Match") == "\"opaque\"" && statuses == [207])
                    #expect(body?.contains("<d:set><d:prop><oc:favorite>1</oc:favorite></d:prop></d:set>") == true)
                    if step.check == .heldFavoriteChange { try await Task.sleep(for: .seconds(5)) }
                case .versionListing, .versionInspect:
                    #expect(request.value(forHTTPHeaderField: "Depth") == (step.check == .versionListing ? "1" : "0"))
                    #expect(statuses == [207] && request.httpBody.flatMap { String(data: $0, encoding: .utf8) }?.contains("version-label") == true)
                case .versionLabel(let escaped):
                    versionLabelRequests += 1
                    #expect(request.value(forHTTPHeaderField: "If-Match") == NextcloudTests.revision && statuses == [207] && limit == 16 << 10)
                    let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) }
                    #expect(body == """
                        <d:propertyupdate xmlns:d="DAV:" xmlns:nc="http://nextcloud.org/ns">
                          <d:set><d:prop><nc:version-label>\(escaped)</nc:version-label></d:prop></d:set>
                        </d:propertyupdate>
                        """)
                case .classicVersionListing:
                    let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    #expect(request.value(forHTTPHeaderField: "Depth") == "1" && statuses == [207])
                    #expect(body?.contains("<d:getlastmodified/>") == true && body?.contains("version-label") == false)
                case .rawVersionRead:
                    #expect(request.httpBody == nil && request.value(forHTTPHeaderField: "If-Match") == nil)
                    #expect(request.value(forHTTPHeaderField: "Accept-Encoding") == "identity" && limit == step.response.body.count)
                case .trashListing:
                    let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    #expect(request.value(forHTTPHeaderField: "Depth") == "1" && statuses == [207])
                    #expect(body?.contains("<nc:trashbin-deletion-time/>") == true && body?.contains("<oc:fileid/>") == true
                        && body?.contains("<oc:id/>") == true && body?.contains("<d:getetag/>") == true)
                case .classicTrashListing:
                    let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    #expect(request.value(forHTTPHeaderField: "Depth") == "1" && statuses == [207])
                    #expect(body?.contains("<oc:trashbin-delete-timestamp/>") == true
                        && body?.contains("<oc:trashbin-delete-datetime/>") == false
                        && body?.contains("<oc:fileid/>") == false && body?.contains("<d:getetag/>") == true)
                case .restoreTrash(let destination, let tag):
                    restoreRequests += 1
                    #expect(request.value(forHTTPHeaderField: "Destination") == "https://cloud.example.test" + destination)
                    #expect(request.value(forHTTPHeaderField: "If-Match") == tag && request.value(forHTTPHeaderField: "Overwrite") == "F")
                    #expect(request.httpBody == nil && statuses.isEmpty && limit == 0)
                case .search(let scope, let literal):
                    let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    #expect(request.value(forHTTPHeaderField: "Depth") == nil && statuses == [207] && limit == 1 << 20)
                    #expect(body?.contains("<d:href>\(scope)</d:href><d:depth>infinity</d:depth>") == true)
                    #expect(body?.contains("<d:prop><d:displayname/></d:prop><d:literal>\(literal)</d:literal>") == true)
                    #expect(body?.contains("<d:nresults>101</d:nresults>") == true)
                case .recentFiles(let scope):
                    let body = try #require(request.httpBody.flatMap { String(data: $0, encoding: .utf8) })
                    #expect(request.value(forHTTPHeaderField: "Depth") == nil && statuses == [207] && limit == 1 << 20)
                    #expect(body.contains("<d:href>\(scope)</d:href><d:depth>infinity</d:depth>"))
                    #expect(body.contains("<d:not><d:is-collection/></d:not>") && !body.contains("<d:like>"))
                    #expect(body.contains("<d:prop><d:getlastmodified/></d:prop><d:descending/>") && body.contains("<d:nresults>101</d:nresults>"))
                case .tagCatalog:
                    let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    #expect(request.value(forHTTPHeaderField: "Depth") == "1" && statuses == [207] && limit == 256 << 10)
                    #expect(body?.contains("<oc:id/><oc:display-name/><oc:user-visible/>") == true)
                case .tagReport:
                    let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    #expect(statuses == [207] && limit == 1 << 20 && body?.contains("<oc:systemtag>7</oc:systemtag>") == true)
                    #expect(body?.contains("<nc:system-tags/>") == true && body?.contains("<d:nresults>101</d:nresults>") == true)
                case .tagState(let depth):
                    let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                    #expect(request.value(forHTTPHeaderField: "Depth") == depth && statuses == [207] && limit == 256 << 10)
                    #expect(body?.contains("<oc:user-assignable/><oc:can-assign/>") == true)
                case .changeTag(let removing):
                    #expect(request.value(forHTTPHeaderField: "If-Match") == (removing ? "*" : nil))
                    #expect(request.value(forHTTPHeaderField: "If-None-Match") == (removing ? nil : "*"))
                    #expect(request.httpBody == nil && statuses.isEmpty && limit == 0)
                default: break
                }
            }
            return step.response
        }
    }

    private actor WaitingPoll: WebDAVHTTP {
        let start: Data
        var sent = 0
        var finished = false
        private var admission: CheckedContinuation<Void, Never>?
        init(start: Data) { self.start = start }

        func waitForPoll() async {
            if sent >= 2 { return }
            await withCheckedContinuation { admission = $0 }
        }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) async throws -> WebDAVHTTPResponse {
            sent += 1
            if sent == 1 { return .init(status: 200, body: start) }
            admission?.resume()
            admission = nil
            defer { finished = true }
            try await Task.sleep(for: .seconds(10))
            return .init(status: 404)
        }
    }
}
