import Foundation

/// Single-flight work slot and generation tracker shared by cloud session actors.
///
/// All mutating methods are synchronous so actors never hold `self` inout across
/// an `await` boundary under Swift 6 strict concurrency.
struct ProviderSessionSlot: Sendable {
    struct Active: Sendable {
        let id: UUID
        let cancel: @Sendable () -> Void
        let drain: @Sendable () async -> Void
    }

    struct Lease<Value: Sendable>: Sendable {
        let id: UUID
        let expectedGeneration: UUID
        let task: Task<Value, any Error>
    }

    private(set) var generation = UUID()
    private var active: Active?

    var isBusy: Bool { active != nil }
    var activeID: UUID? { active?.id }

    mutating func advanceGeneration() {
        generation = UUID()
    }

    mutating func start<Value: Sendable>(
        busyError: any Error,
        _ work: @escaping @Sendable () async throws -> Value
    ) throws -> Lease<Value> {
        try Task.checkCancellation()
        guard active == nil else { throw busyError }
        let id = UUID()
        let expectedGeneration = generation
        let task = Task { try await work() }
        active = Active(id: id, cancel: { task.cancel() }, drain: { _ = await task.result })
        return Lease(id: id, expectedGeneration: expectedGeneration, task: task)
    }

    mutating func finish(id: UUID) {
        if active?.id == id { active = nil }
    }

    /// Rotates generation, cancels any in-flight task, and returns its drain handle.
    /// Callers await `stopping?.drain()` and then call `finishDrain(stopping)`.
    mutating func invalidate() -> Active? {
        generation = UUID()
        let stopping = active
        stopping?.cancel()
        return stopping
    }

    mutating func finishDrain(_ stopping: Active?) {
        if let stopping, active?.id == stopping.id { active = nil }
    }

    static func awaitTask<Value: Sendable>(
        _ task: Task<Value, any Error>,
        deliveringSettlement: Bool = false
    ) async throws -> Value {
        try await withTaskCancellationHandler {
            let value = try await task.value
            if !deliveringSettlement { try Task.checkCancellation() }
            return value
        } onCancel: {
            task.cancel()
        }
    }
}
