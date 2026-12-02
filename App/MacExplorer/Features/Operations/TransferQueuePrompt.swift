import AppKit

/// An owned operation sheet ends exactly once on response, cancellation or
/// parent close. Unrelated sheets are never dismissed or treated as consent.
@MainActor
final class OperationWindowPrompt {
    private weak var window: NSWindow?
    private var alert: NSAlert?
    private var token: UUID?
    private var continuation: CheckedContinuation<NSApplication.ModalResponse, Never>?
    private var closeObservation: BrowserNotificationObservation?

    func present(_ alert: NSAlert, in window: NSWindow) async throws -> NSApplication.ModalResponse {
        guard token == nil else { return .abort }
        let id = UUID()
        self.window = window
        token = id
        closeObservation = BrowserNotificationObservation(name: NSWindow.willCloseNotification, object: window) { [weak self] _ in
            // The notification is delivered on the main queue. Retire a waiting
            // presentation before AppKit removes the unrelated attached sheet.
            MainActor.assumeIsolated {
                guard let self, self.token == id else { return }
                if self.continuation == nil { self.finish(token: id, response: .abort) }
                else { Task { @MainActor [weak self] in self?.cancel(token: id) } }
            }
        }
        defer { finish(token: id, response: .abort) }
        return try await withTaskCancellationHandler {
            while token == id, window.attachedSheet != nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            try Task.checkCancellation()
            guard token == id else { return .abort }
            return await withCheckedContinuation { continuation in
                self.alert = alert
                self.continuation = continuation
                alert.beginSheetModal(for: window) { [weak self] response in
                    self?.finish(token: id, response: response)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(token: id) }
        }
    }

    func cancel() {
        guard let token else { return }
        cancel(token: token)
    }

    private func cancel(token: UUID) {
        guard self.token == token else { return }
        if let window, let alert, window.attachedSheet === alert.window {
            window.endSheet(alert.window, returnCode: .abort)
        }
        finish(token: token, response: .abort)
    }

    private func finish(token: UUID, response: NSApplication.ModalResponse) {
        guard self.token == token else { return }
        let continuation = continuation
        self.token = nil; self.continuation = nil; alert = nil; window = nil; closeObservation = nil
        continuation?.resume(returning: response)
    }
}

typealias TransferQueuePrompt = OperationWindowPrompt
