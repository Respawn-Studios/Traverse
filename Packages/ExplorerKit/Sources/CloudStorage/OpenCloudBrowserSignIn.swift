import Foundation

struct OpenCloudBrowserSignIn {
    private static let clientID = "TraverseDesktop"
    private static let issuerRelation = "http://openid.net/specs/connect/1.0/issuer"
    private static let scopes = ["openid", "profile", "email"]

    let http: any WebDAVHTTP

    func approve(_ server: WebDAVServer, confirmingIdentityProvider confirm: @MainActor @Sendable (String) async -> Bool,
                 approvalAccepted: @MainActor @Sendable () -> Void,
                 openingApproval open: @MainActor @Sendable (URL) -> Bool) async throws -> WebDAVCredential {
        let discovery = try await discover(on: server)
        try Task.checkCancellation()
        if try discovery.identityProvider.originURL() != server.originURL() {
            guard await confirm(discovery.identityProvider.visibleAddress) else { throw CancellationError() }
        }
        try Task.checkCancellation()
        let (attempt, code): (Attempt, String)
        do {
            (attempt, code) = try await receiveNativeOAuthReturn(openBrowser: open) { port in
                try Attempt(discovery: discovery, port: port)
            }
        } catch let failure as NativeOAuthLoopbackFailure {
            switch failure {
            case .expired: throw WebDAVFailure.openCloudApprovalExpired
            case .browserUnavailable, .unavailable: throw WebDAVFailure.openCloudBrowserUnavailable
            }
        }
        try Task.checkCancellation()
        await approvalAccepted()
        try Task.checkCancellation()
        return try await exchange(code, from: attempt, on: server)
    }

    private struct WebFinger: Decodable {
        struct Link: Decodable {
            let rel: String
            let href: String?
        }
        struct Properties: Decodable {
            let clientID: String
            let scopes: [String]

            enum CodingKeys: String, CodingKey {
                case clientID = "http://opencloud.eu/ns/oidc/client_id"
                case scopes = "http://opencloud.eu/ns/oidc/scopes"
            }
        }
        let subject: String
        let links: [Link]
        let properties: Properties
    }

    private struct Metadata: Decodable {
        let issuer: String
        let authorizationEndpoint: String
        let tokenEndpoint: String
        let responseTypesSupported: [String]
        let grantTypesSupported: [String]?
        let codeChallengeMethodsSupported: [String]
        let authorizationResponseIssParameterSupported: Bool?

        enum CodingKeys: String, CodingKey {
            case issuer
            case authorizationEndpoint = "authorization_endpoint"
            case tokenEndpoint = "token_endpoint"
            case responseTypesSupported = "response_types_supported"
            case grantTypesSupported = "grant_types_supported"
            case codeChallengeMethodsSupported = "code_challenge_methods_supported"
            case authorizationResponseIssParameterSupported = "authorization_response_iss_parameter_supported"
        }
    }

    private struct Discovery: Sendable {
        let identityProvider: WebDAVServer
        let issuer: String
        let authorizeAt: URL
        let exchangeAt: URL
        let scopes: [String]
        let requiresIssuer: Bool
    }

    private func discover(on server: WebDAVServer) async throws -> Discovery {
        // WebFinger identifies the chosen origin. App-token connections also
        // support installations that are mounted below an origin.
        guard server.isOrigin else { throw WebDAVFailure.openCloudBrowserUnsupported }
        let resource = try server.originURL().absoluteString
        let address = try server.endpoint([".well-known", "webfinger"], query: [
            .init(name: "resource", value: resource), .init(name: "rel", value: Self.issuerRelation),
            .init(name: "platform", value: "desktop")
        ])
        let entry: WebFinger = try await metadata(at: address)
        let issuers = entry.links.filter { $0.rel == Self.issuerRelation }
        guard entry.subject.utf8.elementsEqual(resource.utf8), issuers.count == 1,
              let issuer = issuers.first?.href, issuer.hasPrefix("https://"),
              !issuer.contains("?"), !issuer.contains("#"),
              !issuer.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
              let identityProvider = try? WebDAVServer(address: issuer),
              entry.properties.clientID == Self.clientID, entry.properties.scopes.contains("openid") else {
            throw WebDAVFailure.openCloudBrowserUnsupported
        }
        let information: Metadata = try await metadata(at: identityProvider.endpoint([".well-known", "openid-configuration"]))
        guard information.issuer.utf8.elementsEqual(issuer.utf8),
              information.responseTypesSupported.contains("code"),
              information.grantTypesSupported?.contains("authorization_code") != false,
              information.codeChallengeMethodsSupported.contains("S256") else {
            throw WebDAVFailure.openCloudBrowserUnsupported
        }
        // Some providers expose authorization outside the issuer's path.
        // Both endpoints still belong to its exact HTTPS authority.
        let identityOrigin = try WebDAVServer(address: identityProvider.originURL().absoluteString)
        guard let authorizeAt = try? identityOrigin.flowURL(information.authorizationEndpoint, permitsQuery: false),
              let exchangeAt = try? identityOrigin.flowURL(information.tokenEndpoint, permitsQuery: false),
              authorizeAt != exchangeAt else { throw WebDAVFailure.openCloudBrowserUnsupported }
        return .init(identityProvider: identityProvider, issuer: issuer, authorizeAt: authorizeAt, exchangeAt: exchangeAt,
                     scopes: Self.scopes.filter(entry.properties.scopes.contains),
                     requiresIssuer: information.authorizationResponseIssParameterSupported == true)
    }

