import Foundation

public enum TransferConflictResolution: String, Sendable { case skip, replace, merge, keepBoth }

/// Both modes verify observed native security propagation and retain exact fingerprints
/// for later operations. Destination ownership permits only native UID/GID differences.
public enum TransferMetadataPolicy: String, Sendable { case strict, destinationOwnership }

/// App-selected authority for native Trash and its inverse. Version-fenced
/// profiles never grant an older Trash record a new inverse capability.
public enum NativeTrashMutationPolicy: Sendable, Equatable {
    case held, regularFilesOnly, regularFilesAndDirectories, existingVerifiedPaths
}

public struct TransferConflict: Identifiable, Sendable {
    public let id: UUID
    public let source: URL
    public let destination: URL
    public let canMerge: Bool
    public internal(set) var kind: TransferConflictKind = .other
    public internal(set) var sourceModifiedAt: Date? = nil
    public internal(set) var destinationModifiedAt: Date? = nil
    public internal(set) var sourceSize: Int64? = nil
    public internal(set) var destinationSize: Int64? = nil
    internal var destinationHistoryProtected = false
    public var canReplace: Bool { source != destination && !destinationHistoryProtected }
    public var destinationProtectionMessage: String? {
        destinationHistoryProtected ? FileOperationFailure.operationHistoryProtected.userMessage : nil
    }
}

/// Immutable observations bind conflict consent to the objects that were shown.
public struct TransferPlan: Sendable {
    public let jobID: UUID
    internal let progressReporter: OperationProgressReporter
    public let conflicts: [TransferConflict]
    public let sources: [URL]
    public let destinationDirectory: URL
    public let isMove: Bool
    public let metadataPolicy: TransferMetadataPolicy
    public internal(set) var executionDecision: TransferExecutionDecision = .standard(.previewOff)
    internal let entries: [TransferEntry]
    internal var groupedCopy: GroupedCopyAdmission? = nil
    internal var continuation: TransferContinuation? = nil
    internal var moveReservation: MoveRecordReservation? = nil
    internal var referenceMembers: [MoveReferenceTicket] = []
    internal var cloudAccess = OrdinaryCloudAccess(chosenCloudRoots: [])

    /// Every root was skipped, so there is no new filesystem or history work.
    /// A checked continuation may still require read-only verification.
    @_spi(ApplicationOwnership)
    public func skipsAllInputs(resolutions: [UUID: TransferConflictResolution]) -> Bool {
        guard continuation == nil, groupedCopy == nil, referenceMembers.isEmpty, !entries.isEmpty,
              entries.allSatisfy({ $0.destinationIdentity != nil && resolutions[$0.id] == .skip }) else { return false }
        let knownConflicts = Set(conflicts.map(\.id))
        return resolutions.keys.allSatisfy(knownConflicts.contains)
    }
}

internal struct TransferEntry: Sendable {
    let id: UUID
    let source: URL
    let destination: URL
    let sourceIdentity: EntrySnapshot
    let sourceParent: EntrySnapshot
    let destinationIdentity: EntrySnapshot?
    let destinationParent: EntrySnapshot
    let children: [TransferEntry]?
}

public enum OperationRecoveryRecordKind: String, Sendable { case ordinary, groupedCopy, selectionGroup, textRevision }

/// A read-only lead for obtaining access before a committed operation's Undo.
/// This does not grant access, pin a filesystem object, or authorize mutation.
/// Undo must reopen the record and revalidate the live destination itself.
public struct OperationUndoAccessRequirement: Sendable, Equatable {
    public let recordID: UUID
    public let directory: URL

    internal init(recordID: UUID, directory: URL) {
        self.recordID = recordID
        self.directory = directory
    }
}

/// A particular journal revision seen in Recovery's attention list. It is
/// presentation state only and carries no authority to touch the operation.
public struct OperationReviewAcknowledgement: Codable, Hashable, Sendable {
    public static let limit = 256
    public let recordID: UUID
    let catalogOwner: UUID
    let revision: Int

    @_spi(ApplicationOwnership)
    public struct RecordKey: Hashable, Sendable {
        let catalogOwner: UUID
        let recordID: UUID
    }

    @_spi(ApplicationOwnership)
    public var recordKey: RecordKey { .init(catalogOwner: catalogOwner, recordID: recordID) }
}

