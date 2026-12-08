import Foundation

/// The Picker retains its Desktop loopback callback. Configured account
/// consent can also use the registered public client and system browser.
struct GoogleDriveOAuthAttempt: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    static let callbackPath = "/traverse/google-drive"
    private static let installedCallbackPath = "/oauth2callback"
    let clientID: String
    let state: String
    let verifier: String
    let redirectURL: URL

    init(clientID: String, port: UInt16) throws {
        try self.init(clientID: clientID, port: port, state: Self.randomValue(), verifier: Self.randomValue())
    }

    init(clientID: String, port: UInt16, state: String, verifier: String) throws {
        guard port > 0, let redirect = URL(string: "http://127.0.0.1:\(port)\(Self.callbackPath)") else {
            throw GoogleDriveFailure.invalidConfiguration
        }
        try self.init(clientID: clientID, redirect: redirect, state: state, verifier: verifier)
    }

    init(installedClientID: String) throws {
        guard let scheme = Self.installedCallbackScheme(for: installedClientID),
              let redirect = URL(string: scheme + ":" + Self.installedCallbackPath) else { throw GoogleDriveFailure.invalidConfiguration }
        try self.init(clientID: installedClientID, redirect: redirect, state: Self.randomValue(), verifier: Self.randomValue())
    }

    private init(clientID: String, redirect: URL, state: String, verifier: String) throws {
        guard Self.validClientID(clientID), (1...256).contains(state.utf8.count),
              state.utf8.allSatisfy({ (33...126).contains($0) }),
              (43...128).contains(verifier.utf8.count), verifier.utf8.allSatisfy(NativeOAuthPKCE.isUnreserved) else {
            throw GoogleDriveFailure.invalidConfiguration
        }
        self.clientID = clientID
        self.state = state
        self.verifier = verifier
        redirectURL = redirect
    }

    static func installedCallbackScheme(for clientID: String) -> String? {
        guard validClientID(clientID) else { return nil }
        return clientID.split(separator: ".").reversed().joined(separator: ".")
    }

    var description: String { "<Google Drive OAuth attempt>" }
    var debugDescription: String { description }

    func authorizationURL(scope: String, accessType: String, prompt: String = "consent", extraParameters: [URLQueryItem] = []) -> URL {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "accounts.google.com"
        url.path = "/o/oauth2/v2/auth"
        let challenge = NativeOAuthPKCE.challenge(for: verifier)
        url.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirectURL.absoluteString),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: scope),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "access_type", value: accessType),
            .init(name: "include_granted_scopes", value: "false"),
            .init(name: "prompt", value: prompt),
        ] + extraParameters
        return url.url!
    }

    struct Response {
        let code: String
        let scope: String?
        let pickedFileID: String?
    }

    func parse(_ url: URL) throws -> Response {
        guard url.absoluteString.utf8.count <= 8_192,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let expected = URLComponents(url: redirectURL, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == expected.scheme?.lowercased(), parts.host == expected.host, parts.port == expected.port,
              parts.percentEncodedPath == expected.percentEncodedPath, parts.user == nil, parts.password == nil,
              parts.fragment == nil || parts.fragment?.isEmpty == true, let items = parts.queryItems, items.count <= 12 else { throw GoogleDriveFailure.invalidCallback }
        var values: [String: String] = [:]
        for item in items {
            guard let value = item.value, values.updateValue(value, forKey: item.name) == nil else {
                throw GoogleDriveFailure.invalidCallback
            }
        }
        guard values["state"] == state, values["access_token"] == nil, values["refresh_token"] == nil, values["id_token"] == nil,
              values["iss"].map({ $0 == "https://accounts.google.com" }) ?? true else { throw GoogleDriveFailure.invalidCallback }
        if let error = values["error"] {
            guard values["code"] == nil, values["picked_file_ids"] == nil else { throw GoogleDriveFailure.invalidCallback }
            throw error == "access_denied" ? GoogleDriveFailure.selectionCancelled : .authorizationRefused
        }
        guard let code = values["code"], !code.isEmpty, code.utf8.count <= 2_048,
              code.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            throw GoogleDriveFailure.invalidCallback
        }
        return .init(code: code, scope: values["scope"], pickedFileID: values["picked_file_ids"])
    }

    static func includesExactly(_ expected: String, in scope: String) -> Bool {
        scope.split(whereSeparator: \.isWhitespace) == [Substring(expected)]
    }

    static func validClientID(_ clientID: String) -> Bool {
        let suffix = ".apps.googleusercontent.com"
        let stem = clientID.dropLast(suffix.count)
        return clientID.utf8.count <= 255 && clientID.hasSuffix(suffix) && !stem.isEmpty && stem.utf8.allSatisfy {
            (48...57).contains($0) || (97...122).contains($0) || $0 == 45
        }
    }

    private static func randomValue() throws -> String {
        guard let value = NativeOAuthPKCE.randomValue() else { throw GoogleDriveFailure.serviceUnavailable }
        return value
    }
}

