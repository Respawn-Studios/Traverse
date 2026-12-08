import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ArchiveProduction) import FileOperations
import Foundation

/// Metadata for the selected Shared Drive. A checked file can request a

struct GoogleDriveHTTPTransport: Sendable {
    private static let maximumErrorBytes = 8 << 10

    struct Response: Sendable {
        let status: Int
        let body: Data
        let location: String?
        let range: String?
        let retryAfter: String?

        init(status: Int, body: Data, location: String? = nil, range: String? = nil, retryAfter: String? = nil) {
            self.status = status
            self.body = body
            self.location = location
            self.range = range
            self.retryAfter = retryAfter
        }
    }

    private let response: @Sendable (URLRequest, Int) async throws -> Response
    private let usesNativeTransport: Bool
    private let quotaPause: GoogleDriveQuotaPause

    init() {
        response = { request, limit in try await Self.request(request, limit: limit) }
        usesNativeTransport = true
        quotaPause = .init()
    }

    init(send: @escaping @Sendable (URLRequest, Int) async throws -> Data) {
        response = { request, limit in .init(status: 200, body: try await send(request, limit)) }
        usesNativeTransport = false
        quotaPause = .init()
    }

    init(monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
         responding: @escaping @Sendable (URLRequest, Int) async throws -> Response) {
        response = responding
        usesNativeTransport = false
        quotaPause = .init(monotonicNow: monotonicNow)
    }

    func send(_ request: URLRequest, limit: Int) async throws -> Data {
        try requireRequestAvailable(request)
        let reply = try await response(request, limit)
        return try accept(reply, for: request)
    }

    func resumableReply(_ request: URLRequest) async throws -> Response {
        guard GoogleDriveResumableUpload.permitsRequest(request) else { throw GoogleDriveFailure.unsupportedItem }
        try requireRequestAvailable(request)
        let limit = GoogleDriveResumableUpload.responseBytes
        let reply = if usesNativeTransport { try await Self.request(request, limit: limit, readsResumableHeaders: true) }
            else { try await response(request, limit) }
        guard reply.body.count <= limit else { throw GoogleDriveFailure.responseLimit }
        try inspectQuota(reply, for: request)
        return reply
    }

    /// Single full-body stream from the authorized Drive API origin. Keep the
    /// generated transport injectable without teaching it about descriptors.
    func receiveMedia(_ request: URLRequest, exactBytes: Int,
                      consume: @escaping @Sendable (Data, Int) async throws -> Void) async throws {
        guard request.httpMethod == "GET", Self.isDriveAPI(request.url), request.url?.query == "alt=media",
              request.value(forHTTPHeaderField: "Range") == nil,
              (1...GoogleDriveSession.maximumDownloadBytes).contains(exactBytes) else {
            throw GoogleDriveFailure.unsupportedItem
        }
        try requireRequestAvailable(request)
        if usesNativeTransport {
            let reply = try await Self.request(request, limit: exactBytes, streamMedia: consume)
            _ = try accept(reply, for: request)
            guard reply.status == 200 else { throw GoogleDriveFailure.changed }
        } else {
            let reply = try await response(request, exactBytes)
            let body = try accept(reply, for: request)
            guard reply.status == 200, body.count == exactBytes else { throw GoogleDriveFailure.changed }
            for offset in stride(from: 0, to: exactBytes, by: ProviderTransferSpool.chunkBytes) {
                try Task.checkCancellation()
                let end = min(offset + ProviderTransferSpool.chunkBytes, exactBytes)
                try await consume(body.subdata(in: offset..<end), offset)
            }
        }
        try Task.checkCancellation()
    }

    private func requireRequestAvailable(_ request: URLRequest) throws {
        try Task.checkCancellation()
        if Self.isDriveAPI(request.url) { try quotaPause.requireAvailable() }
    }

    private func inspectQuota(_ reply: Response, for request: URLRequest) throws {
        guard Self.isDriveAPI(request.url) else { return }
        if reply.status == 429 || reply.status == 403 && Self.isQuotaResponse(reply.body) {
            throw quotaPause.recordLimit(retryAfter: reply.retryAfter)
        }
        if (200...299).contains(reply.status) { quotaPause.recordSuccess() }
    }

    private func accept(_ reply: Response, for request: URLRequest) throws -> Data {
        try inspectQuota(reply, for: request)
        switch reply.status {
        case 200...299: return reply.body
        case 429: throw GoogleDriveFailure.rateLimited
        case _ where Self.isAuthorizationExchange(request): throw Self.authorizationFailure(reply)
        case 401: throw GoogleDriveFailure.approvalExpired
        case 403: throw GoogleDriveFailure.authorizationRefused
        default: throw GoogleDriveFailure.serviceUnavailable
        }
    }

    enum DocsSubmission: Sendable {
        case rejected, accepted(Data), unconfirmed
    }

    func submitDocumentEdit(_ request: URLRequest) async -> DocsSubmission {
        guard request.httpMethod == "POST", request.url?.scheme == "https", request.url?.host == "docs.googleapis.com",
              request.url?.path.hasSuffix(":batchUpdate") == true else { return .unconfirmed }
        guard let reply = try? await response(request, GoogleDocsTextRevision.maximumMutationResponse) else { return .unconfirmed }
        switch reply.status {
        case 400: return .rejected // Docs applies the batch only when all requests and the revision are valid.
        case 200...299: return .accepted(reply.body)
        default: return .unconfirmed
        }
    }

