import FileOperations
import Foundation

/// Outcome of submitting a custodied provider write request.
enum ProviderWriteSubmission<Acknowledged: Sendable>: Sendable {
    case acknowledged(Acknowledged)
    case declined
    case uncertain
}

/// Settled outcome of a custodied provider write executed through `ProviderIntentJournal`.
enum ProviderWriteSettlement<Verified: Sendable, Intent: PrivateProviderIntent>: Sendable {
    case verified(Verified, localRecordRetained: Bool)
    case declined(localRecordRetained: Bool)
    case notSubmitted(localRecordRetained: Bool)
    case needsReview(Intent)
}

/// Reusable typed wrapper over `PrivateProviderIntents` that centralizes error
/// translation, detached settled-record retirement, custodied write submission,
/// focus-independent post-acknowledgment verification, and cold Activity readback.
struct ProviderIntentJournal<Intent: PrivateProviderIntent, Failure: Error & Sendable>: Sendable {
    typealias Reservation = ProviderRecordReservation<Intent>

    let stateDirectory: URL
    private let store: PrivateProviderIntents<Intent>
    private let overlapping: Failure
    private let capacityReached: Failure
    private let unavailable: Failure

    init(
        stateDirectory: URL,
        namespace: PrivateProviderRecords.Namespace,
        overlapping: Failure,
        capacityReached: Failure? = nil,
        unavailable: Failure
    ) {
        self.stateDirectory = stateDirectory
        self.store = PrivateProviderIntents(stateDirectory: stateDirectory, namespace: namespace)
        self.overlapping = overlapping
        self.capacityReached = capacityReached ?? unavailable
        self.unavailable = unavailable
    }

    func access<Value: Sendable>(_ work: () async throws -> Value) async throws -> Value {
        do { return try await work() }
        catch is CancellationError { throw CancellationError() }
        catch PrivateProviderIntentFailure.overlapping { throw overlapping }
        catch PrivateProviderIntentFailure.capacityReached { throw capacityReached }
        catch let failure as Failure { throw failure }
        catch { throw unavailable }
    }

    func add(
        _ intent: Intent,
        conflictsWith: (@Sendable (Intent, Intent) -> Bool)? = nil
    ) async throws -> Reservation {
        try await access {
            if let conflictsWith {
                return try await store.add(intent, conflictsWith: conflictsWith)
            }
            return try await store.add(intent)
        }
    }

    func pending(account: Data, allowingMissingState: Bool = true) async throws -> [Intent] {
        try await access { try await store.pending(account: account, allowingMissingState: allowingMissingState) }
    }

    func pendingWithCapacity(
        account: Data,
        allowingMissingState: Bool = true
    ) async throws -> (entries: [Intent], isAtCapacity: Bool) {
        try await access {
            try await store.pendingWithCapacity(account: account, allowingMissingState: allowingMissingState)
        }
    }

    func contains(
        account: Data,
        matching predicate: @escaping @Sendable (Intent) -> Bool
    ) async throws -> Bool {
        try await access { try await store.contains(account: account, matching: predicate) }
    }

    func requireAvailableCapacity() async throws {
        try await access { try await store.requireAvailableCapacity() }
    }

    func reserve(_ intent: Intent) async throws -> Reservation {
        try await access { try await store.reserve(intent) }
    }

    func revalidate(_ held: Reservation) async throws {
        try await access { try await store.revalidate(held) }
    }

    func withReservedDirectory<Value: Sendable>(
        _ held: Reservation,
        _ work: @escaping @Sendable (DirectoryAnchor) throws -> Value
    ) async throws -> Value {
        try await access { try await store.withReservedDirectory(held, work) }
    }

    func retire(_ held: Reservation) async throws {
        try await access { try await store.retire(held) }
    }

    /// Retires a settled reservation on an unstructured utility task so caller
    /// cancellation cannot abort deleting a confirmed local intent record.
    func retireSettled(_ held: Reservation) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await retire(held); return true }
            catch { return false }
        }.value
    }

    /// Executes a custodied provider write:
    /// 1. Confirms live custody before creating the private intent record.
    /// 2. Runs preflight checks while holding the record lock, revalidating both
    ///    record and custody before submission; retires the record on preflight loss.
    /// 3. Submits the mutation. On acknowledgment, verifies settlement independent
    ///    of pane focus; on uncertain or post-submission failure, retains the local
    ///    record on disk for cold Activity readback without replaying the write.
    func executeCustodiedWrite<Acknowledged: Sendable, Verified: Sendable>(
        _ intent: Intent,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        preflight: @escaping @Sendable (Reservation) async throws -> Void = { _ in },
        submit: @escaping @Sendable (Reservation) async throws -> ProviderWriteSubmission<Acknowledged>,
        verify: @escaping @Sendable (Reservation, Acknowledged) async throws -> Verified?
    ) async throws -> ProviderWriteSettlement<Verified, Intent> {
        guard await current() else { return .notSubmitted(localRecordRetained: false) }
        let held = try await add(intent)
        defer { withExtendedLifetime(held) {} }
        do {
            try await preflight(held)
            try await revalidate(held)
            guard await current() else {
                return .notSubmitted(localRecordRetained: !(await retireSettled(held)))
            }
            try Task.checkCancellation()
        } catch is CancellationError {
            return .notSubmitted(localRecordRetained: !(await retireSettled(held)))
        } catch {
            guard await retireSettled(held) else { return .notSubmitted(localRecordRetained: true) }
            throw error
        }
        do {
            switch try await submit(held) {
            case .declined:
                return .declined(localRecordRetained: !(await retireSettled(held)))
            case .uncertain:
                return .needsReview(intent)
            case .acknowledged(let acknowledged):
                try Task.checkCancellation()
                guard let verified = try await verify(held, acknowledged) else {
                    return .needsReview(intent)
                }
                try await revalidate(held)
                try Task.checkCancellation()
                return .verified(verified, localRecordRetained: !(await retireSettled(held)))
            }
        } catch {
            return .needsReview(intent)
        }
    }

    /// Performs cold Activity readback for a previously retained intent without
    /// replaying the original write. Retires the record only when `shouldRetire`
    /// confirms a settled remote state.
    func readBackPending<Observed: Sendable>(
        _ intent: Intent,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        lostCustodyError: any Error,
        observe: @escaping @Sendable (Reservation) async throws -> Observed,
        shouldRetire: @escaping @Sendable (Observed) -> Bool
    ) async throws -> Observed {
        guard await current() else { throw lostCustodyError }
        let held = try await reserve(intent)
        defer { withExtendedLifetime(held) {} }
        let observed = try await observe(held)
        try await revalidate(held)
        guard await current() else { throw lostCustodyError }
        try Task.checkCancellation()
        if shouldRetire(observed) { _ = await retireSettled(held) }
        return observed
    }
}