/// Account consent has no Picker ID. The subsequent token response must
/// independently confirm the requested whole-Drive scope before any listing.
@_spi(ApplicationOwnership)
public struct GoogleDriveAccountConsent: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public enum Mode: Equatable, Sendable { case rememberable, sessionOnly }
    public static let scope = "https://www.googleapis.com/auth/drive"
    let attempt: GoogleDriveOAuthAttempt
    let mode: Mode
    public var redirectURL: URL { attempt.redirectURL }
    public var installedCallbackScheme: String? { attempt.redirectURL.scheme == "http" ? nil : attempt.redirectURL.scheme }
    public var authorizationURL: URL {
        switch mode {
        case .rememberable: attempt.authorizationURL(scope: Self.scope, accessType: "offline", prompt: "select_account consent")
        case .sessionOnly: attempt.authorizationURL(scope: Self.scope, accessType: "online", prompt: "select_account consent")
        }
    }
    public var description: String { "<Google Drive account consent>" }
    public var debugDescription: String { description }

    init(attempt: GoogleDriveOAuthAttempt, mode: Mode = .rememberable) {
        self.attempt = attempt
        self.mode = mode
    }

    public static func installedCallbackScheme(for clientID: String) -> String? {
        GoogleDriveOAuthAttempt.installedCallbackScheme(for: clientID)
    }

    public static func installedClient(clientID: String, mode: Mode) throws -> Self {
        .init(attempt: try .init(installedClientID: clientID), mode: mode)
    }

    #if DEBUG
    @_spi(Qualification)
    public static func generatedForBrowserVerification() throws -> (Self, Callback) {
        let attempt = try GoogleDriveOAuthAttempt(clientID: "001-generated.apps.googleusercontent.com", port: 49321,
            state: "generated-drive-browser", verifier: String(repeating: "v", count: 43))
        let consent = Self(attempt: attempt)
        var callback = URLComponents(url: attempt.redirectURL, resolvingAgainstBaseURL: false)!
        callback.queryItems = [.init(name: "state", value: attempt.state), .init(name: "code", value: "generated-code"),
                               .init(name: "scope", value: Self.scope)]
        return (consent, try consent.parseCallback(callback.url!))
    }
    #endif

    public struct Callback: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let code: String
        let state: String
        public var description: String { "<Google Drive account authorization response>" }
        public var debugDescription: String { description }
    }

    public func parseCallback(_ url: URL) throws -> Callback {
        let response = try attempt.parse(url)
        guard response.pickedFileID == nil,
              response.scope.map({ GoogleDriveOAuthAttempt.includesExactly(Self.scope, in: $0) }) ?? true else {
            throw GoogleDriveFailure.invalidCallback
        }
        return .init(code: response.code, state: attempt.state)
    }
}
