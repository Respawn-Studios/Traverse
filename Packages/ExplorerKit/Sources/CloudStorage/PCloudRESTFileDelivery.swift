import CryptoKit
import Foundation

/// Checks only the selected provider's issued HTTPS content addresses. The
/// private link is never shown, persisted or sent with the API bearer.
struct PCloudContentLink: Decodable, Sendable {
    let hosts: [String]
    let path: String
    let expires: String

    func request() throws -> URLRequest {
        var request = URLRequest(url: try address(), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        return request
    }

    func address(at now: Date = .now) throws -> URL {
        guard (1...16).contains(hosts.count), let first = hosts.first,
              first.hasSuffix(".pcloud.com") else { throw PCloudRESTFailure.unexpectedReply }
        let subdomain = first.dropLast(".pcloud.com".count)
        let normalizedPath = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard !subdomain.isEmpty,
              subdomain.split(separator: ".", omittingEmptySubsequences: false).allSatisfy(Self.isDomainLabel),
              (2...4096).contains(path.utf8.count), path.hasPrefix("/"), !path.hasPrefix("//"),
              path.utf8.allSatisfy({ (33...126).contains($0) && ![35, 63, 92].contains($0) }),
              normalizedPath.split(separator: "/", omittingEmptySubsequences: false).dropFirst().allSatisfy(Self.isPathComponent),
              let url = URL(string: "https://" + first + path, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.host == first, parts.user == nil, parts.password == nil, parts.port == nil,
              parts.percentEncodedPath == path, parts.query == nil, parts.fragment == nil
        else { throw PCloudRESTFailure.unexpectedReply }

        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
        guard expires.utf8.count <= 36, let expiration = date.date(from: expires), expiration > now else {
            throw PCloudRESTFailure.changed
        }
        return url
    }

    private static func isDomainLabel(_ label: Substring) -> Bool {
        (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-"
            && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
    }

    private static func isPathComponent(_ part: Substring) -> Bool {
        guard !part.isEmpty, let decoded = part.removingPercentEncoding,
              !decoded.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return false }
        return decoded != "." && decoded != ".." && !decoded.contains("/") && !decoded.contains("\\")
    }
}

struct PCloudContentChecksum: Decodable, Equatable, Sendable {
    let sha1: String
    let sha256: String?

    static func isValidSHA1(_ value: String) -> Bool { isLowercaseHex(value, length: 40) }

    static func matchesSHA1(_ value: String, bytes: Data) -> Bool {
        value == hex(Insecure.SHA1.hash(data: bytes))
    }

    func isSupported(in region: PCloudRESTRegion) -> Bool {
        guard Self.isValidSHA1(sha1) else { return false }
        if let sha256 { return Self.isLowercaseHex(sha256, length: 64) }
        return region == .unitedStates
    }

    func matches(_ body: Data, in region: PCloudRESTRegion) -> Bool {
        if region == .europe || sha256 != nil {
            guard sha256 == Self.hex(SHA256.hash(data: body)) else { return false }
        }
        return Self.matchesSHA1(sha1, bytes: body)
    }

    func matches(sha1 observedSHA1: Data, sha256 observedSHA256: Data, in region: PCloudRESTRegion) -> Bool {
        sha1 == Self.hex(observedSHA1) && (region == .unitedStates && sha256 == nil || sha256 == Self.hex(observedSHA256))
    }

    private static func hex(_ digest: some Sequence<UInt8>) -> String {
        digest.map { String(format: "%02x", Int($0)) }.joined()
    }

    private static func isLowercaseHex(_ value: String, length: Int) -> Bool {
        value.utf8.count == length && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
