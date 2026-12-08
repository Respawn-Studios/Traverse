import Foundation

/// Session-only consent context for explicitly continuing untouched work. This is
/// not crash recovery and never grants permission to replace a new occupant.
public struct TransferContinuation: Sendable {
    public let id: UUID
    public let previousJobID: UUID
    public let previousRecordID: UUID?
    public let remainingSources: [URL]
    public let destinationDirectory: URL
    public let isMove: Bool
    public let metadataPolicy: TransferMetadataPolicy
    /// Presentation can retire a used token without reopening the original paths.
    @_spi(ApplicationOwnership) public var isUnclaimed: Bool { use.isUnclaimed }
    internal let session: UUID
    internal let units: [ContinuationUnit]
    internal let records: [ContinuationRecord]
    internal let containers: [TransferEntry]
    internal let roots: [UUID: ContinuationRoot]
    internal let use: ContinuationUse
    internal var groupedRecords: [GroupedCopyContinuationRecord] = []
    internal var cloudAccess = OrdinaryCloudAccess(chosenCloudRoots: [])
}

internal struct ContinuationRoot: Sendable {
    let id: UUID
    let source: URL
}

internal struct ContinuationUnit: Sendable {
    let entry: TransferEntry
    let source: ContinuationGuard
    let destination: ContinuationGuard?
}

internal struct ContinuationGuard: Sendable {
    let tree: VerifiedTree
    let identities: [String: EntrySnapshot]
    static func observe(_ url: URL, cancellation: OperationCancellation, budget: TraversalBudget,
                        cloudAccess: OrdinaryCloudAccess? = nil, copyComparison: CopyComparison? = nil) throws -> Self {
        let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
        try cloudAccess?.requireDirectory(parent)
        return try observe(parent: parent.fd, name: url.lastPathComponent, cancellation: cancellation, budget: budget,
                           ordinarySource: cloudAccess.map { .init(root: url, access: $0) }, copyComparison: copyComparison)
    }
    static func observe(parent: Int32, name: String, cancellation: OperationCancellation,
                        budget: TraversalBudget = TraversalBudget(), nativeRename: NativeRenameSecurityProjection? = nil,
                        ordinarySource: OrdinaryCloudSource? = nil, copyComparison: CopyComparison? = nil) throws -> Self {
        var identities: [String: EntrySnapshot] = [:]
        let tree = try verifiedTree(parent: parent, name: name, cancellation: cancellation, budget: budget, copyComparison: copyComparison,
            nativeRename: nativeRename, ordinarySource: ordinarySource, observedIdentity: { path, snapshot in
                guard identities.count < OperationLimits.maximumNodes, identities[path] == nil else {
                    throw FileOperationFailure.copyMetadataMismatch
                }
                identities[path] = snapshot
            })
        return Self(tree: tree, identities: identities)
    }
    func matches(_ other: Self) -> Bool {
        tree.matches(other.tree) && identities == other.identities
    }
    /// A rename changes the root's ctime, but must not adopt a substituted descendant.
    func matchesRelocated(_ other: Self) -> Bool {
        tree.matches(other.tree) && matchesRelocatedIdentities(other)
    }
    /// A separately qualified tree transition must still reject substituted
    /// descendants; only the root's rename-induced ctime is allowed to change.
    func matchesRelocatedIdentities(_ other: Self) -> Bool {
        identities.count == other.identities.count && identities.allSatisfy { path, identity in
            guard let actual = other.identities[path] else { return false }
            return path.isEmpty ? identity.sameObject(as: actual) : identity == actual
        }
    }
    /// Merge expansion may narrow a previously skipped folder. Bind the child
    /// observation to the original exact snapshots, including every ctime. Full
    /// ancestor guards are validated on both sides of these admission scans.
    func projecting(_ relative: String, onto observation: Self, failure: FileOperationFailure) throws -> Self {
        if relative.isEmpty {
            guard matches(observation) else { throw failure }
            return self
        }
        let projected = Dictionary(uniqueKeysWithValues: identities.compactMap { path, identity in
            path == relative || path.hasPrefix(relative + "/")
                ? (path == relative ? "" : String(path.dropFirst(relative.count + 1)), identity) : nil
        })
        guard !projected.isEmpty, projected == observation.identities else { throw failure }
        return Self(tree: observation.tree, identities: projected)
    }
}

internal struct ContinuationRecord: Sendable {
    let id: UUID
    let revision: Int
}

/// Copies of the token and plans prepared from it share one consumption gate.
internal final class ContinuationUse: @unchecked Sendable {
    private enum State { case available, claimed, selectionChanged }
    private let lock = NSLock()
    private var state = State.available
    var isUnclaimed: Bool { lock.withLock { state == .available } }
    var wasRetiredForSelectionChange: Bool { lock.withLock { state == .selectionChanged } }
    func validate() throws {
        try lock.withLock { if state != .available { throw FileOperationFailure.invalidRequest } }
    }
    func claim() throws {
        try lock.withLock {
            guard state == .available else { throw FileOperationFailure.invalidRequest }
            state = .claimed
        }
    }
    func retireChangedSelection() {
        lock.withLock { if state == .available { state = .selectionChanged } }
    }
}

