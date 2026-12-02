import AppKit
import AuthenticationServices

/// Owns exactly one system browser consent and drains its callback on Stop.
@MainActor final class NativeBrowserApproval: NSObject, ASWebAuthenticationPresentationContextProviding {
    enum Failure: Error, Equatable, Sendable { case denied, unavailable }

    private struct Request {
        let id: UUID
        let session: ASWebAuthenticationSession
        let completion: CheckedContinuation<URL, Error>
    }

    private weak var window: NSWindow?
    private var request: Request?
    var isPending: Bool { request != nil }

    func authorize(_ url: URL, callbackScheme: String, in window: NSWindow) async throws -> URL {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { completion in
                guard request == nil, !Task.isCancelled else {
                    completion.resume(throwing: CancellationError())
                    return
                }
                self.window = window
                let callback = Self.completionHandler { [weak self] result in
                    self?.finish(id, with: result.mapError { $0 as Error })
                }
                let session = ASWebAuthenticationSession(url: url, callback: .customScheme(callbackScheme), completionHandler: callback)
                session.presentationContextProvider = self
                request = .init(id: id, session: session, completion: completion)
                if !session.start() { finish(id, with: .failure(Failure.unavailable)) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
    }

    /// AuthenticationServices can deliver completion off-main. The system
    /// callback has no inferred actor isolation; only delivery touches AppKit state.
    nonisolated static func completionHandler(
        delivering resultReceiver: @escaping @MainActor @Sendable (Result<URL, Failure>) -> Void
    ) -> @Sendable (URL?, (any Error)?) -> Void {
        { url, error in
            let result: Result<URL, Failure> = if let url, error == nil { .success(url) }
                else if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { .failure(.denied) }
                else { .failure(.unavailable) }
            Task { @MainActor in resultReceiver(result) }
        }
    }

    func cancel() {
        if let request { cancel(request.id) }
    }

    private func cancel(_ id: UUID) {
        guard let request, request.id == id else { return }
        finish(id, with: .failure(CancellationError()))
        request.session.cancel()
    }

    private func finish(_ id: UUID, with result: Result<URL, Error>) {
        guard let request, request.id == id else { return }
        self.request = nil
        window = nil
        request.completion.resume(with: result)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        window ?? ASPresentationAnchor()
    }
}
