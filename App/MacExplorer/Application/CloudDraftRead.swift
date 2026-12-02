import FileOperations
import Foundation

/// Relay one editor read through the browser's ordinary Stop and visit owner.
@MainActor struct CloudDraftRead {
    let id = UUID()
    let drain: Task<Void, Never>
    private let worker: Task<TextDocumentValue, Error>

    init(_ read: @escaping @MainActor () async throws -> TextDocumentValue) {
        let worker = Task { try await read() }
        self.worker = worker
        drain = Task {
            await withTaskCancellationHandler { _ = await worker.result } onCancel: { worker.cancel() }
        }
    }

    func result() async throws -> TextDocumentValue {
        try await withTaskCancellationHandler {
            let value = try await worker.value
            try Task.checkCancellation()
            return value
        } onCancel: { worker.cancel() }
    }
}