    private static let transport = BoundedProviderHTTPS(resourceTimeout: 25)
    private static let streaming = BoundedProviderHTTPS(resourceTimeout: 300)

    private static func request(_ request: URLRequest, limit: Int,
                                streamMedia: (@Sendable (Data, Int) async throws -> Void)? = nil,
                                readsResumableHeaders: Bool = false) async throws -> Response {
        let headers = ["Location", "Range", "Retry-After", "Content-Encoding", "Content-Range", "Content-Length"]
        if let streamMedia {
            do {
                try await streaming.receive(
                    request,
                    exactly: limit,
                    chunkBytes: ProviderTransferSpool.chunkBytes,
                    headers: headers,
                    verify: { reply in
                        let encoding = reply.headers["Content-Encoding"]?.lowercased()
                        guard reply.status == 200,
                              reply.headers["Content-Range"] == nil,
                              encoding == nil || encoding == "identity" else {
                            throw GoogleDriveFailure.changed
                        }
                        if let cl = reply.headers["Content-Length"], let expected = Int64(cl), expected >= 0, expected != Int64(limit) {
                            throw GoogleDriveFailure.changed
                        }
                    },
                    consume: streamMedia
                )
                return .init(status: 200, body: Data())
            } catch let failure as BoundedProviderHTTPS.Failure {
                switch failure {
                case .responseLimit: throw GoogleDriveFailure.responseLimit
                case .unexpectedReply: throw GoogleDriveFailure.changed
                case .invalidAddress, .unavailable: throw GoogleDriveFailure.serviceUnavailable
                }
            }
        }
        let reading: Set<Int>
        if readsResumableHeaders {
            reading = [200, 201, 308, 403]
        } else {
            reading = Set(200...299).union([400, 401, 402, 403])
        }
        do {
            let isUploadPayload = readsResumableHeaders
                || request.httpMethod == "PUT"
                || (request.httpMethod == "POST" && request.url?.path.hasPrefix("/upload/") == true)
            let client = isUploadPayload ? streaming : transport
            let reply = try await client.send(request, reading: reading, limit: limit, headers: headers)
            let body: Data
            if readsResumableHeaders {
                if [200, 201, 308].contains(reply.status) {
                    body = reply.body
                } else if reply.status == 403 && isDriveAPI(request.url) {
                    body = reply.body.count <= min(limit, maximumErrorBytes) ? reply.body : Data()
                } else {
                    body = Data()
                }
                return .init(
                    status: reply.status,
                    body: body,
                    location: reply.headers["Location"],
                    range: reply.headers["Range"],
                    retryAfter: reply.headers["Retry-After"]
                )
            }
            if (200...299).contains(reply.status) {
                return .init(status: reply.status, body: reply.body)
            }
            if (400...403).contains(reply.status) && isAuthorizationExchange(request)
                || reply.status == 403 && isDriveAPI(request.url) {
                body = reply.body.count <= maximumErrorBytes ? reply.body : Data()
            } else {
                body = Data()
            }
            return .init(status: reply.status, body: body, retryAfter: reply.headers["Retry-After"])
        } catch let failure as BoundedProviderHTTPS.Failure {
            switch failure {
            case .responseLimit: throw GoogleDriveFailure.responseLimit
            case .unexpectedReply: throw GoogleDriveFailure.changed
            case .invalidAddress, .unavailable: throw GoogleDriveFailure.serviceUnavailable
            }
        }
    }

    private static func isDriveAPI(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https", url.host == "www.googleapis.com" else { return false }
        return url.path.hasPrefix("/drive/v3/") || url.path.hasPrefix("/upload/drive/v3/")
    }

    private static func isAuthorizationExchange(_ request: URLRequest) -> Bool {
        request.httpMethod == "POST" && request.url?.absoluteString == "https://oauth2.googleapis.com/token"
    }

    private static func authorizationFailure(_ response: Response) -> GoogleDriveFailure {
        struct ErrorBody: Decodable {
            let error: String
            let error_description: String?
        }
        guard (400...403).contains(response.status), response.body.count <= maximumErrorBytes,
              let failure = try? JSONDecoder().decode(ErrorBody.self, from: response.body) else {
            return .authorizationExchangeUnavailable
        }
        switch failure.error {
        case "invalid_client", "unauthorized_client": return .desktopClientRefused
        case "invalid_grant": return .authorizationCodeRejected
        case "invalid_request":
            let explanation = failure.error_description?.lowercased() ?? ""
            if explanation.contains("client_secret") && (explanation.contains("missing") || explanation.contains("required")) {
                return .desktopClientSecretRequired
            }
            return .authorizationExchangeUnavailable
        default: return .authorizationExchangeUnavailable
        }
    }

    private static func isQuotaResponse(_ body: Data) -> Bool {
        struct FailureEnvelope: Decodable {
            struct Failure: Decodable {
                struct Detail: Decodable { let reason: String }
                let code: Int
                let errors: [Detail]
            }
            let error: Failure
        }
        guard body.count <= maximumErrorBytes,
              let failure = try? JSONDecoder().decode(FailureEnvelope.self, from: body).error,
              failure.code == 403, !failure.errors.isEmpty else { return false }
        return failure.errors.allSatisfy { $0.reason == "rateLimitExceeded" || $0.reason == "userRateLimitExceeded" }
    }
}
