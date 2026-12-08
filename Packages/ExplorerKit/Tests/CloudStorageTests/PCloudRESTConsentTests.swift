import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) @testable import CloudStorage
@_spi(ApplicationOwnership) @testable import LocalStorage
import Testing

@Suite struct PCloudRESTConsentTests {
    @Test(arguments: ["uid", "userid"])
    func checksRegisteredCallbackAndOneRegionalGrant(_ identifier: String) async throws {
        let consent = try PCloudRESTConsent(clientKey: "GeneratedTraverse91")
        let request = try #require(URLComponents(url: consent.authorizationURL, resolvingAgainstBaseURL: false))
        let fields = try #require(request.queryItems)
        #expect(request.scheme == "https" && request.host == "my.pcloud.com" && request.path == "/oauth2/authorize")
        #expect(fields.contains(.init(name: "client_id", value: "GeneratedTraverse91")))
        #expect(fields.contains(.init(name: "response_type", value: "token")))
        #expect(fields.contains(.init(name: "redirect_uri", value: "pclsdk-w-generatedtraverse91://oauth2redirect")))
        #expect(fields.allSatisfy { $0.name != "client_secret" && $0.name != "permissions" })
        let reply = try callback(consent, replacing: [.init(name: identifier, value: "47")])
        let grant = try await consent.accept(reply)
        #expect(grant.region == .europe && grant.userID == 47)
        #expect(grant.debugDescription == "<pCloud authorization>" && grant.customMirror.children.isEmpty)
        await #expect(throws: PCloudRESTConsentFailure.retired) { try await consent.accept(reply) }
    }

    enum Rejected: CaseIterable, Sendable {
        case changedState, duplicate, missingUser, conflictingUser, wrongHost, wrongRegion, query, wrongScheme, path, badToken
    }

    @Test(arguments: Rejected.allCases)
    func rejectsUnboundOrAmbiguousCallback(_ variant: Rejected) async throws {
        let consent = try PCloudRESTConsent(clientKey: "GeneratedTraverse91")
        var parts = try #require(URLComponents(url: callback(consent, replacing: [.init(name: "uid", value: "47")]),
                                                resolvingAgainstBaseURL: false))
        var fragment = try #require(parts.percentEncodedFragment)
        switch variant {
        case .changedState: fragment = "state=unrelated&" + fragment.split(separator: "&", maxSplits: 1)[1]
        case .duplicate: fragment += "&access_token=generated-duplicate"
        case .missingUser: fragment = fragment.replacingOccurrences(of: "&uid=47", with: "")
        case .conflictingUser: fragment += "&userid=48"
        case .wrongHost: parts.host = "other.example.test"
        case .wrongRegion: fragment = fragment.replacingOccurrences(of: "hostname=eapi.pcloud.com", with: "hostname=api.pcloud.com")
        case .query: parts.query = "replayed=1"
        case .wrongScheme: parts.scheme = "pclsdk-w-unrelated"
        case .path: parts.path = "/redirect"
        case .badToken: fragment = fragment.replacingOccurrences(of: "generated-pcloud-grant", with: "bad%0Avalue")
        }
        parts.percentEncodedFragment = fragment
        let reply = try #require(parts.url)
        await #expect(throws: PCloudRESTConsentFailure.invalidReply) { try await consent.accept(reply) }
        let current = try callback(consent, replacing: [.init(name: "uid", value: "47")])
        await #expect(throws: PCloudRESTConsentFailure.retired) { try await consent.accept(current) }
    }

    @Test func acceptsTrailingRootSlashAndBearerCasing() async throws {
        let consent = try PCloudRESTConsent(clientKey: "GeneratedTraverse91")
        var parts = try #require(URLComponents(url: callback(consent, replacing: [.init(name: "uid", value: "47")]),
                                                resolvingAgainstBaseURL: false))
        parts.path = "/"
        parts.percentEncodedFragment = parts.percentEncodedFragment?.replacingOccurrences(of: "token_type=bearer", with: "token_type=Bearer")
        let grant = try await consent.accept(try #require(parts.url))
        #expect(grant.region == .europe && grant.userID == 47)
    }

    @Test func stopRetiresThePendingApproval() async throws {
        let consent = try PCloudRESTConsent(clientKey: "GeneratedTraverse91")
        let reply = try callback(consent, replacing: [.init(name: "uid", value: "47")])
        await consent.cancel()
        await #expect(throws: PCloudRESTConsentFailure.retired) { try await consent.accept(reply) }
    }

    private func callback(_ consent: PCloudRESTConsent, replacing extra: [URLQueryItem]) throws -> URL {
        let request = try #require(URLComponents(url: consent.authorizationURL, resolvingAgainstBaseURL: false))
        let state = try #require(request.queryItems?.first { $0.name == "state" }?.value)
        var fields = URLComponents()
        fields.queryItems = [.init(name: "state", value: state), .init(name: "locationid", value: "2"),
            .init(name: "hostname", value: "eapi.pcloud.com"), .init(name: "token_type", value: "bearer"),
            .init(name: "access_token", value: "generated-pcloud-grant")] + extra
        var reply = URLComponents()
        reply.scheme = consent.callbackScheme
        reply.host = "oauth2redirect"
        reply.percentEncodedFragment = fields.percentEncodedQuery
        return try #require(reply.url)
    }
}
