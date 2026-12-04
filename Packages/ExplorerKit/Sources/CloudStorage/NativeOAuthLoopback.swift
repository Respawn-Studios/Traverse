import Foundation
import Network

protocol NativeOAuthLoopbackRequest: Sendable {
    associatedtype Callback: Sendable
    var redirectURL: URL { get }
    var authorizationURL: URL { get }
    func parseCallback(_ url: URL) throws -> Callback
    func isTerminalCallbackError(_ error: Error) -> Bool
}

enum NativeOAuthLoopbackFailure: Error, Equatable { case expired, unavailable, browserUnavailable }

func receiveNativeOAuthReturn<Request: NativeOAuthLoopbackRequest>(
    openBrowser: @MainActor @Sendable (URL) -> Bool, makeRequest: (UInt16) throws -> Request
) async throws -> (Request, Request.Callback) {
    guard let server = try? NativeOAuthLoopback<Request>() else { throw NativeOAuthLoopbackFailure.unavailable }
    defer { server.cancel() }
    return try await withTaskCancellationHandler {
        let port = try await server.start()
        let request = try makeRequest(port)
        try await server.expect(request)
        try Task.checkCancellation()
        guard await openBrowser(request.authorizationURL) else { throw NativeOAuthLoopbackFailure.browserUnavailable }
        let callback = try await server.result()
        try Task.checkCancellation()
        return (request, callback)
    } onCancel: { server.cancel() }
}

/// Listener, connection handlers, framing buffers and continuations have one
/// serial queue owner. The async entry points always enqueue before access.
private final class NativeOAuthLoopback<Request: NativeOAuthLoopbackRequest>: @unchecked Sendable {
    private let queue = DispatchQueue(label: "Traverse.NativeOAuth.Loopback", qos: .userInitiated)
    private let listener: NWListener
    private var startWaiter: CheckedContinuation<UInt16, Error>?
    private var resultWaiter: CheckedContinuation<Request.Callback, Error>?
    private var expected: Request?
    private var acceptedConnections: [ObjectIdentifier: NWConnection] = [:]
    private var handledConnections = 0
    private var resultValue: Result<Request.Callback, Error>?
    private var sendingResult = false

    init() throws {
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard self.resultValue == nil else { continuation.resume(throwing: CancellationError()); return }
                self.startWaiter = continuation
                self.listener.stateUpdateHandler = { [weak self] state in self?.report(state) }
                self.listener.newConnectionHandler = { [weak self] connection in self?.receive(connection) }
                self.listener.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + 120) { [weak self] in
                    self?.finish(.failure(NativeOAuthLoopbackFailure.expired))
                }
            }
        }
    }

    func expect(_ request: Request) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                guard self.resultValue == nil else { continuation.resume(throwing: CancellationError()); return }
                self.expected = request
                continuation.resume()
            }
        }
    }

    func result() async throws -> Request.Callback {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let value = self.resultValue { continuation.resume(with: value) }
                else { self.resultWaiter = continuation }
            }
        }
    }

    func cancel() { queue.async { self.finish(.failure(CancellationError())) } }

    private func report(_ state: NWListener.State) {
        switch state {
        case .ready:
            guard let port = listener.port?.rawValue, port > 0 else {
                finish(.failure(NativeOAuthLoopbackFailure.unavailable)); return
            }
            startWaiter?.resume(returning: port)
            startWaiter = nil
        case .failed, .cancelled:
            finish(.failure(NativeOAuthLoopbackFailure.unavailable))
        default: break
        }
    }

    private func receive(_ connection: NWConnection) {
        guard expected != nil, resultValue == nil, !sendingResult,
              handledConnections < 12, acceptedConnections.count < 4 else {
            connection.cancel()
            return
        }
        handledConnections += 1
        let id = ObjectIdentifier(connection)
        acceptedConnections[id] = connection
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak connection] in
            guard let connection else { return }
            self?.close(connection)
        }
        read(connection, accumulated: Data())
    }

    private func read(_ connection: NWConnection, accumulated: Data) {
        let remaining = 8_192 - accumulated.count
        guard remaining > 0 else { close(connection); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self, weak connection] data, _, complete, error in
            guard let self, let connection,
                  self.acceptedConnections[ObjectIdentifier(connection)] != nil else { return }
            guard self.resultValue == nil, !self.sendingResult, error == nil, let data, !data.isEmpty else {
                self.close(connection); return
            }
            let buffer = accumulated + data
            if let boundary = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.handle(connection, header: buffer[..<boundary.lowerBound], hasBody: boundary.upperBound < buffer.endIndex)
            } else if complete {
                self.close(connection)
            } else {
                self.read(connection, accumulated: buffer)
            }
        }
    }

    private func handle(_ connection: NWConnection, header: Data, hasBody: Bool) {
        guard let expected, !hasBody,
              let url = Self.requestURL(header: header, returningTo: expected.redirectURL) else { reply(connection, accepted: nil); return }
        do {
            try reply(connection, accepted: .success(expected.parseCallback(url)))
        } catch {
            reply(connection, accepted: expected.isTerminalCallbackError(error) ? .failure(error) : nil)
        }
    }

    private static func requestURL(header: Data, returningTo redirect: URL) -> URL? {
        guard let parts = URLComponents(url: redirect, resolvingAgainstBaseURL: false),
              parts.scheme == "http", parts.host == "127.0.0.1", let port = parts.port,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              let text = String(data: header, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        guard let request = lines.first else { return nil }
        let bits = request.split(separator: " ", omittingEmptySubsequences: false)
        guard bits.count == 3, bits[0] == "GET", bits[2] == "HTTP/1.1",
              bits[1].hasPrefix(parts.percentEncodedPath + "?") else { return nil }
        let fields = lines.dropFirst().compactMap { line -> (String, String)? in
            let pieces = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return nil }
            return (pieces[0].lowercased(), pieces[1].trimmingCharacters(in: .whitespaces))
        }
        guard fields.count == lines.count - 1,
              fields.filter({ $0.0 == "host" }).map(\.1) == ["127.0.0.1:\(port)"],
              !fields.contains(where: { $0.0 == "transfer-encoding" || ($0.0 == "content-length" && $0.1 != "0") }) else { return nil }
        return URL(string: "http://127.0.0.1:\(port)" + bits[1])
    }

    private func reply(_ connection: NWConnection, accepted: Result<Request.Callback, Error>?) {
        sendingResult = accepted != nil
        let status = accepted == nil ? "400 Bad Request" : "200 OK"
        let body = accepted == nil ? "This return could not be accepted." : "Return to Traverse to continue."
        let headers = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((headers + body).utf8), completion: .contentProcessed { [weak self, weak connection] _ in
            if let connection { self?.close(connection) }
            if let accepted { self?.finish(accepted) }
        })
    }

    private func close(_ connection: NWConnection) {
        acceptedConnections.removeValue(forKey: ObjectIdentifier(connection))
        connection.cancel()
    }

    private func finish(_ value: Result<Request.Callback, Error>) {
        guard resultValue == nil else { return }
        resultValue = value
        expected = nil
        listener.cancel()
        for connection in acceptedConnections.values { connection.cancel() }
        acceptedConnections.removeAll()
        if let startWaiter {
            switch value {
            case .success: startWaiter.resume(throwing: NativeOAuthLoopbackFailure.unavailable)
            case .failure(let error): startWaiter.resume(throwing: error)
            }
        }
        startWaiter = nil
        resultWaiter?.resume(with: value)
        resultWaiter = nil
    }
}
