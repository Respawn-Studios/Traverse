import ExplorerCore
import Foundation
import Synchronization

/// A server action can separate earlier local operations from subsequent
/// local Undo candidates without changing the journal or granting Undo.
@_spi(ApplicationOwnership)
public struct LocalFileUndoBoundary: Sendable {
    fileprivate let engineID: UUID?
    fileprivate let ordinal: UInt64

    public init(engine: RecoverableFileOperations?) {
        self = engine?.localUndoOrder.capture() ?? .init(engineID: nil, ordinal: 0)
    }

    fileprivate init(engineID: UUID?, ordinal: UInt64) {
        self.engineID = engineID
        self.ordinal = ordinal
    }

    public func permits(_ candidate: OperationRecoveryRecord?, using engine: RecoverableFileOperations?) -> Bool {
        guard let engine, let candidate else { return false }
        return engine.localUndoOrder.isNewer(candidate, than: self)
    }
}

struct LocalUndoCatalogIdentity: Equatable, Sendable {
    let owner: UUID
    let directory: ListedEntryIdentity
    let database: ListedEntryIdentity

    func matches(_ history: SelectionGroupHistoryIdentity) -> Bool {
        history.owner == Data(owner.uuidString.utf8) && directory == history.root.listedIdentity
            && database == history.database.listedIdentity
    }
}

final class LocalUndoOrder: Sendable {
    private struct State: Sendable {
        var ordinal: UInt64?
        var catalog: LocalUndoCatalogIdentity?
        var jobs: [UUID: UInt64] = [:]
    }

    private let id = UUID()
    private let state = Mutex(State())
    private static let capacity = 10_000

    func capture() -> LocalFileUndoBoundary {
        state.withLock { state in
            let current = state.ordinal ?? 0
            state.ordinal = current
            return .init(engineID: id, ordinal: current)
        }
    }

    func record(_ job: UUID, in catalog: LocalUndoCatalogIdentity) {
        state.withLock { state in
            guard let current = state.ordinal, current < UInt64.max else { return }
            if state.catalog != catalog {
                state.catalog = catalog
                state.jobs.removeAll()
            }
            guard state.jobs[job] == nil else { return }
            if state.jobs.count >= Self.capacity {
                state.jobs = state.jobs.filter { current - $0.value < UInt64(Self.capacity / 2) }
            }
            state.jobs[job] = current + 1
            state.ordinal = current + 1
        }
    }

    func isNewer(_ candidate: OperationRecoveryRecord, than boundary: LocalFileUndoBoundary) -> Bool {
        guard boundary.engineID == id, let catalog = candidate.localUndoCatalog else { return false }
        return state.withLock { $0.catalog == catalog && ($0.jobs[candidate.id] ?? 0) > boundary.ordinal }
    }
}
