import Foundation

/// Session-only FIFO admission, explicit waiting priority and advancement. The application owns payloads,
/// access leases, workers and results. Callers serialize access to this value;
/// no filesystem work or native presentation happens inside its transitions.
public struct SerialTransferQueue: Sendable {
    public enum WaitingPhase: Equatable, Sendable { case preparing, ready }

    public struct WaitingJob: Equatable, Sendable {
        public let id: UUID
        public fileprivate(set) var phase: WaitingPhase
    }

    public struct ActiveJob: Equatable, Sendable {
        public let id: UUID
        public fileprivate(set) var stopRequested: Bool
    }

    /// A clean terminal outcome permits advancement. Stopped or unresolved work
    /// pauses later jobs until the user explicitly resumes the queue.
    public enum Disposition: Equatable, Sendable { case succeeded, completedWithIssues, cancelled, needsReview }

    public struct State: Equatable, Sendable {
        public let active: ActiveJob?
        public let waiting: [WaitingJob]
        public let isPaused: Bool
        public let outstandingCount: Int
        public let canReserve: Bool
    }

    public let maximumOutstandingJobs: Int
    private var active: ActiveJob?
    private var waiting: [WaitingJob] = []
    private var isPaused = false

    public init(maximumOutstandingJobs: Int = 16) {
        precondition(maximumOutstandingJobs > 0)
        self.maximumOutstandingJobs = maximumOutstandingJobs
    }

    public var snapshot: State {
        let count = waiting.count + (active == nil ? 0 : 1)
        return State(active: active, waiting: waiting, isPaused: isPaused,
                     outstandingCount: count, canReserve: count < maximumOutstandingJobs)
    }

    /// Reserve before asynchronous observation, preserving gesture order even
    /// when a later admission finishes preparation sooner. IDs must be fresh.
    @discardableResult
    public mutating func reserve(_ id: UUID) -> Bool {
        guard snapshot.canReserve, active?.id != id, !waiting.contains(where: { $0.id == id }) else { return false }
        waiting.append(WaitingJob(id: id, phase: .preparing))
        return true
    }

    @discardableResult
    public mutating func markReady(_ id: UUID) -> Bool {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return false }
        waiting[index].phase = .ready
        return true
    }

    /// A removed admission rejects late observation completion. Active work
    /// requires Stop and worker drain, and cannot be canceled through this API.
    @discardableResult
    public mutating func cancelWaiting(_ id: UUID) -> Bool {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return false }
        waiting.remove(at: index)
        return true
    }

    /// One explicit priority step over the exact displayed waiting order.
    /// Preparation, active ownership and pause/review state remain unchanged.
    @discardableResult
    public mutating func moveWaiting(_ id: UUID, offset: Int, expectedOrder: [UUID]) -> Bool {
        moveWaiting([id], offset: offset, expectedOrder: expectedOrder)
    }

    /// Move each selected block one position while keeping both relative orders.
    @discardableResult
    public mutating func moveWaiting(_ ids: [UUID], offset: Int, expectedOrder: [UUID]) -> Bool {
        let selected = Set(ids)
        guard offset == -1 || offset == 1, !ids.isEmpty, expectedOrder == waiting.map(\.id),
              expectedOrder.filter(selected.contains) == ids else { return false }
        let indices = offset < 0 ? Array(waiting.indices.dropFirst()) : Array(waiting.indices.dropLast().reversed())
        var moved = false
        for index in indices where selected.contains(waiting[index].id) && !selected.contains(waiting[index + offset].id) {
            waiting.swapAt(index, index + offset)
            moved = true
        }
        return moved
    }

    /// Promote the selected waiting jobs to the front of the queue while preserving
    /// their relative order and keeping active/paused state unchanged.
    @discardableResult
    public mutating func moveWaitingToFront(_ ids: [UUID], expectedOrder: [UUID]) -> Bool {
        let selected = Set(ids)
        guard !ids.isEmpty, expectedOrder == waiting.map(\.id),
              expectedOrder.filter(selected.contains) == ids else { return false }
        let promoted = waiting.filter { selected.contains($0.id) }
        let remaining = waiting.filter { !selected.contains($0.id) }
        let reordered = promoted + remaining
        guard reordered != waiting else { return false }
        waiting = reordered
        return true
    }

    public mutating func startNext() -> UUID? {
        guard active == nil, !isPaused, let head = waiting.first, head.phase == .ready else { return nil }
        waiting.removeFirst()
        active = ActiveJob(id: head.id, stopRequested: false)
        return head.id
    }

    /// Pause before requesting cancellation of the application-owned task. A
    /// successful safe-step completion after Stop must not start another job.
    @discardableResult
    public mutating func requestStop(_ id: UUID) -> Bool {
        guard active?.id == id, active?.stopRequested == false else { return false }
        isPaused = true
        active?.stopRequested = true
        return true
    }

    /// Call only after the matching worker has returned, including its unwind.
    /// Terminal progress by itself does not establish that drain boundary.
    @discardableResult
    public mutating func finish(_ id: UUID, disposition: Disposition) -> Bool {
        guard active?.id == id else { return false }
        active = nil
        if disposition == .cancelled || disposition == .needsReview { isPaused = true }
        return true
    }

    public mutating func pause() { isPaused = true }

    @discardableResult
    public mutating func resume() -> Bool {
        guard active?.stopRequested != true else { return false }
        isPaused = false
        return true
    }
}
