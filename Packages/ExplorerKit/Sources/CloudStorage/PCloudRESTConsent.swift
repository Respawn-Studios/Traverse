import Foundation

@_spi(ApplicationOwnership)
public enum PCloudRESTConsentFailure: Error, Equatable, Sendable {
    case invalidRegistration, unavailable, denied, invalidReply, retired
}

@_spi(ApplicationOwnership)
public struct PCloudRESTGrant: Sendable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let userID: UInt64
    let region: PCloudRESTRegion
    let token: String

    static func isValidToken(_ token: String) -> Bool {
        (1...512).contains(token.utf8.count) && token.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95, 126, 43, 47, 61].contains($0)
        }
    }

    public var description: String { "<pCloud authorization>" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// The registered pCloud macOS token callback is held to a single active
/// browser approval. The session separately proves the API user and region.
@_spi(ApplicationOwnership)
public actor PCloudRESTConsent {
    private static let callbackHost = "oauth2redirect"
    public nonisolated let callbackScheme: String
    public nonisolated let authorizationURL: URL
    private var expectedState: String?

    public static func callbackScheme(for key: String) -> String? {
        guard (1...96).contains(key.utf8.count), key.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        }) else { return nil }
        return "pclsdk-w-" + key.lowercased()
    }

    public init(clientKey: String) throws {
        guard let scheme = Self.callbackScheme(for: clientKey) else { throw PCloudRESTConsentFailure.invalidRegistration }
        guard let state = NativeOAuthPKCE.randomValue() else { throw PCloudRESTConsentFailure.unavailable }
        var address = URLComponents()
        address.scheme = "https"
        address.host = "my.pcloud.com"
        address.path = "/oauth2/authorize"
        address.queryItems = [
            .init(name: "client_id", value: clientKey), .init(name: "response_type", value: "token"),
            .init(name: "redirect_uri", value: scheme + "://" + Self.callbackHost), .init(name: "state", value: state)
        ]
        guard let authorizationURL = address.url else { throw PCloudRESTConsentFailure.invalidRegistration }
        self.authorizationURL = authorizationURL
        callbackScheme = scheme
        expectedState = state
    }

    public func cancel() { expectedState = nil }

    public func accept(_ callback: URL) throws -> PCloudRESTGrant {
        guard let state = expectedState else { throw PCloudRESTConsentFailure.retired }
        expectedState = nil
        try Task.checkCancellation()
        guard callback.absoluteString.utf8.count <= 16_384,
              let match = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              match.scheme?.lowercased() == callbackScheme, match.percentEncodedHost?.lowercased() == Self.callbackHost,
              match.user == nil, match.password == nil, match.port == nil,
              match.percentEncodedPath.isEmpty || match.percentEncodedPath == "/", match.percentEncodedQuery == nil,
              let fragment = match.percentEncodedFragment else { throw PCloudRESTConsentFailure.invalidReply }
        guard let decoded = URLComponents(string: "?" + fragment), decoded.fragment == nil,
              decoded.percentEncodedQuery == fragment,
              let items = decoded.queryItems, (2...12).contains(items.count) else { throw PCloudRESTConsentFailure.invalidReply }
        var fields: [String: String] = [:]
        for item in items {
            guard let value = item.value, fields.updateValue(value, forKey: item.name) == nil else {
                throw PCloudRESTConsentFailure.invalidReply
            }
        }
        guard fields["state"] == state else { throw PCloudRESTConsentFailure.invalidReply }
        if fields["error"] == "access_denied", fields["access_token"] == nil { throw PCloudRESTConsentFailure.denied }
        guard fields["error"] == nil, fields["token_type"]?.lowercased() == "bearer",
              let token = fields["access_token"], let hostname = fields["hostname"],
              let locationID = Self.positiveID(fields["locationid"]),
              let userID = Self.positiveID(fields["uid"] ?? fields["userid"]),
              fields["userid"].map({ Self.positiveID($0) == userID }) != false,
              PCloudRESTGrant.isValidToken(token) else { throw PCloudRESTConsentFailure.invalidReply }
        guard let region = try? PCloudRESTRegion(locationID: locationID, hostname: hostname) else {
            throw PCloudRESTConsentFailure.invalidReply
        }
        return .init(userID: userID, region: region, token: token)
    }

    private static func positiveID(_ value: String?) -> UInt64? {
        guard let value, (1...20).contains(value.utf8.count), value.utf8.allSatisfy({ (48...57).contains($0) }),
              let id = UInt64(value), id > 0 else { return nil }
        return id
    }
}
