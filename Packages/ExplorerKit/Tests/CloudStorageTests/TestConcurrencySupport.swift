import Synchronization

/// Reference-type Sendable box around `Synchronization.Mutex` so Swift 6.2/6.3
/// region-based isolation allows sharing across Task and @MainActor closures.
final class LockedBox<Value: Sendable>: Sendable {
    private let mutex: Mutex<Value>
    init(_ value: Value) { mutex = Mutex(value) }
    func withLock<Result: Sendable>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        try mutex.withLock { value in try body(&value) }
    }
}
