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
    private let delegateHandler: DataDelegate

    init(resourceTimeout: TimeInterval = 25) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = resourceTimeout
        config.httpAdditionalHeaders = ["User-Agent": "Traverse"]
        let handler = DataDelegate()
        delegateHandler = handler
        session = URLSession(configuration: config, delegate: handler, delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int,
              headers: [String] = [], observingHeaderNames: Bool = false,
              delegate: (any URLSessionTaskDelegate)? = nil) async throws -> Reply {
        try Task.checkCancellation()
        guard let url = request.url, url.scheme == "https" else { throw Failure.invalidAddress }
        let task = session.dataTask(with: request)
        if let delegate { task.delegate = delegate }
        let taskID = task.taskIdentifier
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegateHandler.registerBuffered(
                    taskID: taskID,
                    expectedURL: url,
                    statuses: statuses,
                    limit: limit,
                    headers: headers,
                    observingHeaderNames: observingHeaderNames,
                    continuation: continuation
                )
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func receive(_ request: URLRequest, exactly length: Int, chunkBytes: Int, headers: [String],
                 verify: (Reply) throws -> Void, consume: (Data, Int) async throws -> Void) async throws {
        guard length > 0, (1...length).contains(chunkBytes) else { throw Failure.responseLimit }
        try Task.checkCancellation()
        guard let url = request.url, url.scheme == "https" else { throw Failure.invalidAddress }

        let task = session.dataTask(with: request)
        let taskID = task.taskIdentifier
        let (head, stream) = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegateHandler.registerStreamed(
                    taskID: taskID,
                    expectedURL: url,
                    expectedLength: length,
                    headers: headers,
                    headContinuation: continuation
                )
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }

        do {
            try verify(head)
            var buffer = Data()
            buffer.reserveCapacity(chunkBytes)
            var offset = 0
            for try await piece in stream {
                try Task.checkCancellation()
                guard offset + buffer.count + piece.count <= length else {
                    task.cancel()
                    throw Failure.responseLimit
                }
                buffer.append(piece)
                while buffer.count >= chunkBytes {
                    let slice = buffer.prefix(chunkBytes)
                    try await consume(Data(slice), offset)
                    offset += slice.count
                    buffer.removeFirst(slice.count)
                }
            }
            try Task.checkCancellation()
            guard offset + buffer.count == length else { throw Failure.unexpectedReply }
            if !buffer.isEmpty { try await consume(buffer, offset) }
        } catch {
            task.cancel()
            throw error
        }
    }

    private static func normalizedURLMatches(_ actual: URL?, _ expected: URL) -> Bool {
        guard let actual else { return false }
        if actual == expected { return true }
        guard let lhs = URLComponents(url: actual, resolvingAgainstBaseURL: true),
              let rhs = URLComponents(url: expected, resolvingAgainstBaseURL: true) else { return false }
        return lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
            && lhs.host?.lowercased() == rhs.host?.lowercased()
            && lhs.port == rhs.port
            && lhs.percentEncodedPath == rhs.percentEncodedPath
            && lhs.percentEncodedQuery == rhs.percentEncodedQuery
    }

    fileprivate static func buildReply(from http: HTTPURLResponse, expectedURL: URL,
                                       headers: [String], observingHeaderNames: Bool) -> Reply? {
        guard normalizedURLMatches(http.url, expectedURL) else { return nil }
        var values: [String: String] = [:]
        for name in headers { values[name] = http.value(forHTTPHeaderField: name) }
        var reply = Reply(status: http.statusCode, headers: values)
        if observingHeaderNames {
            let fields = http.allHeaderFields
            if fields.count <= maximumHeaderNames {
                let names = fields.keys.compactMap { $0 as? String }
                if names.count == fields.count { reply.observedHeaderNames = checkedHeaderNames(names) }
            }
        }
        return reply
    }

    private final class DataDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private enum State {
            case buffered(BufferedState)
            case streamed(StreamedState)
        }

        private final class BufferedState {
            let expectedURL: URL
            let statuses: Set<Int>
            let limit: Int
            let headers: [String]
            let observingHeaderNames: Bool
            var reply: Reply?
            var shouldReadBody = false
            var continuation: CheckedContinuation<Reply, Error>?
            var failedError: Error?

            init(expectedURL: URL, statuses: Set<Int>, limit: Int, headers: [String],
                 observingHeaderNames: Bool, continuation: CheckedContinuation<Reply, Error>) {
                self.expectedURL = expectedURL
                self.statuses = statuses
                self.limit = limit
                self.headers = headers
                self.observingHeaderNames = observingHeaderNames
                self.continuation = continuation
            }
        }

        private final class StreamedState {
            let expectedURL: URL
            let expectedLength: Int
            let headers: [String]
            var headContinuation: CheckedContinuation<(Reply, AsyncThrowingStream<Data, Error>), Error>?
            var streamContinuation: AsyncThrowingStream<Data, Error>.Continuation?
            var receivedBytes = 0

            init(expectedURL: URL, expectedLength: Int, headers: [String],
                 headContinuation: CheckedContinuation<(Reply, AsyncThrowingStream<Data, Error>), Error>) {
                self.expectedURL = expectedURL
                self.expectedLength = expectedLength
                self.headers = headers
                self.headContinuation = headContinuation
            }
        }

        private let lock = NSLock()
        private var states: [Int: State] = [:]

        func registerBuffered(taskID: Int, expectedURL: URL, statuses: Set<Int>, limit: Int,
                              headers: [String], observingHeaderNames: Bool,
                              continuation: CheckedContinuation<Reply, Error>) {
            lock.lock()
            states[taskID] = .buffered(BufferedState(
                expectedURL: expectedURL, statuses: statuses, limit: limit,
                headers: headers, observingHeaderNames: observingHeaderNames, continuation: continuation
            ))
            lock.unlock()
        }

        func registerStreamed(taskID: Int, expectedURL: URL, expectedLength: Int, headers: [String],
                              headContinuation: CheckedContinuation<(Reply, AsyncThrowingStream<Data, Error>), Error>) {
            lock.lock()
            states[taskID] = .streamed(StreamedState(
                expectedURL: expectedURL, expectedLength: expectedLength,
                headers: headers, headContinuation: headContinuation
            ))
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            lock.lock()
            let state = states[dataTask.taskIdentifier]
            guard let state else {
                lock.unlock()
                completionHandler(.cancel)
                return
            }
            guard let http = response as? HTTPURLResponse else {
                states.removeValue(forKey: dataTask.taskIdentifier)
                switch state {
                case .buffered(let b):
                    let cont = b.continuation; b.continuation = nil
                    lock.unlock()
                    cont?.resume(throwing: Failure.unexpectedReply)
                case .streamed(let s):
                    let cont = s.headContinuation; s.headContinuation = nil
                    lock.unlock()
                    cont?.resume(throwing: Failure.unexpectedReply)
                }
                completionHandler(.cancel)
                return
            }

            switch state {
            case .buffered(let b):
                guard let reply = BoundedProviderHTTPS.buildReply(
                    from: http, expectedURL: b.expectedURL,
                    headers: b.headers, observingHeaderNames: b.observingHeaderNames
                ) else {
                    states.removeValue(forKey: dataTask.taskIdentifier)
                    let cont = b.continuation; b.continuation = nil
                    lock.unlock()
                    cont?.resume(throwing: Failure.unexpectedReply)
                    completionHandler(.cancel)
                    return
                }
                b.reply = reply
                b.shouldReadBody = b.statuses.contains(reply.status)
                if b.shouldReadBody && http.expectedContentLength > Int64(b.limit) {
                    b.failedError = Failure.responseLimit
                    states.removeValue(forKey: dataTask.taskIdentifier)
                    let cont = b.continuation; b.continuation = nil
                    lock.unlock()
                    cont?.resume(throwing: Failure.responseLimit)
                    completionHandler(.cancel)
                    return
                }
                if !b.shouldReadBody {
                    // Status body is not requested (e.g., 302 redirect or 204); allow task to finish cleanly
                    // without discarding the keep-alive connection.
                    lock.unlock()
                    completionHandler(.allow)
                    return
                }
                if http.expectedContentLength > 0 && http.expectedContentLength <= Int64(b.limit) {
                    b.reply?.body.reserveCapacity(Int(http.expectedContentLength))
                }
                lock.unlock()
                completionHandler(.allow)

            case .streamed(let s):
                guard let reply = BoundedProviderHTTPS.buildReply(
                    from: http, expectedURL: s.expectedURL,
                    headers: s.headers, observingHeaderNames: false
                ) else {
                    states.removeValue(forKey: dataTask.taskIdentifier)
                    let cont = s.headContinuation; s.headContinuation = nil
                    lock.unlock()
                    cont?.resume(throwing: Failure.unexpectedReply)
                    completionHandler(.cancel)
                    return
                }
                guard http.expectedContentLength < 0 || http.expectedContentLength == Int64(s.expectedLength) else {
                    states.removeValue(forKey: dataTask.taskIdentifier)
                    let cont = s.headContinuation; s.headContinuation = nil
                    lock.unlock()
                    cont?.resume(throwing: Failure.unexpectedReply)
                    completionHandler(.cancel)
                    return
                }
                var streamCont: AsyncThrowingStream<Data, Error>.Continuation?
                let stream = AsyncThrowingStream<Data, Error> { continuation in
                    streamCont = continuation
                }
                s.streamContinuation = streamCont
                let headCont = s.headContinuation
                s.headContinuation = nil
                lock.unlock()
                headCont?.resume(returning: (reply, stream))
                completionHandler(.allow)
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            guard let state = states[dataTask.taskIdentifier] else {
                lock.unlock()
                return
            }
            switch state {
            case .buffered(let b):
                guard b.shouldReadBody else {
                    lock.unlock()
                    return
                }
                let currentCount = b.reply?.body.count ?? 0
                if currentCount + data.count > b.limit {
                    b.failedError = Failure.responseLimit
                    states.removeValue(forKey: dataTask.taskIdentifier)
                    let cont = b.continuation; b.continuation = nil
                    lock.unlock()
                    dataTask.cancel()
                    cont?.resume(throwing: Failure.responseLimit)
                    return
                }
                b.reply?.body.append(data)
                lock.unlock()

            case .streamed(let s):
                s.receivedBytes += data.count
                if s.receivedBytes > s.expectedLength {
                    states.removeValue(forKey: dataTask.taskIdentifier)
                    let sc = s.streamContinuation; s.streamContinuation = nil
                    lock.unlock()
                    dataTask.cancel()
                    sc?.finish(throwing: Failure.responseLimit)
                    return
                }
                let sc = s.streamContinuation
                lock.unlock()
                sc?.yield(data)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            guard let state = states.removeValue(forKey: task.taskIdentifier) else {
                lock.unlock()
                return
            }
            switch state {
            case .buffered(let b):
                let cont = b.continuation; b.continuation = nil
                let reply = b.reply
                let failed = b.failedError
                lock.unlock()
                if let failed {
                    cont?.resume(throwing: failed)
                } else if let error {
                    if (error as? URLError)?.code == .cancelled {
                        cont?.resume(throwing: CancellationError())
                    } else {
                        cont?.resume(throwing: Failure.unavailable)
                    }
                } else if let reply {
                    cont?.resume(returning: reply)
                } else {
                    cont?.resume(throwing: Failure.unexpectedReply)
                }

            case .streamed(let s):
                let headCont = s.headContinuation; s.headContinuation = nil
                let sc = s.streamContinuation; s.streamContinuation = nil
                lock.unlock()
                if let error {
                    let mapped: Error = (error as? URLError)?.code == .cancelled ? CancellationError() : Failure.unavailable
                    headCont?.resume(throwing: mapped)
                    sc?.finish(throwing: mapped)
                } else {
                    headCont?.resume(throwing: Failure.unexpectedReply)
                    sc?.finish()
                }
            }
        }
    }
}
