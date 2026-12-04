import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
import Testing
@_spi(ApplicationOwnership) @testable import LocalStorage

@Suite struct OpenCloudBrowserSignInTests {
    private static let service = "https://owncloud.example.test"
    private static let identity = "https://identity.example.test"
    private static let issuer = identity + "/realms/work"
    private static let bearer = "generated-traverse-bearer"

    @MainActor @Test func browserApprovalChecksTheIssuerAndUsesASessionOnlyPersonalSpace() async throws {
        let wire = Fixture()
        let session = WebDAVSession(http: wire)
        var acceptedApprovals = 0
        let page = try await session.connectOpenCloud(to: WebDAVServer(address: Self.service), approvalAccepted: {
            acceptedApprovals += 1
        }, confirmingIdentityProvider: {
            $0 == "identity.example.test/realms/work"
        }, openingApproval: { authorization in
            guard let fields = URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems,
                  let state = fields.first(where: { $0.name == "state" })?.value,
                  let target = fields.first(where: { $0.name == "redirect_uri" })?.value,
                  let redirect = URL(string: target),
                  let challenge = fields.first(where: { $0.name == "code_challenge" })?.value,
                  fields.first(where: { $0.name == "scope" })?.value == "openid profile email",
                  fields.first(where: { $0.name == "client_id" })?.value == "TraverseDesktop",
                  fields.first(where: { $0.name == "code_challenge_method" })?.value == "S256",
                  redirect.path == "/traverse/opencloud", authorization.host == "identity.example.test" else { return false }
            Task {
                await wire.observeChallenge(challenge, redirect: target)
                do {
                    try await Self.sendReturn(redirect, state: state, issuer: "https://different.example.test", status: 400)
                    try await Self.sendReturn(redirect, state: "changed-state", issuer: Self.issuer, status: 400)
                    #expect(acceptedApprovals == 0)
                    try await Self.sendReturn(redirect, state: state, issuer: Self.issuer, status: 200)
                } catch { Issue.record("The generated browser return could not reach Traverse.") }
            }
            return true
        })
        #expect(acceptedApprovals == 1)
        #expect(page.folder.provider == .openCloud && page.folder.isRoot && !page.canCreateFolder)
        let selected = try #require(page.items.first)
        #expect(selected.name == "Hello+Team.txt" && selected.canDownload)
        #expect(try await session.readText(selected, in: page).encoded == Data("A generated ownCloud note.\n".utf8))
        let vault = WebDAVSavedConnections(backend: GeneratedLoginKeychain())
        await #expect(throws: WebDAVFailure.sessionNotSavable) { try await session.rememberConnection(in: vault) }
        #expect(try await !vault.hasSavedConnection(for: .openCloud))
        #expect(await wire.requests == ["webfinger", "discovery", "token", "me", "drive", "list", "inspect", "body", "inspect"])
        await session.disconnect()
    }