    private func metadata<Value: Decodable>(at address: URL) async throws -> Value {
        var request = URLRequest(url: address)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let response = try await http.send(request, reading: [200], limit: 64 << 10)
        guard response.status == 200, let value = try? JSONDecoder().decode(Value.self, from: response.body) else {
            throw WebDAVFailure.openCloudBrowserUnsupported
        }
        return value
    }

    private struct Attempt: NativeOAuthLoopbackRequest, CustomReflectable {
        let redirectURL: URL
        let authorizationURL: URL
        let discovery: Discovery
        let verifier: String
        let state: String
        var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

        init(discovery: Discovery, port: UInt16) throws {
            guard port > 0, let verifier = NativeOAuthPKCE.randomValue(), let state = NativeOAuthPKCE.randomValue(),
                  let redirect = URL(string: "http://127.0.0.1:\(port)/traverse/opencloud"),
                  var approval = URLComponents(url: discovery.authorizeAt, resolvingAgainstBaseURL: false) else {
                throw WebDAVFailure.openCloudBrowserUnavailable
            }
            approval.queryItems = [
                .init(name: "client_id", value: OpenCloudBrowserSignIn.clientID),
                .init(name: "response_type", value: "code"), .init(name: "response_mode", value: "query"),
                .init(name: "redirect_uri", value: redirect.absoluteString),
                .init(name: "scope", value: discovery.scopes.joined(separator: " ")), .init(name: "state", value: state),
                .init(name: "code_challenge", value: NativeOAuthPKCE.challenge(for: verifier)),
                .init(name: "code_challenge_method", value: "S256")
            ]
            guard let address = approval.url else { throw WebDAVFailure.openCloudBrowserUnavailable }
            self.discovery = discovery
            self.verifier = verifier
            self.state = state
            redirectURL = redirect
            authorizationURL = address
        }

        func parseCallback(_ url: URL) throws -> String {
            let issuers = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter { $0.name == "iss" }
            if let issuers, !issuers.isEmpty {
                guard issuers.count == 1, issuers[0].value?.utf8.elementsEqual(discovery.issuer.utf8) == true else {
                    throw NativeOAuthPKCE.CallbackFailure.invalid
                }
            } else if discovery.requiresIssuer {
                throw NativeOAuthPKCE.CallbackFailure.invalid
            }
            do {
                return try NativeOAuthPKCE.checkedCode(url, returningTo: redirectURL, state: state,
                    maximumFields: 12, maximumCodeBytes: 2_048)
            } catch NativeOAuthPKCE.CallbackFailure.denied { throw WebDAVFailure.accessDenied }
            catch NativeOAuthPKCE.CallbackFailure.refused { throw WebDAVFailure.signInRequired }
        }

        func isTerminalCallbackError(_ error: Error) -> Bool {
            let failure = error as? WebDAVFailure
            return failure == .accessDenied || failure == .signInRequired
        }
    }

    private struct Token: Decodable {
        let value: String
        let type: String
        let expiresIn: Int
        let scope: String?

        enum CodingKeys: String, CodingKey {
            case value = "access_token"
            case type = "token_type"
            case expiresIn = "expires_in"
            case scope
        }
    }

    private func exchange(_ code: String, from attempt: Attempt, on server: WebDAVServer) async throws -> WebDAVCredential {
        var request = URLRequest(url: attempt.discovery.exchangeAt)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = NativeOAuthPKCE.formBody([
            .init(name: "grant_type", value: "authorization_code"), .init(name: "client_id", value: Self.clientID),
            .init(name: "redirect_uri", value: attempt.redirectURL.absoluteString),
            .init(name: "code", value: code), .init(name: "code_verifier", value: attempt.verifier)
        ])
        guard request.httpBody != nil else { throw WebDAVFailure.signInRequired }
        let started = ContinuousClock.now
        let response = try await http.send(request, reading: [200], limit: 48 << 10)
        try Task.checkCancellation()
        guard response.status == 200, let token = try? JSONDecoder().decode(Token.self, from: response.body),
              token.type.lowercased() == "bearer", token.expiresIn > 0 else {
            throw WebDAVFailure.signInRequired
        }
        if let scope = token.scope {
            let returned = Set(scope.split(separator: " ").map(String.init))
            guard returned.contains("openid"), returned.isSubset(of: attempt.discovery.scopes) else {
                throw WebDAVFailure.signInRequired
            }
        }
        return try .init(bearer: token.value, server: server, expires: started + .seconds(min(3_600, token.expiresIn)))
    }
}
