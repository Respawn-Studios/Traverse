import CryptoKit
import Foundation
import os
import Security

enum NativeOAuthPKCE {
    enum CallbackFailure: Error { case invalid, denied, refused }

    private static let callbackLog = Logger(subsystem: "com.respawnstudios.traverse", category: "OAuthCallback")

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
        guard url.absoluteString.utf8.count <= 16_384 else {
            callbackLog.notice("OAuth callback rejected: reason=url_too_long")
            throw CallbackFailure.invalid
        }
        guard let target = URLComponents(url: redirect, resolvingAgainstBaseURL: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            callbackLog.notice("OAuth callback rejected: reason=unparseable_url")
            throw CallbackFailure.invalid
        }
        guard parts.scheme?.lowercased() == target.scheme?.lowercased(),
              parts.host?.lowercased() == target.host?.lowercased(),
              parts.port == target.port,
              parts.user == nil, parts.password == nil else {
            callbackLog.notice("OAuth callback rejected: reason=scheme_or_host_mismatch")
            throw CallbackFailure.invalid
        }
        let pathMatches = parts.percentEncodedPath == target.percentEncodedPath
            || (target.percentEncodedPath.isEmpty && parts.percentEncodedPath == "/")
        guard pathMatches else {
            callbackLog.notice("OAuth callback rejected: reason=path_mismatch")
            throw CallbackFailure.invalid
        }
        let fragmentMatches = parts.fragment == nil || parts.fragment == "" || parts.fragment == "_=_"
        guard fragmentMatches else {
            callbackLog.notice("OAuth callback rejected: reason=fragment_present")
            throw CallbackFailure.invalid
        }
        guard let items = parts.queryItems, items.count <= maximumFields else {
            callbackLog.notice("OAuth callback rejected: reason=too_many_or_missing_fields")
            throw CallbackFailure.invalid
        }
        var values: [String: String] = [:]
        for item in items {
            let value = item.value ?? ""
            guard values.updateValue(value, forKey: item.name) == nil else {
                callbackLog.notice("OAuth callback rejected: reason=duplicate_field")
                throw CallbackFailure.invalid
            }
        }
        guard values["state"]?.utf8.elementsEqual(state.utf8) == true else {
            callbackLog.notice("OAuth callback rejected: reason=state_mismatch")
            throw CallbackFailure.invalid
        }
        guard values["access_token"] == nil, values["refresh_token"] == nil, values["id_token"] == nil else {
            callbackLog.notice("OAuth callback rejected: reason=unexpected_token_param")
            throw CallbackFailure.invalid
        }
        if let error = values["error"] {
            guard values["code"] == nil else {
                callbackLog.notice("OAuth callback rejected: reason=error_with_code")
                throw CallbackFailure.invalid
            }
            throw error == "access_denied" ? CallbackFailure.denied : .refused
        }
        guard let code = values["code"], (1...maximumCodeBytes).contains(code.utf8.count),
              code.utf8.allSatisfy({ (33...126).contains($0) }) else {
            callbackLog.notice("OAuth callback rejected: reason=invalid_code")
            throw CallbackFailure.invalid
        }
        return code
    }

    private static func base64URL(_ value: Data) -> String {
        value.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