    @Test(arguments: Fixture.Reply.unsupported)
    func neverOpensTheBrowserWithoutCheckedDiscovery(reply: Fixture.Reply) async throws {
        let wire = Fixture(reply)
        let session = WebDAVSession(http: wire)
        await #expect(throws: WebDAVFailure.openCloudBrowserUnsupported) {
            try await session.connectOpenCloud(to: WebDAVServer(address: Self.service), confirmingIdentityProvider: { _ in
                Issue.record("Unchecked discovery reached identity confirmation.")
                return false
            }, openingApproval: { _ in
                Issue.record("Unchecked discovery reached the browser.")
                return false
            })
        }
        #expect(await wire.requests == (reply == .otherClient || reply == .wrongSubject ? ["webfinger"] : ["webfinger", "discovery"]))
    }

    @Test func refusingTheDiscoveredIdentityProviderStopsBeforeBrowserOrExchange() async throws {
        let wire = Fixture()
        let session = WebDAVSession(http: wire)
        await #expect(throws: CancellationError.self) {
            try await session.connectOpenCloud(to: WebDAVServer(address: Self.service),
                confirmingIdentityProvider: { _ in false }, openingApproval: { _ in
                    Issue.record("Refused identity provider was opened.")
                    return false
                })
        }
        #expect(await wire.requests == ["webfinger", "discovery"])
    }

    @Test func bearerCannotWriteEscapeTheServiceOrOutliveTheSessionDeadline() throws {
        let server = try WebDAVServer(address: Self.service)
        let credential = try WebDAVCredential(bearer: Self.bearer, server: server, expires: .now + .seconds(60))
        var write = URLRequest(url: try server.endpoint(["dav", "folder"]))
        write.httpMethod = "MKCOL"
        #expect(throws: WebDAVFailure.accessDenied) { try credential.authorize(&write) }
        #expect(write.value(forHTTPHeaderField: "Authorization") == nil)
        var foreign = URLRequest(url: try #require(URL(string: Self.issuer)))
        #expect(throws: WebDAVFailure.differentServer) { try credential.authorize(&foreign) }
        #expect(foreign.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(throws: WebDAVFailure.signInRequired) {
            try WebDAVCredential(bearer: Self.bearer, server: server, expires: .now)
        }
    }

    @Test func onlyTheBoundOpenCloudNameReportCanUseBrowserApproval() throws {
        let server = try WebDAVServer(address: Self.service)
        let credential = try WebDAVCredential(bearer: Self.bearer, server: server, expires: .now + .seconds(60))
        let target = try server.endpoint(["dav", "spaces", "personal"], collection: true)
        var report = URLRequest(url: target)
        report.httpMethod = "REPORT"
        report.setValue("infinity", forHTTPHeaderField: "Depth")
        #expect(throws: WebDAVFailure.accessDenied) { try credential.authorize(&report) }
        let different = try server.endpoint(["dav", "spaces", "other"], collection: true)
        #expect(throws: WebDAVFailure.accessDenied) { try credential.authorizeOpenCloudNameReport(&report, at: different) }
        #expect(report.value(forHTTPHeaderField: "Authorization") == nil)
        try credential.authorizeOpenCloudNameReport(&report, at: target)
        #expect(report.value(forHTTPHeaderField: "Authorization") == "Bearer " + Self.bearer)
    }

    private static func sendReturn(_ redirect: URL, state: String, issuer: String, status: Int) async throws {
        var callback = try #require(URLComponents(url: redirect, resolvingAgainstBaseURL: false))
        callback.queryItems = [.init(name: "code", value: "one-generated-code"), .init(name: "state", value: state),
            .init(name: "iss", value: issuer)]
        let (_, response) = try await URLSession.shared.data(from: try #require(callback.url))
        #expect((response as? HTTPURLResponse)?.statusCode == status)
    }

    actor Fixture: WebDAVHTTP {
        enum Reply: Sendable {
            case exact, otherClient, wrongSubject, missingPKCE, foreignExchange, differentIssuer
            static let unsupported: [Self] = [.otherClient, .wrongSubject, .missingPKCE, .foreignExchange, .differentIssuer]
        }
        private let reply: Reply
        private let dav = PersonalSpaceWebDAVTests.Fixture(.personal)
        private var challengeAndRedirect: (challenge: String, redirect: String)?
        private(set) var requests = [String]()

        init(_ reply: Reply = .exact) { self.reply = reply }

        func observeChallenge(_ challenge: String, redirect: String) {
            challengeAndRedirect = (challenge, redirect)
        }

        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) async throws -> WebDAVHTTPResponse {
            let url = try #require(request.url)
            let parts = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let path = parts.percentEncodedPath
            if ["/.well-known/webfinger", "/realms/work/.well-known/openid-configuration", "/realms/work/token"].contains(path) {
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(request.value(forHTTPHeaderField: "Cookie") == nil && statuses == [200] && limit <= 64 << 10)
            }
            switch path {
            case "/.well-known/webfinger":
                #expect(url.host == "owncloud.example.test" && request.httpMethod == "GET")
                #expect(parts.queryItems?.first(where: { $0.name == "resource" })?.value == service)
                requests.append("webfinger")
                let subject = reply == .wrongSubject ? identity : service
                let client = reply == .otherClient ? "OpenCloudDesktop" : "TraverseDesktop"
                return .init(status: 200, body: Data("""
                    {"subject":"\(subject)","links":[{"rel":"http://openid.net/specs/connect/1.0/issuer","href":"\(issuer)"}],
                     "properties":{"http://opencloud.eu/ns/oidc/client_id":"\(client)",
                     "http://opencloud.eu/ns/oidc/scopes":["openid","profile","email","offline_access","groups"]}}
                    """.utf8))
            case "/realms/work/.well-known/openid-configuration":
                #expect(url.host == "identity.example.test" && request.httpMethod == "GET")
                requests.append("discovery")
                let returnedIssuer = reply == .differentIssuer ? identity : issuer
                let exchange = reply == .foreignExchange ? service + "/token" : returnedIssuer + "/token"
                let methods = reply == .missingPKCE ? "\"plain\"" : "\"S256\""
                return .init(status: 200, body: Data("""
                    {"issuer":"\(returnedIssuer)","authorization_endpoint":"\(returnedIssuer)/authorize","token_endpoint":"\(exchange)",
                     "response_types_supported":["code"],"code_challenge_methods_supported":[\(methods)],
                     "token_endpoint_auth_methods_supported":["client_secret_basic"],"authorization_response_iss_parameter_supported":true}
                    """.utf8))
            case "/realms/work/token":
                #expect(url.host == "identity.example.test" && request.httpMethod == "POST" && url.query == nil)
                requests.append("token")
                let expected = try #require(challengeAndRedirect)
                var form = URLComponents()
                form.percentEncodedQuery = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
                let fields = try #require(form.queryItems)
                let verifier = try #require(fields.first(where: { $0.name == "code_verifier" })?.value)
                #expect(fields.count == 5 && fields.first(where: { $0.name == "redirect_uri" })?.value == expected.redirect)
                #expect(fields.first(where: { $0.name == "client_id" })?.value == "TraverseDesktop")
                #expect(fields.first(where: { $0.name == "code" })?.value == "one-generated-code")
                #expect(NativeOAuthPKCE.challenge(for: verifier) == expected.challenge)
                return .init(status: 200, body: Data("""
                    {"access_token":"\(bearer)","token_type":"Bearer","expires_in":300,"scope":"openid profile email"}
                    """.utf8))
            default:
                #expect(url.host == "owncloud.example.test" && request.value(forHTTPHeaderField: "Authorization") == "Bearer " + bearer)
                var fixtureRequest = request
                var fixtureParts = parts
                fixtureParts.percentEncodedPath = "/office" + path
                fixtureRequest.url = fixtureParts.url
                fixtureRequest.setValue("Basic " + Data("generated-user:generated app token".utf8).base64EncodedString(), forHTTPHeaderField: "Authorization")
                var reply = try await dav.send(fixtureRequest, reading: statuses, limit: limit)
                requests.append(try #require(await dav.sent.last))
                if path == "/graph/v1.0/me/drive" || request.httpMethod == "PROPFIND",
                   let body = String(data: reply.body, encoding: .utf8) {
                    reply.body = Data(body.replacingOccurrences(of: "/office/", with: "/").utf8)
                }
                return reply
            }
        }
    }
}
