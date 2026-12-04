import Foundation

/// A private cookie-free HTTP session with redirect refusal and bounded
/// response bytes. Each provider still chooses its endpoints and fields.
final class BoundedProviderHTTPS: Sendable {
    enum Failure: Error { case invalidAddress, unexpectedReply, responseLimit, unavailable }

    struct Reply: Sendable {
        let status: Int
        let headers: [String: String]
        var body = Data()
        var observedHeaderNames: Set<String>? = nil
    }

    private static let maximumHeaderNames = 96
    private static let headerPunctuation = Set("!#$%&'*+-.^_`|~".utf8)
    static func checkedHeaderNames(_ offered: [String]) -> Set<String>? {
        guard offered.count <= maximumHeaderNames else { return nil }
        var names = Set<String>()
        for name in offered {
            guard (1...128).contains(name.utf8.count), name.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || headerPunctuation.contains($0)
            }), names.insert(name.lowercased()).inserted else { return nil }
        }
        return names
    }

    private let session: URLSession

    init(resourceTimeout: TimeInterval = 25) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = resourceTimeout
        config.httpAdditionalHeaders = ["User-Agent": "Traverse"]
        session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int,
              headers: [String] = [], observingHeaderNames: Bool = false,
              delegate: (any URLSessionTaskDelegate)? = nil) async throws -> Reply {
        try await readResponse(request, headers: headers, observingHeaderNames: observingHeaderNames,
                               delegate: delegate) { stream, head, offeredLength in
            var reply = head
            if statuses.contains(reply.status) {
                guard offeredLength <= Int64(limit) else { throw Failure.responseLimit }
                for try await byte in stream {
                    try Task.checkCancellation()
                    guard reply.body.count < limit else { throw Failure.responseLimit }
                    reply.body.append(byte)
                }
            }
            return reply
        }
    }

    func receive(_ request: URLRequest, exactly length: Int, chunkBytes: Int, headers: [String],
                 verify: (Reply) throws -> Void, consume: (Data, Int) async throws -> Void) async throws {
        guard length > 0, (1...length).contains(chunkBytes) else { throw Failure.responseLimit }
        try await readResponse(request, headers: headers) { stream, head, offeredLength in
            try verify(head)
            guard offeredLength < 0 || offeredLength == Int64(length) else { throw Failure.unexpectedReply }
            var chunk = Data(), offset = 0
            chunk.reserveCapacity(chunkBytes)
            for try await byte in stream {
                if chunk.isEmpty { try Task.checkCancellation() }
                guard chunk.count < length - offset else { throw Failure.responseLimit }
                chunk.append(byte)
                if chunk.count == chunkBytes {
                    try await consume(chunk, offset)
                    offset += chunk.count
                    chunk.removeAll(keepingCapacity: true)
                }
            }
            guard chunk.count == length - offset else { throw Failure.unexpectedReply }
            if !chunk.isEmpty { try await consume(chunk, offset) }
        }
    }

    private func readResponse<Value: Sendable>(_ request: URLRequest, headers: [String], observingHeaderNames: Bool = false,
        delegate: (any URLSessionTaskDelegate)? = nil,
        read: (URLSession.AsyncBytes, Reply, Int64) async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard request.url?.scheme == "https" else { throw Failure.invalidAddress }
        do {
            let (stream, response) = try await session.bytes(for: request, delegate: delegate)
            defer { stream.task.cancel() }
            guard let http = response as? HTTPURLResponse, http.url == request.url else {
                throw Failure.unexpectedReply
            }
            var values: [String: String] = [:]
            for name in headers { values[name] = http.value(forHTTPHeaderField: name) }
            var reply = Reply(status: http.statusCode, headers: values)
            if observingHeaderNames {
                let fields = http.allHeaderFields
                if fields.count <= Self.maximumHeaderNames {
                    let names = fields.keys.compactMap { $0 as? String }
                    if names.count == fields.count { reply.observedHeaderNames = Self.checkedHeaderNames(names) }
                }
            }
            let value = try await read(stream, reply, http.expectedContentLength)
            try Task.checkCancellation()
            return value
        } catch is URLError {
            try Task.checkCancellation()
            throw Failure.unavailable
        }
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}
