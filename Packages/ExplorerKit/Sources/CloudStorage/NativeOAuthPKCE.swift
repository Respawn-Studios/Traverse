import CryptoKit
import Foundation
import Security

enum NativeOAuthPKCE {
    enum CallbackFailure: Error { case invalid, denied, refused }

    static func isUnreserved(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || [45, 46, 95, 126].contains(byte)
    }

    static func randomValue() -> String? {
        var bytes = Data(count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { return nil }
        return base64URL(bytes)
    }

    static func challenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func formBody(_ fields: [URLQueryItem]) -> Data? {
        var parts = URLComponents()
        parts.queryItems = fields
        return parts.percentEncodedQuery.map { Data($0.replacingOccurrences(of: "+", with: "%2B").utf8) }
    }

    static func checkedCode(_ url: URL, returningTo redirect: URL, state: String,
                            maximumFields: Int, maximumCodeBytes: Int) throws -> String {
        guard url.absoluteString.utf8.count <= 8_192,
              let target = URLComponents(url: redirect, resolvingAgainstBaseURL: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == target.scheme, parts.host == target.host,
              parts.percentEncodedPath == target.percentEncodedPath, parts.port == target.port,
              parts.user == nil, parts.password == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count <= maximumFields else { throw CallbackFailure.invalid }
        var values: [String: String] = [:]
        for item in items {
            guard let value = item.value, values.updateValue(value, forKey: item.name) == nil else {
                throw CallbackFailure.invalid
            }
        }
        guard values["state"]?.utf8.elementsEqual(state.utf8) == true,
              values["access_token"] == nil, values["refresh_token"] == nil, values["id_token"] == nil else {
            throw CallbackFailure.invalid
        }
        if let error = values["error"] {
            guard values["code"] == nil else { throw CallbackFailure.invalid }
            throw error == "access_denied" ? CallbackFailure.denied : .refused
        }
        guard let code = values["code"], (1...maximumCodeBytes).contains(code.utf8.count),
              code.utf8.allSatisfy({ (33...126).contains($0) }) else { throw CallbackFailure.invalid }
        return code
    }

    private static func base64URL(_ value: Data) -> String {
        value.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