public struct OperationRecoveryRecord: Identifiable, Sendable {
    static let settledStates = ["committed", "undone", "cleaned", "trashDeleted",
                                "completed", "stoppedSettled", "closedRetained", "notApplied"]
    public let id: UUID
    public let operation: String
    public let createdAt: Date
    public let state: String
    public let locations: [URL]
    public let canUndo: Bool
    public let canRecover: Bool
    var localUndoCatalog: LocalUndoCatalogIdentity?
    /// The current history projection describes a finished application-private
    /// grouped Copy. The direct Undo worker still verifies the journal and files.
    @_spi(ApplicationOwnership) public let canUndoApplicationGroupedCopy: Bool
    /// Native archive updates with one retained-original after-image and no replacement
    /// intent. The explicit restore action still rechecks the live filesystem.
    public let canRestoreOriginalZIP: Bool
    /// Shared presentation for separately admitted ZIP and TAR original updates.
    public var canRestoreOriginalArchive: Bool { canRestoreOriginalZIP }
    public var originalArchiveFormatName: String {
        AuthoredArchiveFormat.allCases.first { operation == "Update " + $0.displayName }?.displayName ?? "ZIP"
    }
    /// A fully validated v11 regular-file Trash record. This is independent of
    /// whether the native mark changed; older history never gains this status.
    public let nativeRegularFileTrashContract: Bool
    /// A fully validated v12 job containing a directory. It does not grant
    /// an inverse for older v9 or uncertain Trash history.
    public let nativeDirectoryTrashContract: Bool
    /// V11 only; says that a fresh, fully verified native Trash result changed
    /// at least one root mark. The mark itself is never exposed here.
    public let nativeTrashMarkChanged: Bool
    /// A native Trash intent has no verified after-image. Locations are review
    /// leads only; this flag grants no Undo, retry, or cleanup authority.
    public let requiresManualTrashReview: Bool
    /// A validated archive job stopped before recording a replacement step.
    /// Display only: this does not observe the ZIP now or grant any action.
    public let zipReplacementNotStarted: Bool
    /// This attempt proved that the affected item was refused before publication.
    /// Earlier items in the same job may still have Undo.
    public let transferRefusedBeforePublication: Bool
    /// The last staged item was not published. A completed prefix can still have Undo.
    public let transferStoppedBeforePublication: Bool
    /// The initial Copy or Move record was saved before any filesystem step was recorded or submitted.
    public let transferPreparationInterrupted: Bool
    /// A single Copy retained its checked private payload before any publication was recorded.
    public let stagedCopyInterruptedBeforePublication: Bool
    public let creationRefusedBeforePublication: Bool
    public let creationStoppedBeforePublication: Bool
    public let creationInputsChangedBeforePublication: Bool
    public let renameRefusedBeforePublication: Bool
    public let renameStoppedBeforePublication: Bool
    /// A checked same-parent rename was prepared before any forward intent was recorded.
    public let renamePreparationInterrupted: Bool
    /// The selected historical spelling was checked without moving the entry.
    public let renameOriginalNameVerified: Bool
    public let selectedTrashRestoreEntryID: Int?
    public var selectedTrashRestoreNeedsCheck: Bool { selectedTrashRestoreEntryID != nil }
    public let kind: OperationRecoveryRecordKind
    public let acknowledgement: OperationReviewAcknowledgement?
    public let locationCheck: OperationRecoveryLocationRequest?
    /// A display classification. Any selected action still checks the exact record.
    public var requiresReviewAttention: Bool {
        requiresManualTrashReview || canRecover || canRestoreOriginalArchive || selectedTrashRestoreNeedsCheck
            || (!transferPreparationInterrupted && !stagedCopyInterruptedBeforePublication
                && !renamePreparationInterrupted && !Self.settledStates.contains(state))
    }

    @_spi(ApplicationOwnership) public var isSettledInHistory: Bool {
        Self.settledStates.contains(state) && !requiresReviewAttention
    }

    internal init(id: UUID, operation: String, createdAt: Date, state: String, locations: [URL],
                  canUndo: Bool, canRecover: Bool, canRestoreOriginalZIP: Bool = false,
                  requiresManualTrashReview: Bool = false,
                  kind: OperationRecoveryRecordKind = .ordinary, zipReplacementNotStarted: Bool = false,
                  transferRefusedBeforePublication: Bool = false,
                  transferStoppedBeforePublication: Bool = false,
                  transferPreparationInterrupted: Bool = false,
                  stagedCopyInterruptedBeforePublication: Bool = false,
                  creationRefusedBeforePublication: Bool = false,
                  creationStoppedBeforePublication: Bool = false,
                  creationInputsChangedBeforePublication: Bool = false,
                  renameRefusedBeforePublication: Bool = false,
                  renameStoppedBeforePublication: Bool = false,
                  renamePreparationInterrupted: Bool = false,
                  renameOriginalNameVerified: Bool = false,
                  nativeTrashMarkChanged: Bool = false,
                  nativeRegularFileTrashContract: Bool = false,
                  nativeDirectoryTrashContract: Bool = false, selectedTrashRestoreEntryID: Int? = nil,
                  acknowledgement: OperationReviewAcknowledgement? = nil,
                  locationCheck: OperationRecoveryLocationRequest? = nil, canUndoApplicationGroupedCopy: Bool = false) {
        self.id = id; self.operation = operation; self.createdAt = createdAt; self.state = state
        self.locations = locations; self.canUndo = canUndo; self.canRecover = canRecover
        self.canUndoApplicationGroupedCopy = canUndoApplicationGroupedCopy
        self.canRestoreOriginalZIP = canRestoreOriginalZIP
        self.requiresManualTrashReview = requiresManualTrashReview; self.kind = kind
        self.acknowledgement = acknowledgement
        self.locationCheck = locationCheck
        self.zipReplacementNotStarted = zipReplacementNotStarted
        self.transferRefusedBeforePublication = transferRefusedBeforePublication
        self.transferStoppedBeforePublication = transferStoppedBeforePublication
        self.transferPreparationInterrupted = transferPreparationInterrupted
        self.stagedCopyInterruptedBeforePublication = stagedCopyInterruptedBeforePublication
        self.creationRefusedBeforePublication = creationRefusedBeforePublication
        self.creationStoppedBeforePublication = creationStoppedBeforePublication
        self.creationInputsChangedBeforePublication = creationInputsChangedBeforePublication
        self.renameRefusedBeforePublication = renameRefusedBeforePublication
        self.renameStoppedBeforePublication = renameStoppedBeforePublication
        self.renamePreparationInterrupted = renamePreparationInterrupted
        self.renameOriginalNameVerified = renameOriginalNameVerified
        self.selectedTrashRestoreEntryID = selectedTrashRestoreEntryID
        self.nativeTrashMarkChanged = nativeTrashMarkChanged
        self.nativeRegularFileTrashContract = nativeRegularFileTrashContract
        self.nativeDirectoryTrashContract = nativeDirectoryTrashContract
    }
}

