import Foundation

/// One interrupted operation whose on-disk state was independently verified and
/// settled in the operation journal without moving, creating, or deleting files.
public struct BackgroundRecoverySettlementItem: Sendable, Equatable {
    public let recordID: UUID
    public let operation: String
    public let verification: OperationRecoveryLocationReport.Verification

    public init(recordID: UUID, operation: String, verification: OperationRecoveryLocationReport.Verification) {
        self.recordID = recordID
        self.operation = operation
        self.verification = verification
    }
}

/// Bounded summary of a silent background verification pass.
public struct BackgroundRecoverySettlementResult: Sendable, Equatable {
    public let inspectedCount: Int
    public let settled: [BackgroundRecoverySettlementItem]
    public let skippedCount: Int

    public var settledCount: Int { settled.count }

    public init(inspectedCount: Int, settled: [BackgroundRecoverySettlementItem], skippedCount: Int) {
        self.inspectedCount = inspectedCount
        self.settled = settled
        self.skippedCount = skippedCount
    }
}

extension RecoverableFileOperations {
    /// Read-only inspection + journal-only settlement for interrupted records
    /// whose on-disk state is already proven (`.publishedOutput`,
    /// `.keepNewName`, `.keepOriginalName`). Never moves, deletes, overwrites,
    /// or finishes uncommitted staged user files; ambiguous or cloud-root
    /// records remain untouched for explicit manual review.
    public func settleVerifiedInterruptedOperations(
        candidates: [OperationRecoveryRecord],
        excluding chosenCloudRoots: [URL] = [],
        maximumRecords: Int = 8
    ) async -> BackgroundRecoverySettlementResult {
        let limit = max(0, min(maximumRecords, 32))
        guard limit > 0 else {
            return BackgroundRecoverySettlementResult(inspectedCount: 0, settled: [], skippedCount: 0)
        }
        var seen = Set<UUID>()
        let eligible: [(record: OperationRecoveryRecord, request: OperationRecoveryLocationRequest)] = candidates.compactMap { record in
            guard record.requiresReviewAttention,
                  let request = record.locationCheck,
                  seen.insert(record.id).inserted else { return nil }
            return (record, request)
        }
        let bounded = eligible.prefix(limit)
        var inspected = 0
        var settled: [BackgroundRecoverySettlementItem] = []
        var skipped = 0

        for (record, request) in bounded {
            if Task.isCancelled { break }
            inspected += 1
            do {
                let report = try await checkRecoveryLocations(request, excluding: chosenCloudRoots)
                if Task.isCancelled { break }
                guard let verification = report.verification, verification.isNonMutatingSettlement else {
                    skipped += 1
                    continue
                }
                switch verification {
                case .publishedOutput:
                    try await verifyPublishedRecoveryOutput(request, excluding: chosenCloudRoots)
                case .keepNewName:
                    try await verifyCompletedRecoveryRename(request, keepingOriginalName: false, excluding: chosenCloudRoots)
                case .keepOriginalName:
                    try await verifyCompletedRecoveryRename(request, keepingOriginalName: true, excluding: chosenCloudRoots)
                case .finishSaving:
                    // Never auto-publish a staged file in the background.
                    skipped += 1
                    continue
                }
                settled.append(BackgroundRecoverySettlementItem(
                    recordID: record.id,
                    operation: record.operation,
                    verification: verification
                ))
            } catch {
                // Any ambiguity, access denial, cloud-root exclusion, or live
                // change leaves the record untouched for explicit manual review.
                skipped += 1
            }
        }

        return BackgroundRecoverySettlementResult(
            inspectedCount: inspected,
            settled: settled,
            skippedCount: skipped
        )
    }
}