extension RecoverableFileOperations {
    /// One durably recorded inverse supersedes the earlier transfer consent,
    /// even if a later inverse stopped or needs review.
    @_spi(ApplicationOwnership)
    public func retireOrdinaryContinuation(_ token: TransferContinuation, afterUndo outcome: RecoverableOperationResult,
        of record: OperationRecoveryRecord) -> Bool {
        guard token.session == continuationSession, record.kind == .ordinary,
              record.operation == "Copy" || record.operation == "Move", outcome.recordID == record.id,
              token.records.contains(where: { $0.id == record.id }),
              outcome.result.items.contains(where: {
                  $0.status == .succeeded && $0.role == .transfer && $0.source != nil && $0.destination != nil
              }) else { return false }
        return (try? token.use.claim()) != nil
    }

    public func prepareContinuation(_ token: TransferContinuation,
        chosenCloudRoots: [URL] = [],
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async throws -> TransferPlan {
        let reporter = OperationProgressReporter(callback: progress)
        let cloud = token.cloudAccess.including(chosenCloudRoots)
        do {
            let plan = try await worker(progress: reporter, preventingMaterialization: true) { cancellation in
                let journal = try token.records.isEmpty && token.groupedRecords.isEmpty ? nil : OperationJournal(self.directory, hooks: self.hooks.journalHooks, cancellation: cancellation)
                try self.validateContinuation(token, journal: journal, cancellation: cancellation, cloudAccess: cloud)
                var conflicts: [TransferConflict] = []
                func visit(_ entry: TransferEntry) throws {
                    if let destination = entry.destinationIdentity {
                        var conflict = TransferConflict(id: entry.id, source: entry.source,
                            destination: entry.destination, canMerge: entry.children != nil)
                        conflict.kind = try TransferConflictKind.observe(source: entry.source, destination: entry.destination,
                            sourceIdentity: entry.sourceIdentity, destinationIdentity: destination)
                        conflict.sourceModifiedAt = Date(timeIntervalSince1970: TimeInterval(entry.sourceIdentity.modifiedSeconds) + TimeInterval(entry.sourceIdentity.modifiedNanos) / 1_000_000_000.0)
                        conflict.destinationModifiedAt = Date(timeIntervalSince1970: TimeInterval(destination.modifiedSeconds) + TimeInterval(destination.modifiedNanos) / 1_000_000_000.0)
                        conflict.sourceSize = Int64(entry.sourceIdentity.size)
                        conflict.destinationSize = Int64(destination.size)
                        conflicts.append(conflict)
                    }
                    try entry.children?.forEach(visit)
                }
                try token.units.forEach { try visit($0.entry) }
                return TransferPlan(jobID: reporter.jobID, progressReporter: reporter,
                    conflicts: conflicts, sources: token.remainingSources,
                    destinationDirectory: token.destinationDirectory, isMove: token.isMove,
                    metadataPolicy: token.metadataPolicy, executionDecision: .standard(.continuation),
                    entries: token.units.map(\.entry), continuation: token,
                    moveReservation: token.isMove ? MoveRecordReservation(owner: self.continuationSession) : nil,
                    cloudAccess: cloud)
            }
            reporter.flush(); return plan
        } catch { reporter.finish(success: false); throw error }
    }

    internal func validateContinuation(_ token: TransferContinuation, journal: OperationJournal?,
                                      cancellation: OperationCancellation, cloudAccess: OrdinaryCloudAccess? = nil) throws {
        guard token.session == continuationSession else { throw FileOperationFailure.invalidRequest }
        guard token.records.count <= OperationJournal.maximumInputs else { throw FileOperationFailure.unsupported }
        try token.use.validate()
        for dependency in token.records {
            try cancellation.check()
            guard let record = try journal?.inspectRecord(dependency.id), record.state == "committed",
                  record.revision == dependency.revision else { throw FileOperationFailure.recoveryUncertain }
        }
        let cloud = cloudAccess ?? token.cloudAccess
        try validateGroupedContinuationDependencies(token, journal: journal, cloud: cloud, cancellation: cancellation)
        func requireOriginal(_ matches: Bool, or failure: FileOperationFailure) throws {
            guard matches else {
                token.use.retireChangedSelection()
                throw failure
            }
        }
        let budget = TraversalBudget()
        for unit in token.units {
            try cancellation.check()
            let entry = unit.entry
            let sourceParent = try DirectoryAnchor(entry.source.deletingLastPathComponent(), resolve: false)
            let destinationParent = try DirectoryAnchor(entry.destination.deletingLastPathComponent(), resolve: false)
            try requireOriginal(sourceParent.identity.sameObject(as: entry.sourceParent), or: .sourceChanged)
            try requireOriginal(destinationParent.identity.sameObject(as: entry.destinationParent), or: .destinationChanged)
            try cloud.requireDirectory(destinationParent)
            let source = try ContinuationGuard.observe(entry.source, cancellation: cancellation, budget: budget, cloudAccess: cloud)
            try requireOriginal(unit.source.matches(source), or: .sourceChanged)
            if let destination = unit.destination {
                let observed = try ContinuationGuard.observe(entry.destination, cancellation: cancellation, budget: budget, cloudAccess: cloud)
                try requireOriginal(destination.matches(observed), or: .destinationChanged)
            } else {
                try requireAbsent(entry.destination.lastPathComponent, in: destinationParent.fd)
            }
        }
    }
}