/// Observational readiness only. No case grants authority to mutate history or files.
public enum OperationHistoryReadiness: Sendable, Equatable {
    case absent
    case available(catalogVersion: Int)
    case legacyImportRequired
    case initializationIncomplete
    case busy
    case recoveryRequired
    case inspectionLimited
    case changed
    case unavailable
}

@_spi(ApplicationOwnership)
public enum OperationRecoveryPage: Sendable, Equatable {
    case history, attention, dismissibleReminders
    case historyWithAttention(keeping: Set<UUID>)
    case record(UUID)
}

@_spi(ApplicationOwnership)
public struct OperationRecoveryReminderBatch: Sendable {
    let catalogOwner: UUID
    public let records: Set<OperationReviewAcknowledgement>
    public let obsolete: Set<OperationReviewAcknowledgement>
    public let exceedsCapacity: Bool

    public func matchesCatalog(of acknowledgement: OperationReviewAcknowledgement) -> Bool {
        acknowledgement.catalogOwner == catalogOwner
    }
}

public struct OperationRecoveryInspection: Sendable {
    public let records: [OperationRecoveryRecord]
    /// Unreadable, corrupt or foreign entries are preserved and require manual review.
    public let refusedEntries: [URL]
    public let nextCursor: UUID?
    public let unfinishedCount: Int
    public let readiness: OperationHistoryReadiness
    public let legacyArchivesPresent: Bool
    public let unfinishedCountIsComplete: Bool
    public let currentAcknowledgements: Set<OperationReviewAcknowledgement>
    @_spi(ApplicationOwnership) public let attentionRecords: [OperationRecoveryRecord]
    @_spi(ApplicationOwnership) public let nextAttentionCursor: UUID?
    @_spi(ApplicationOwnership) public let retainedSelections: [OperationRecoveryRecord]
    @_spi(ApplicationOwnership) public let reminderBatch: OperationRecoveryReminderBatch?

    internal init(records: [OperationRecoveryRecord], refusedEntries: [URL], nextCursor: UUID?,
                  unfinishedCount: Int, readiness: OperationHistoryReadiness = .available(catalogVersion: 3),
                  legacyArchivesPresent: Bool = false, unfinishedCountIsComplete: Bool = true,
                  currentAcknowledgements: Set<OperationReviewAcknowledgement> = [],
                  attentionRecords: [OperationRecoveryRecord] = [], nextAttentionCursor: UUID? = nil,
                  retainedSelections: [OperationRecoveryRecord] = [], reminderBatch: OperationRecoveryReminderBatch? = nil) {
        self.records = records; self.refusedEntries = refusedEntries; self.nextCursor = nextCursor
        self.unfinishedCount = unfinishedCount; self.readiness = readiness
        self.legacyArchivesPresent = legacyArchivesPresent
        self.unfinishedCountIsComplete = unfinishedCountIsComplete
        self.currentAcknowledgements = currentAcknowledgements
        self.attentionRecords = attentionRecords; self.nextAttentionCursor = nextAttentionCursor
        self.retainedSelections = retainedSelections
        self.reminderBatch = reminderBatch
    }
}

public struct RecoverableOperationResult: Sendable {
    public let result: FileOperationResult
    public let recordID: UUID?
    public let continuation: TransferContinuation?
    /// A transfer whose result is known even when it left some items unchanged.
    public let transferIsSettled: Bool
    /// The journal positively confirmed that the first transfer record was not created.
    @_spi(ApplicationOwnership) public internal(set) var initialJournalWriteRefused = false
    /// Sparse metadata witnesses for explicitly admitted remembered members.
    /// These grant no file access or mutation and still require fresh inspection.
    public let referenceReceipts: [MoveReferenceReceipt]

    public init(result: FileOperationResult, recordID: UUID?, continuation: TransferContinuation? = nil,
                referenceReceipts: [MoveReferenceReceipt] = [], transferIsSettled: Bool = false) {
        self.result = result; self.recordID = recordID; self.continuation = continuation
        self.referenceReceipts = referenceReceipts
        self.transferIsSettled = transferIsSettled
    }
}
