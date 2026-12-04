import Foundation

/// Relay one editor request through the browser's ordinary Stop and visit owner.
@MainActor struct CloudDraftRead<Value: Sendable> {
    let id = UUID()
    let drain: Task<Void, Never>
    private let worker: Task<Value, Error>

    init(_ read: @escaping @MainActor () async throws -> Value) {
        let worker = Task { try await read() }
        self.worker = worker
        drain = Task {
            await withTaskCancellationHandler { _ = await worker.result } onCancel: { worker.cancel() }
        }
    }

    func result(deliveringSettlement: Bool = false) async throws -> Value {
        try await withTaskCancellationHandler {
            let value = try await worker.value
            if !deliveringSettlement { try Task.checkCancellation() }
            return value
        } onCancel: { worker.cancel() }
    }
}
