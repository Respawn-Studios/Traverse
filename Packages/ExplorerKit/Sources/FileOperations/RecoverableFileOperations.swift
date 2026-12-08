import Darwin
import Dispatch
import ExplorerCore
import Foundation
import Synchronization


/// Opt-in, serial off-main operations with explicit retention and manual recovery.
/// Recovery folders are never automatically deleted. Undo is a guarded reverse rename sequence.
public final class RecoverableFileOperations: @unchecked Sendable {
    internal let directory: URL
    internal let protectedLocations: [URL]
    internal let prefersPrivateTransferStorage: Bool
    internal let prefersSparsePrivateCopies: Bool
    internal let automaticallyGroupsPrivateCopies: Bool
    /// Optional restriction for the one generated signed archive review. It
    /// cannot enable any operation or relax an existing producer policy.
    internal let archiveFixtureRoot: URL?
    internal let archiveFixturePhase: ArchiveFixturePhase?
    internal let archiveFixtureOperations: ArchiveFixtureOperations
    internal let archiveFixtureBaselineBytes: UInt64
    internal let continuationSession = UUID()
    internal let localUndoOrder: LocalUndoOrder
    let queue: OperationQueue
    let activity: (@Sendable () throws -> any Sendable)?
    let admissionLock = NSLock()
    var submissions = 0
    var tarFixtureForwardAttempts = 0, tarFixtureInverseAttempts = 0
    var tarFixtureReservedBytes: UInt64 = 0
    var tarFixtureReservedNodes = 0
    var previewReservation: UUID?
    var enabledCopyPreview: ProductionCopySession?
    internal let qualifiedCopyPreview: QualifiedCopyPreviewScope?
    internal var pendingWorkerCount: Int { admissionLock.withLock { submissions } }
    public var isIdleForCopyPreview: Bool { admissionLock.withLock { submissions == 0 && previewReservation == nil } }
    public var isCopyPreviewEnabled: Bool { admissionLock.withLock { enabledCopyPreview != nil } }
    internal var productionCopySession: ProductionCopySession? { admissionLock.withLock { enabledCopyPreview } }

    internal func reserveCopyPreview() -> UUID? {
        admissionLock.withLock {
            guard submissions == 0, previewReservation == nil else { return nil }
            let token = UUID(); previewReservation = token; return token
        }
    }
    internal func finishCopyPreviewReservation(_ token: UUID) {
        admissionLock.withLock { if previewReservation == token { previewReservation = nil } }
    }
    internal func installCopyPreview(_ session: ProductionCopySession?, reservation: UUID) throws {
        try admissionLock.withLock {
            guard previewReservation == reservation else { throw FileOperationFailure.unavailable }
            enabledCopyPreview = session
        }
    }
    public func disableCopyPreview() { admissionLock.withLock { enabledCopyPreview = nil } }
    internal let legacy: LocalFileOperations
    internal let hooks: RecoveryHooks
    internal let copyExecutionAuthorization: CopyExecutionAuthorization
    internal let authoredZIPMetadataPolicy: AuthoredZIPMetadataPolicy
    internal let strictPortableTARCreationPolicy: StrictPortableTARCreationPolicy
    internal let tarGzipCreationPolicy: TARGzipCreationPolicy
    internal let tarBzip2CreationPolicy: TARBzip2CreationPolicy
    internal let tarXZCreationPolicy: TARXZCreationPolicy
    package let tarXZExtractionPolicy: TARXZExtractionPolicy
    internal let nativeAuthoredCreatePublicMarkPolicy: NativeAuthoredCreatePublicMarkPolicy
    internal let nativeAuthoredUpdatePublicMarkPolicy: NativeAuthoredUpdatePublicMarkPolicy
    internal let authoredZIPOriginalUpdateNativePolicy: AuthoredZIPOriginalUpdateNativePolicy
    internal let authoredTAROriginalUpdatePolicy: AuthoredTAROriginalUpdatePolicy
    internal let authoredTARGzipOriginalUpdatePolicy: AuthoredTARGzipOriginalUpdatePolicy
    internal let authoredTARBzip2OriginalUpdatePolicy: AuthoredTARBzip2OriginalUpdatePolicy
    internal let authoredTARXZOriginalUpdatePolicy: AuthoredTAROriginalUpdatePolicy
    @_spi(ArchiveProduction) public var nativeZIPCreationAcceptsMarkedSources: Bool {
        authoredZIPMetadataPolicy == .nativeCreate
    }
    @_spi(ArchiveProduction) public func nativeTARCreationAcceptsMarkedSources(_ format: AuthoredArchiveFormat) -> Bool {
        switch format {
        case .strictPortableTAR: strictPortableTARCreationPolicy == .nativeCreateQualification
        case .strictPortableTARGzip: tarGzipCreationPolicy == .developmentNativeCreate
        case .strictPortableTARBzip2: tarBzip2CreationPolicy == .developmentNativeCreate
        case .strictPortableTARXZ:
            tarXZCreationPolicy != .held && nativeAuthoredCreatePublicMarkPolicy == .sourceQualification
        case .zip: false
        }
    }
    internal let downloadAdoptionPolicy: DownloadAdoptionPolicy
    internal let receivedDownloadPublicQuarantinePolicy: ReceivedDownloadPublicQuarantinePolicy
    internal let zipOneFilePublicExtractionPolicy: ZIPOneFilePublicExtractionPolicy
    internal let tarOneFilePublicExtractionPolicy: TAROneFilePublicExtractionPolicy
    internal let receivedFolderPublicQuarantinePolicy: ReceivedFolderPublicQuarantinePolicy
    internal let zipTreePublicExtractionPolicy: ZIPTreePublicExtractionPolicy
    internal let tarTreePublicExtractionPolicy: TARTreePublicExtractionPolicy
    internal let nativeTrashDirectoryAdmission: NativeTrashDirectoryAdmission
    /// App-owned admission. The narrow policy cannot create or reverse an
    /// older directory/mixed Trash record while leaving it readable.
    internal let nativeTrashPolicy: NativeTrashMutationPolicy
    /// Retained editor-copy retirement has its own record and mutation gate.
    internal let localTextRetirementPolicy: LocalTextRetirementPolicy
    #if DEBUG
    // Installed exactly once before this engine escapes its DEBUG factory.
    // Worker closures retain self until actual drain, including cancellation.
    var generatedResponsivenessCapability: GeneratedCopyResponsivenessCapability?

    internal func installGeneratedResponsivenessCapability(_ capability: GeneratedCopyResponsivenessCapability) throws {
        try admissionLock.withLock {
            guard generatedResponsivenessCapability == nil, submissions == 0,
                  case .generatedFixture = copyExecutionAuthorization,
                  directory == capability.journal else { throw FileOperationFailure.invalidRequest }
            generatedResponsivenessCapability = capability
        }
    }

    func validateGeneratedResponsivenessCapability(sources: [URL], destination: URL, move: Bool,
        metadataPolicy: TransferMetadataPolicy, cancellation: OperationCancellation) throws {
        let capability = admissionLock.withLock { generatedResponsivenessCapability }
        try capability?.validateCopy(sources: sources, destination: destination, move: move,
                                     metadataPolicy: metadataPolicy, cancellation: cancellation)
    }
    #endif

    public convenience init(journalDirectory: URL, protecting: [URL] = [], activity: (@Sendable () throws -> any Sendable)? = nil,
                            prefersPrivateTransferStorage: Bool = false,
                            automaticallyGroupsPrivateCopies: Bool = false,
                            prefersSparsePrivateCopies: Bool = false,
                            authoredZIPMetadataPolicy: AuthoredZIPMetadataPolicy = .exactSource,
                            strictPortableTARCreationPolicy: StrictPortableTARCreationPolicy = .held,
                            tarGzipCreationPolicy: TARGzipCreationPolicy = .held,
                            tarBzip2CreationPolicy: TARBzip2CreationPolicy = .held,
                            tarXZCreationPolicy: TARXZCreationPolicy = .held,
                            tarXZExtractionPolicy: TARXZExtractionPolicy = .held,
                            nativeAuthoredCreatePublicMarkPolicy: NativeAuthoredCreatePublicMarkPolicy = .held,
                            nativeAuthoredUpdatePublicMarkPolicy: NativeAuthoredUpdatePublicMarkPolicy = .held,
                            authoredZIPOriginalUpdateNativePolicy: AuthoredZIPOriginalUpdateNativePolicy = .held,
                            authoredTAROriginalUpdatePolicy: AuthoredTAROriginalUpdatePolicy = .held,
                            authoredTARGzipOriginalUpdatePolicy: AuthoredTARGzipOriginalUpdatePolicy = .held,
                            authoredTARBzip2OriginalUpdatePolicy: AuthoredTARBzip2OriginalUpdatePolicy = .held,
                            authoredTARXZOriginalUpdatePolicy: AuthoredTAROriginalUpdatePolicy = .held,
                            downloadAdoptionPolicy: DownloadAdoptionPolicy = .held,
                            receivedDownloadPublicQuarantinePolicy: ReceivedDownloadPublicQuarantinePolicy = .held,
                            zipOneFilePublicExtractionPolicy: ZIPOneFilePublicExtractionPolicy = .held,
                            tarOneFilePublicExtractionPolicy: TAROneFilePublicExtractionPolicy = .held,
                            receivedFolderPublicQuarantinePolicy: ReceivedFolderPublicQuarantinePolicy = .held,
                            zipTreePublicExtractionPolicy: ZIPTreePublicExtractionPolicy = .held,
                            tarTreePublicExtractionPolicy: TARTreePublicExtractionPolicy = .held,
                            nativeTrashPolicy: NativeTrashMutationPolicy = .existingVerifiedPaths,
                            localTextRetirementPolicy: LocalTextRetirementPolicy = .legacyVerifiedPaths,
                            archiveFixtureRoot: URL? = nil,
                            archiveFixturePhase: ArchiveFixturePhase? = nil) {
        self.init(journalDirectory: journalDirectory, hooks: RecoveryHooks(), copyExecutionAuthorization: .closed,
                  protecting: protecting, activity: activity, prefersPrivateTransferStorage: prefersPrivateTransferStorage,
                  automaticallyGroupsPrivateCopies: automaticallyGroupsPrivateCopies,
                  prefersSparsePrivateCopies: prefersSparsePrivateCopies,
                  archiveFixtureRoot: archiveFixtureRoot,
                  archiveFixturePhase: archiveFixturePhase,
                  authoredZIPMetadataPolicy: authoredZIPMetadataPolicy,
                  strictPortableTARCreationPolicy: strictPortableTARCreationPolicy,
                  tarGzipCreationPolicy: tarGzipCreationPolicy,
                  tarBzip2CreationPolicy: tarBzip2CreationPolicy,
                  tarXZCreationPolicy: tarXZCreationPolicy,
                  tarXZExtractionPolicy: tarXZExtractionPolicy,
                  nativeAuthoredCreatePublicMarkPolicy: nativeAuthoredCreatePublicMarkPolicy,
                  nativeAuthoredUpdatePublicMarkPolicy: nativeAuthoredUpdatePublicMarkPolicy,
                  authoredZIPOriginalUpdateNativePolicy: authoredZIPOriginalUpdateNativePolicy,
                  authoredTAROriginalUpdatePolicy: authoredTAROriginalUpdatePolicy,
                  authoredTARGzipOriginalUpdatePolicy: authoredTARGzipOriginalUpdatePolicy,
                  authoredTARBzip2OriginalUpdatePolicy: authoredTARBzip2OriginalUpdatePolicy,
                  authoredTARXZOriginalUpdatePolicy: authoredTARXZOriginalUpdatePolicy,
                  downloadAdoptionPolicy: downloadAdoptionPolicy,
                  receivedDownloadPublicQuarantinePolicy: receivedDownloadPublicQuarantinePolicy,
                  zipOneFilePublicExtractionPolicy: zipOneFilePublicExtractionPolicy,
                  tarOneFilePublicExtractionPolicy: tarOneFilePublicExtractionPolicy,
                  receivedFolderPublicQuarantinePolicy: receivedFolderPublicQuarantinePolicy,
                  zipTreePublicExtractionPolicy: zipTreePublicExtractionPolicy,
                  tarTreePublicExtractionPolicy: tarTreePublicExtractionPolicy,
                  nativeTrashPolicy: nativeTrashPolicy,
                  localTextRetirementPolicy: localTextRetirementPolicy)
    }
    /// Only a generated signed TAR promise visit supplies this profile.
    /// Existing authored fixture callers retain the ordinary initializer.
    @_spi(ArchiveFixtureOperations) public convenience init(
        journalDirectory: URL, protecting: [URL], activity: (@Sendable () throws -> any Sendable)?,
        tarOneFilePublicExtractionPolicy: TAROneFilePublicExtractionPolicy,
        tarTreePublicExtractionPolicy: TARTreePublicExtractionPolicy,
        archiveFixtureRoot: URL, archiveFixturePhase: ArchiveFixturePhase,
        archiveFixtureOperations: ArchiveFixtureOperations,
        archiveFixtureBaselineBytes: UInt64
    ) {
        self.init(journalDirectory: journalDirectory, hooks: RecoveryHooks(),
                  copyExecutionAuthorization: .closed, protecting: protecting, activity: activity,
                  archiveFixtureRoot: archiveFixtureRoot, archiveFixturePhase: archiveFixturePhase,
                  archiveFixtureOperations: archiveFixtureOperations,
                  archiveFixtureBaselineBytes: archiveFixtureBaselineBytes,
                  tarOneFilePublicExtractionPolicy: tarOneFilePublicExtractionPolicy,
                  tarTreePublicExtractionPolicy: tarTreePublicExtractionPolicy,
                  nativeTrashPolicy: .held, localTextRetirementPolicy: .held)
    }
    public convenience init(journalDirectory: URL, qualifiedCopyPreview: QualifiedCopyPreviewScope,
                            protecting: [URL] = [], activity: (@Sendable () throws -> any Sendable)? = nil,
                            authoredZIPMetadataPolicy: AuthoredZIPMetadataPolicy = .exactSource,
                            strictPortableTARCreationPolicy: StrictPortableTARCreationPolicy = .held,
                            tarGzipCreationPolicy: TARGzipCreationPolicy = .held,
                            tarBzip2CreationPolicy: TARBzip2CreationPolicy = .held,
                            tarXZCreationPolicy: TARXZCreationPolicy = .held,
                            tarXZExtractionPolicy: TARXZExtractionPolicy = .held,
                            nativeAuthoredCreatePublicMarkPolicy: NativeAuthoredCreatePublicMarkPolicy = .held,
                            nativeAuthoredUpdatePublicMarkPolicy: NativeAuthoredUpdatePublicMarkPolicy = .held,
                            authoredZIPOriginalUpdateNativePolicy: AuthoredZIPOriginalUpdateNativePolicy = .held,
                            authoredTAROriginalUpdatePolicy: AuthoredTAROriginalUpdatePolicy = .held,
                            authoredTARGzipOriginalUpdatePolicy: AuthoredTARGzipOriginalUpdatePolicy = .held,
                            authoredTARBzip2OriginalUpdatePolicy: AuthoredTARBzip2OriginalUpdatePolicy = .held,
                            authoredTARXZOriginalUpdatePolicy: AuthoredTAROriginalUpdatePolicy = .held,
                            downloadAdoptionPolicy: DownloadAdoptionPolicy = .held,
                            receivedDownloadPublicQuarantinePolicy: ReceivedDownloadPublicQuarantinePolicy = .held,
                            zipOneFilePublicExtractionPolicy: ZIPOneFilePublicExtractionPolicy = .held,
                            tarOneFilePublicExtractionPolicy: TAROneFilePublicExtractionPolicy = .held,
                            receivedFolderPublicQuarantinePolicy: ReceivedFolderPublicQuarantinePolicy = .held,
                            zipTreePublicExtractionPolicy: ZIPTreePublicExtractionPolicy = .held,
                            tarTreePublicExtractionPolicy: TARTreePublicExtractionPolicy = .held,
                            nativeTrashPolicy: NativeTrashMutationPolicy = .existingVerifiedPaths,
                            localTextRetirementPolicy: LocalTextRetirementPolicy = .legacyVerifiedPaths) {
        self.init(journalDirectory: journalDirectory, hooks: RecoveryHooks(), copyExecutionAuthorization: .closed,
                  qualifiedCopyPreview: qualifiedCopyPreview, protecting: protecting, activity: activity,
                  authoredZIPMetadataPolicy: authoredZIPMetadataPolicy,
                  strictPortableTARCreationPolicy: strictPortableTARCreationPolicy,
                  tarGzipCreationPolicy: tarGzipCreationPolicy,
                  tarBzip2CreationPolicy: tarBzip2CreationPolicy,
                  tarXZCreationPolicy: tarXZCreationPolicy,
                  tarXZExtractionPolicy: tarXZExtractionPolicy,
                  nativeAuthoredCreatePublicMarkPolicy: nativeAuthoredCreatePublicMarkPolicy,
                  nativeAuthoredUpdatePublicMarkPolicy: nativeAuthoredUpdatePublicMarkPolicy,
                  authoredZIPOriginalUpdateNativePolicy: authoredZIPOriginalUpdateNativePolicy,
                  authoredTAROriginalUpdatePolicy: authoredTAROriginalUpdatePolicy,
                  authoredTARGzipOriginalUpdatePolicy: authoredTARGzipOriginalUpdatePolicy,
                  authoredTARBzip2OriginalUpdatePolicy: authoredTARBzip2OriginalUpdatePolicy,
                  authoredTARXZOriginalUpdatePolicy: authoredTARXZOriginalUpdatePolicy,
                  downloadAdoptionPolicy: downloadAdoptionPolicy,
                  receivedDownloadPublicQuarantinePolicy: receivedDownloadPublicQuarantinePolicy,
                  zipOneFilePublicExtractionPolicy: zipOneFilePublicExtractionPolicy,
                  tarOneFilePublicExtractionPolicy: tarOneFilePublicExtractionPolicy,
                  receivedFolderPublicQuarantinePolicy: receivedFolderPublicQuarantinePolicy,
                  zipTreePublicExtractionPolicy: zipTreePublicExtractionPolicy,
                  tarTreePublicExtractionPolicy: tarTreePublicExtractionPolicy,
                  nativeTrashPolicy: nativeTrashPolicy,
                  localTextRetirementPolicy: localTextRetirementPolicy)
    }
    /// The signed generated Download review may pause only after v7's first
    /// exclusive rename. The callback observes cancellation; it cannot change
    /// the operation's quarantine, identity, or publication checks.
    @_spi(ArchiveProduction) public convenience init(journalDirectory: URL,
                            qualifyingAdoptionCheckpoint: @escaping @Sendable (@escaping @Sendable () -> Bool) throws -> Void,
                            qualifiedCopyPreview: QualifiedCopyPreviewScope? = nil,
                            protecting: [URL] = [], activity: (@Sendable () throws -> any Sendable)? = nil,
                            authoredZIPMetadataPolicy: AuthoredZIPMetadataPolicy = .exactSource) {
        var hooks = RecoveryHooks()
        hooks.afterAdoptionMove = qualifyingAdoptionCheckpoint
        self.init(journalDirectory: journalDirectory, hooks: hooks, copyExecutionAuthorization: .closed,
                  qualifiedCopyPreview: qualifiedCopyPreview, protecting: protecting, activity: activity,
                  authoredZIPMetadataPolicy: authoredZIPMetadataPolicy,
                  downloadAdoptionPolicy: .sourceQualification)
    }
    /// Generated QA may report one interruption only after v13 has durably
    /// qualified the retained original. The callback receives no file URL or
    /// descriptor and grants no authority to change the recovery area.
    @_spi(ArchiveProduction) public convenience init(journalDirectory: URL,
                            qualifyingNativeZIPRetainedOriginalCheckpoint: @escaping @Sendable () throws -> Void,
                            qualifiedCopyPreview: QualifiedCopyPreviewScope? = nil,
                            protecting: [URL] = [], activity: (@Sendable () throws -> any Sendable)? = nil,
                            authoredZIPMetadataPolicy: AuthoredZIPMetadataPolicy = .exactSource,
                            nativeTrashPolicy: NativeTrashMutationPolicy = .existingVerifiedPaths) {
        var hooks = RecoveryHooks()
        hooks.archiveProduction.stage = { stage, _ in
            if stage == .originalRetained { try qualifyingNativeZIPRetainedOriginalCheckpoint() }
        }
        self.init(journalDirectory: journalDirectory, hooks: hooks, copyExecutionAuthorization: .closed,
                  qualifiedCopyPreview: qualifiedCopyPreview, protecting: protecting, activity: activity,
                  authoredZIPMetadataPolicy: authoredZIPMetadataPolicy,
                  authoredZIPOriginalUpdateNativePolicy: .qualifiedNativeStage,
                  downloadAdoptionPolicy: .held, nativeTrashPolicy: nativeTrashPolicy)
    }
    #if DEBUG || TRAVERSE_SFTP_EDITOR_QA
    /// A distinct generated QA composition. Every performed adoption stops
    /// inside its private recovery area before the public rename, regardless
    /// of whether the native mark was unchanged, restored or refused.
    @_spi(ArchiveProduction) public convenience init(journalDirectory: URL,
                            qualifyingPrivateMarkProbe: @escaping @Sendable (DownloadPrivateMarkProbeResult) -> Void,
                            protecting: [URL] = [], activity: (@Sendable () throws -> any Sendable)? = nil) {
        var hooks = RecoveryHooks()
        hooks.privateDownloadMarkProbe = qualifyingPrivateMarkProbe
        self.init(journalDirectory: journalDirectory, hooks: hooks, copyExecutionAuthorization: .closed,
                  protecting: protecting, activity: activity, downloadAdoptionPolicy: .sourceQualification)
    }
    #endif
    #if DEBUG || TRAVERSE_SFTP_EDITOR_QA
    /// A compile-gated composition for a separately admitted signed QA case.
    /// The app must select it through its exact case/identity/command gate;
    /// this initializer performs no fixture-path inference or runtime grant.
    /// ZIP and Download retain their exact-source/held policies here.
    @_spi(ArchiveProduction) public convenience init(
        qualifyingAdditiveRootDirectoryTrashAt journalDirectory: URL,
        protecting: [URL] = [], activity: (@Sendable () throws -> any Sendable)? = nil
    ) {
        self.init(journalDirectory: journalDirectory, hooks: RecoveryHooks(),
                  copyExecutionAuthorization: .closed, protecting: protecting,
                  activity: activity, authoredZIPMetadataPolicy: .exactSource,
                  downloadAdoptionPolicy: .held,
                  nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    }
    #endif
    #if !MAC_EXPLORER_DISTRIBUTION
    /// A separate ordinary local Preview composition. The application owns
    /// identity and journal-path admission; this SPI grants no fixture or
    /// command-line authority. ZIP uses the separately selected authored-file
    /// policy. Received Download has its own explicit policy, held by default.
    @_spi(ApplicationOwnership) public convenience init(
        localPreviewAdditiveRootDirectoryTrashAt journalDirectory: URL,
        qualifiedCopyPreview: QualifiedCopyPreviewScope? = nil,
        protecting: [URL] = [], activity: (@Sendable () throws -> any Sendable)? = nil,
        authoredZIPMetadataPolicy: AuthoredZIPMetadataPolicy = .exactSource,
        strictPortableTARCreationPolicy: StrictPortableTARCreationPolicy = .held,
        tarGzipCreationPolicy: TARGzipCreationPolicy = .held,
        tarBzip2CreationPolicy: TARBzip2CreationPolicy = .held,
        tarXZCreationPolicy: TARXZCreationPolicy = .held,
        nativeAuthoredCreatePublicMarkPolicy: NativeAuthoredCreatePublicMarkPolicy = .held,
        nativeAuthoredUpdatePublicMarkPolicy: NativeAuthoredUpdatePublicMarkPolicy = .held,
        authoredZIPOriginalUpdateNativePolicy: AuthoredZIPOriginalUpdateNativePolicy = .held,
        authoredTAROriginalUpdatePolicy: AuthoredTAROriginalUpdatePolicy = .held,
        authoredTARGzipOriginalUpdatePolicy: AuthoredTARGzipOriginalUpdatePolicy = .held,
        authoredTARBzip2OriginalUpdatePolicy: AuthoredTARBzip2OriginalUpdatePolicy = .held,
        authoredTARXZOriginalUpdatePolicy: AuthoredTAROriginalUpdatePolicy = .held,
        receivedDownloadPublicQuarantinePolicy: ReceivedDownloadPublicQuarantinePolicy = .held,
        zipOneFilePublicExtractionPolicy: ZIPOneFilePublicExtractionPolicy = .held,
        tarOneFilePublicExtractionPolicy: TAROneFilePublicExtractionPolicy = .held,
        receivedFolderPublicQuarantinePolicy: ReceivedFolderPublicQuarantinePolicy = .held,
        zipTreePublicExtractionPolicy: ZIPTreePublicExtractionPolicy = .held,
        tarTreePublicExtractionPolicy: TARTreePublicExtractionPolicy = .held
    ) {
        self.init(journalDirectory: journalDirectory, hooks: RecoveryHooks(),
                  copyExecutionAuthorization: .closed, qualifiedCopyPreview: qualifiedCopyPreview,
                  protecting: protecting, activity: activity,
                  authoredZIPMetadataPolicy: authoredZIPMetadataPolicy,
                  strictPortableTARCreationPolicy: strictPortableTARCreationPolicy,
                  tarGzipCreationPolicy: tarGzipCreationPolicy,
                  tarBzip2CreationPolicy: tarBzip2CreationPolicy,
                  tarXZCreationPolicy: tarXZCreationPolicy,
                  nativeAuthoredCreatePublicMarkPolicy: nativeAuthoredCreatePublicMarkPolicy,
                  nativeAuthoredUpdatePublicMarkPolicy: nativeAuthoredUpdatePublicMarkPolicy,
                  authoredZIPOriginalUpdateNativePolicy: authoredZIPOriginalUpdateNativePolicy,
                  authoredTAROriginalUpdatePolicy: authoredTAROriginalUpdatePolicy,
                  authoredTARGzipOriginalUpdatePolicy: authoredTARGzipOriginalUpdatePolicy,
                  authoredTARBzip2OriginalUpdatePolicy: authoredTARBzip2OriginalUpdatePolicy,
                  authoredTARXZOriginalUpdatePolicy: authoredTARXZOriginalUpdatePolicy,
                  downloadAdoptionPolicy: .held,
                  receivedDownloadPublicQuarantinePolicy: receivedDownloadPublicQuarantinePolicy,
                  zipOneFilePublicExtractionPolicy: zipOneFilePublicExtractionPolicy,
                  tarOneFilePublicExtractionPolicy: tarOneFilePublicExtractionPolicy,
                  receivedFolderPublicQuarantinePolicy: receivedFolderPublicQuarantinePolicy,
                  zipTreePublicExtractionPolicy: zipTreePublicExtractionPolicy,
                  tarTreePublicExtractionPolicy: tarTreePublicExtractionPolicy,
                  nativeTrashDirectoryAdmission: .additiveRootOnlyCandidate)
    }
    #endif
    #if DEBUG
    /// Exercise a capacity refusal on the actual private Copy path. The
    /// generated queue owns this root and submits only its fixture file.
    @_spi(Qualification) public convenience init(qualifyingPrivateCopyCapacityIn root: URL) throws {
        let anchor = try DirectoryAnchor(root, resolve: false)
        guard root.pathComponents.contains(".build"),
              try OperationJournal.read(name: ".fixture-owner", anchor: anchor) == Data("mac-explorer-queue-verification-v1".utf8)
        else { throw FileOperationFailure.invalidRequest }
        let state = root.appendingPathComponent("capacity-copy-state", isDirectory: true)
        var hooks = RecoveryHooks()
        hooks.copyFaults.beforeNativeCopy = { _, output in
            var byte: UInt8 = 0x2a
            guard write(output, &byte, 1) == 1 else { throw posixFailure() }
            throw FileOperationFailure.outOfSpace
        }
        self.init(journalDirectory: state.appendingPathComponent("journal", isDirectory: true), hooks: hooks,
            protecting: [state], prefersPrivateTransferStorage: true)
    }

    /// Stop the generated grouped Copy after its first verified publication,
    /// then stop its first Undo before writing the inverse intent.
    @_spi(Qualification) public convenience init(qualifyingPrivateCopyStopIn root: URL) throws {
        let anchor = try DirectoryAnchor(root, resolve: false)
        guard root.pathComponents.contains(".build"),
              try OperationJournal.read(name: ".fixture-owner", anchor: anchor) == Data("mac-explorer-queue-verification-v1".utf8)
        else { throw FileOperationFailure.invalidRequest }
        let state = root.appendingPathComponent("stopped-private-copy-state", isDirectory: true)
        var hooks = RecoveryHooks()
        hooks.groupedCopy.checkpoint = { point, cancellation in
            if point.stage == .memberSynced && point.memberOrdinal == 0 { cancellation.cancel() }
        }
        let shouldStopUndo = Mutex(true)
        hooks.groupedRecovery.checkpoint = { point, cancellation in
            guard point.stage == .reverseIntentWillCommit else { return }
            let stop = shouldStopUndo.withLock { requested in
                defer { requested = false }
                return requested
            }
            if stop { cancellation.cancel() }
        }
        self.init(journalDirectory: state.appendingPathComponent("journal", isDirectory: true), hooks: hooks,
            protecting: [state], prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
    }

    /// Leave the fourth generated publication for explicit History confirmation, or reject the first manifest commit.
    @_spi(Qualification) public convenience init(qualifyingPrivateCopyReviewIn root: URL,
                                                 rollingBackFirstManifest: Bool = false) throws {
        let anchor = try DirectoryAnchor(root, resolve: false)
        guard root.pathComponents.contains(".build"),
              try OperationJournal.read(name: ".fixture-owner", anchor: anchor) == Data("mac-explorer-queue-verification-v1".utf8)
        else { throw FileOperationFailure.invalidRequest }
        let stateName = rollingBackFirstManifest ? "refused-private-copy-state" : "reviewed-private-copy-state"
        let state = root.appendingPathComponent(stateName, isDirectory: true)
        var hooks = RecoveryHooks()
        if rollingBackFirstManifest {
            let refuseCommit = Mutex(false)
            hooks.groupedCopy.checkpoint = { point, _ in
                if point.stage == .manifestWillCommit { refuseCommit.withLock { $0 = true } }
            }
            hooks.journalHooks.beforeSaveCommit = {
                let shouldRefuse = refuseCommit.withLock { pending in
                    let requested = pending
                    pending = false
                    return requested
                }
                if shouldRefuse { throw FileOperationFailure.accessDenied }
            }
        } else {
            hooks.groupedCopy.checkpoint = { point, _ in
                if point.stage == .memberPublished && point.memberOrdinal == 3 { throw FileOperationFailure.ioFailure }
            }
        }
        self.init(journalDirectory: state.appendingPathComponent("journal", isDirectory: true), hooks: hooks,
            protecting: [state], prefersPrivateTransferStorage: true, automaticallyGroupsPrivateCopies: true)
    }
    #endif
    internal init(journalDirectory: URL, hooks: RecoveryHooks, legacy: LocalFileOperations = LocalFileOperations(),
                  copyExecutionAuthorization: CopyExecutionAuthorization? = nil,
                  qualifiedCopyPreview: QualifiedCopyPreviewScope? = nil,
                  protecting: [URL] = [],
                  activity: (@Sendable () throws -> any Sendable)? = nil,
                  prefersPrivateTransferStorage: Bool = false,
                  automaticallyGroupsPrivateCopies: Bool = false,
                  prefersSparsePrivateCopies: Bool = false,
                  archiveFixtureRoot: URL? = nil,
                  archiveFixturePhase: ArchiveFixturePhase? = nil,
                  archiveFixtureOperations: ArchiveFixtureOperations = .authored,
                  archiveFixtureBaselineBytes: UInt64 = 0,
                  authoredZIPMetadataPolicy: AuthoredZIPMetadataPolicy = .exactSource,
                  strictPortableTARCreationPolicy: StrictPortableTARCreationPolicy = .held,
                  tarGzipCreationPolicy: TARGzipCreationPolicy = .held,
                  tarBzip2CreationPolicy: TARBzip2CreationPolicy = .held,
                  tarXZCreationPolicy: TARXZCreationPolicy = .held,
                  tarXZExtractionPolicy: TARXZExtractionPolicy = .held,
                  nativeAuthoredCreatePublicMarkPolicy: NativeAuthoredCreatePublicMarkPolicy = .held,
                  nativeAuthoredUpdatePublicMarkPolicy: NativeAuthoredUpdatePublicMarkPolicy = .held,
                  authoredZIPOriginalUpdateNativePolicy: AuthoredZIPOriginalUpdateNativePolicy = .held,
                  authoredTAROriginalUpdatePolicy: AuthoredTAROriginalUpdatePolicy = .held,
                  authoredTARGzipOriginalUpdatePolicy: AuthoredTARGzipOriginalUpdatePolicy = .held,
                  authoredTARBzip2OriginalUpdatePolicy: AuthoredTARBzip2OriginalUpdatePolicy = .held,
                  authoredTARXZOriginalUpdatePolicy: AuthoredTAROriginalUpdatePolicy = .held,
                  downloadAdoptionPolicy: DownloadAdoptionPolicy = .held,
                  receivedDownloadPublicQuarantinePolicy: ReceivedDownloadPublicQuarantinePolicy = .held,
                  zipOneFilePublicExtractionPolicy: ZIPOneFilePublicExtractionPolicy = .held,
                  tarOneFilePublicExtractionPolicy: TAROneFilePublicExtractionPolicy = .held,
                  receivedFolderPublicQuarantinePolicy: ReceivedFolderPublicQuarantinePolicy = .held,
                  zipTreePublicExtractionPolicy: ZIPTreePublicExtractionPolicy = .held,
                  tarTreePublicExtractionPolicy: TARTreePublicExtractionPolicy = .held,
                  nativeTrashDirectoryAdmission: NativeTrashDirectoryAdmission = .strict,
                  nativeTrashPolicy: NativeTrashMutationPolicy = .existingVerifiedPaths,
                  localTextRetirementPolicy: LocalTextRetirementPolicy = .legacyVerifiedPaths) {
        directory = journalDirectory
        // Only a configured, already-protected application state directory may
        // hold sibling payloads. A bad optional child must not block other work.
        self.prefersPrivateTransferStorage = prefersPrivateTransferStorage && protecting.contains {
            OperationJournal.sameURLRepresentation($0, journalDirectory.deletingLastPathComponent())
        }
        self.automaticallyGroupsPrivateCopies = self.prefersPrivateTransferStorage && automaticallyGroupsPrivateCopies
        self.prefersSparsePrivateCopies = self.prefersPrivateTransferStorage && prefersSparsePrivateCopies
        protectedLocations = protecting
        self.archiveFixtureRoot = archiveFixtureRoot
        self.archiveFixturePhase = archiveFixturePhase
        self.archiveFixtureOperations = archiveFixtureOperations
        self.archiveFixtureBaselineBytes = archiveFixtureBaselineBytes
        if archiveFixtureOperations == .publicTARExtraction,
           archiveFixtureBaselineBytes > 0, archiveFixtureBaselineBytes <= 3 << 20 {
            tarFixtureReservedBytes = archiveFixtureBaselineBytes + (256 << 10)
        }
        self.legacy = legacy
        self.activity = activity
        let localUndoOrder = LocalUndoOrder()
        self.localUndoOrder = localUndoOrder
        var boundHooks = hooks
        boundHooks.journalHooks.localUndoRecordCreated = { localUndoOrder.record($0, in: $1) }
        self.hooks = boundHooks
        self.qualifiedCopyPreview = qualifiedCopyPreview
        self.copyExecutionAuthorization = copyExecutionAuthorization ?? (hooks.groupedCopy.qualification == nil ? .closed : .legacyQualification)
        self.authoredZIPMetadataPolicy = authoredZIPMetadataPolicy
        self.strictPortableTARCreationPolicy = strictPortableTARCreationPolicy
        self.tarGzipCreationPolicy = tarGzipCreationPolicy
        self.tarBzip2CreationPolicy = tarBzip2CreationPolicy
        self.tarXZCreationPolicy = tarXZCreationPolicy
        self.tarXZExtractionPolicy = tarXZExtractionPolicy
        self.nativeAuthoredCreatePublicMarkPolicy = nativeAuthoredCreatePublicMarkPolicy
        self.nativeAuthoredUpdatePublicMarkPolicy = nativeAuthoredUpdatePublicMarkPolicy
        self.authoredZIPOriginalUpdateNativePolicy = authoredZIPOriginalUpdateNativePolicy
        self.authoredTAROriginalUpdatePolicy = authoredTAROriginalUpdatePolicy
        self.authoredTARGzipOriginalUpdatePolicy = authoredTARGzipOriginalUpdatePolicy
        self.authoredTARBzip2OriginalUpdatePolicy = authoredTARBzip2OriginalUpdatePolicy
        self.authoredTARXZOriginalUpdatePolicy = authoredTARXZOriginalUpdatePolicy
        self.downloadAdoptionPolicy = downloadAdoptionPolicy
        self.receivedDownloadPublicQuarantinePolicy = receivedDownloadPublicQuarantinePolicy
        self.zipOneFilePublicExtractionPolicy = zipOneFilePublicExtractionPolicy
        self.tarOneFilePublicExtractionPolicy = tarOneFilePublicExtractionPolicy
        self.receivedFolderPublicQuarantinePolicy = receivedFolderPublicQuarantinePolicy
        self.zipTreePublicExtractionPolicy = zipTreePublicExtractionPolicy
        self.tarTreePublicExtractionPolicy = tarTreePublicExtractionPolicy
        self.nativeTrashDirectoryAdmission = nativeTrashDirectoryAdmission
        self.nativeTrashPolicy = nativeTrashPolicy
        self.localTextRetirementPolicy = localTextRetirementPolicy
        queue = OperationQueue()
        queue.name = "MacExplorer.RecoverableOperations"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
    }

    /// Check before reading a selected source and again at each archive
    /// mutation/reversal. Every parent component below the private fixture
    /// root must still be an owned directory, not a symlink or alias outside
    /// the generated case. The existing entry and parent identity checks then
    /// guard changes between plan and commit.
    internal func requireArchiveFixturePaths(_ paths: [URL]) throws {
        guard let root = archiveFixtureRoot else { return }
        guard root.isFileURL, root.path == root.standardizedFileURL.path else {
            throw FileOperationFailure.invalidRequest
        }
        var ancestor = root
        var privateDepth = 0
        while ancestor.path != "/" {
            var facts = stat()
            guard lstat(ancestor.path, &facts) == 0,
                  facts.st_mode & S_IFMT == S_IFDIR,
                  privateDepth >= 3 || facts.st_uid == geteuid() && facts.st_mode & 0o077 == 0 else {
                throw FileOperationFailure.invalidRequest
            }
            ancestor.deleteLastPathComponent()
            privateDepth += 1
        }
        let rootPath = root.path
        for path in paths {
            guard path.isFileURL, path.path == path.standardizedFileURL.path,
                  path.path.hasPrefix(rootPath + "/") else { throw FileOperationFailure.invalidRequest }
            var parent = path.deletingLastPathComponent()
            while parent.path != rootPath {
                guard parent.path.hasPrefix(rootPath + "/") else { throw FileOperationFailure.invalidRequest }
                var facts = stat()
                guard lstat(parent.path, &facts) == 0,
                      facts.st_mode & S_IFMT == S_IFDIR, facts.st_uid == geteuid() else {
                    throw FileOperationFailure.invalidRequest
                }
                parent.deleteLastPathComponent()
            }
            var item = stat()
            if lstat(path.path, &item) == 0 {
                guard item.st_uid == geteuid(),
                      item.st_mode & S_IFMT == S_IFDIR
                        || item.st_mode & S_IFMT == S_IFREG && item.st_nlink == 1 else {
                    throw FileOperationFailure.invalidRequest
                }
            } else if errno != ENOENT { throw FileOperationFailure.invalidRequest }
        }
    }

    /// The six signed promise deliveries start from exactly three archives
    /// and three Finder parents. Reserve four possible Finder metadata files
    /// (one at the root and one per parent), leaving 86 produced nodes under
    /// the 96-entry scope. Their full 64 KiB allowances and the exact sealed
    /// source bytes are reserved before any output is planned.
    internal func requireTARFixturePreview(_ preview: ArchiveProductionPreview) throws {
        guard archiveFixtureRoot != nil, archiveFixtureOperations == .publicTARExtraction else { return }
        guard archiveFixtureBaselineBytes > 0, archiveFixtureBaselineBytes <= 3 << 20,
              let largest = preview.largestFileBytes, largest <= 1 << 20,
              preview.logicalBytes <= (4 << 20) - archiveFixtureBaselineBytes - (256 << 10),
              preview.files >= 0, preview.folders >= 0,
              preview.files <= 86, preview.folders <= 86 - preview.files else {
            throw FileOperationFailure.unsupported
        }
    }
    internal func reserveTARFixturePreview(_ preview: ArchiveProductionPreview) throws {
        guard archiveFixtureRoot != nil, archiveFixtureOperations == .publicTARExtraction else { return }
        try requireTARFixturePreview(preview)
        try admissionLock.withLock {
            guard tarFixtureReservedBytes <= (4 << 20) - preview.logicalBytes,
                  tarFixtureReservedNodes <= 86 - (preview.files + preview.folders) else {
                throw FileOperationFailure.unsupported
            }
            tarFixtureReservedBytes += preview.logicalBytes
            tarFixtureReservedNodes += preview.files + preview.folders
        }
    }

    public func observeSelection(_ urls: [URL], preventingMaterialization: Bool = false) async throws -> FileOperationSelection {
        try await worker(archiveAction: .read, preventingMaterialization: preventingMaterialization) { cancellation in
            guard !urls.isEmpty, urls.count <= OperationJournal.maximumInputs else { throw FileOperationFailure.invalidRequest }
            try self.requireArchiveFixturePaths(urls)
            let observed = try urls.map { url in try cancellation.check(); return try observeObject(url) }
            return FileOperationSelection(urls: observed.map(\.url), identities: observed.map(\.snapshot))
        }
    }
    public func observeDirectory(_ url: URL) async throws -> FileOperationSelection {
        try await worker { cancellation in
            try cancellation.check()
            let anchor = try DirectoryAnchor(url)
            return FileOperationSelection(urls: [anchor.url], identities: [anchor.identity])
        }
    }

    public func prepareTransfer(sources: [URL], destinationDirectory: URL, move: Bool,
                                observing selection: FileOperationSelection? = nil,
                                metadataPolicy: TransferMetadataPolicy = .strict,
                                copyExecution: CopyExecutionRequest = .standard,
                                requireVacantDestination: Bool = false,
                                chosenCloudRoots: [URL] = [],
                                progress: (@Sendable (OperationProgress) -> Void)? = nil) async throws -> TransferPlan {
        let reporter = OperationProgressReporter(callback: progress)
        let cloud = OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots)
        do {
            let plan = try await worker(progress: reporter, preventingMaterialization: true) { cancellation in
                try self.prepare(sources: sources, destination: destinationDirectory, move: move, observing: selection,
                    metadataPolicy: metadataPolicy, copyExecution: copyExecution,
                    requireVacantDestination: requireVacantDestination, cloudAccess: cloud, cancellation: cancellation)
            }
            reporter.flush(); return plan
        } catch { reporter.finish(success: false); throw error }
    }

    public func perform(_ plan: TransferPlan, resolutions: [UUID: TransferConflictResolution] = [:],
                        chosenCloudRoots: [URL] = [],
                        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        let reporter = plan.progressReporter.next(callback: progress)
        let scopedPlan: TransferPlan = {
            var value = plan
            value.cloudAccess = plan.cloudAccess.including(chosenCloudRoots)
            return value
        }()
        let result: RecoverableOperationResult
        do {
            result = try await worker(progress: reporter, preventingMaterialization: true) { cancellation in
                #if DEBUG
                try self.validateGeneratedResponsivenessCapability(sources: plan.sources,
                    destination: plan.destinationDirectory, move: plan.isMove,
                    metadataPolicy: plan.metadataPolicy, cancellation: cancellation)
                #endif
                try self.validateCopyExecutionSession(locations: plan.entries.flatMap { [$0.source, $0.destination] },
                                                      directories: [plan.destinationDirectory])
                return self.execute(scopedPlan, resolutions: resolutions, cancellation: cancellation)
            }
        } catch {
            // Admission and validation can throw before execute. The nonthrowing
            // executor returns its own outcome once file or journal work begins.
            result = failure(error, sources: plan.sources, transferIsSettled: true)
        }
        reporter.finish(success: result.result.disposition == .succeeded && result.recordID != nil)
        return result
    }

    public func perform(_ request: FileOperationRequest, observing selection: FileOperationSelection? = nil,
                        metadataPolicy: TransferMetadataPolicy = .strict,
                        chosenCloudRoots: [URL] = [],
                        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        let reporter = OperationProgressReporter(callback: progress)
        let cloud = OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots)
        let result: RecoverableOperationResult
        do {
            result = try await worker(progress: reporter, preventingMaterialization: true) { cancellation in
                let locations: [URL]
                let directories: [URL]
                switch request {
                case .copy(let sources, let destination), .move(let sources, let destination): locations = sources + [destination]; directories = [destination]
                case .moveObserved(let selection, let destination): locations = selection.urls + [destination]; directories = [destination]
                case .createFolder(let parent, _): locations = [parent]; directories = [parent]
                case .rename(let source, _): locations = [source]; directories = []
                case .trash(let sources): locations = sources; directories = []
                }
                if case .generatedFixture = self.copyExecutionAuthorization {
                    switch request {
                    case .copy, .move, .moveObserved: break
                    default: throw FileOperationFailure.unsupported
                    }
                }
                try self.validateCopyExecutionSession(locations: locations, directories: directories)
                switch request {
                case .copy(let sources, let destination), .move(let sources, let destination):
                    let moving: Bool = if case .move = request { true } else { false }
                    let plan = try self.prepare(sources: sources, destination: destination, move: moving, observing: selection,
                        metadataPolicy: metadataPolicy, cloudAccess: cloud, cancellation: cancellation)
                    return self.execute(plan, resolutions: [:], cancellation: cancellation)
                case .moveObserved(let cut, let destination):
                    let plan = try self.prepare(sources: cut.urls, destination: destination, move: true,
                        observing: selection.map { cut.combining($0) } ?? cut, metadataPolicy: metadataPolicy,
                        cloudAccess: cloud, cancellation: cancellation)
                    return self.execute(plan, resolutions: [:], cancellation: cancellation)
                case .createFolder(let parent, let name):
                    return self.simple(source: nil, parent: parent, name: name, observing: selection, cancellation: cancellation,
                                       ordinaryCloudAccess: cloud)
                case .rename(let source, let name):
                    return self.sameParentRename(source: source, name: name, observing: selection, cancellation: cancellation)
                        ?? self.simple(source: source, parent: source.deletingLastPathComponent(), name: name, observing: selection, cancellation: cancellation)
                case .trash(let sources):
                    guard self.nativeTrashPolicy != .held else { throw FileOperationFailure.unsupported }
                    return self.trash(sources, observing: selection, cancellation: cancellation,
                                      ordinaryCloudAccess: cloud)
                }
            }
        } catch { result = failure(error, sources: request.sources) }
        // A verified exact-spelling Rename no-op has no journal mutation or Undo.
        let renameNoOp: Bool = if case .rename = request { result.recordID == nil && result.result.disposition == .succeeded } else { false }
        reporter.finish(success: result.result.disposition == .succeeded && (result.recordID != nil || renameNoOp))
        return result
    }

    /// Passive inspection never creates, imports, upgrades or recovers storage.
    public func inspectExistingHistory(after: UUID? = nil, limit: Int = 64,
                                       acknowledging: Set<OperationReviewAcknowledgement> = []) async throws -> OperationRecoveryInspection {
        try await inspectExistingHistory(after: after, limit: limit, acknowledging: acknowledging, page: .history)
    }

    @_spi(ApplicationOwnership)
    public func inspectExistingHistory(after: UUID? = nil, limit: Int = 64,
        acknowledging: Set<OperationReviewAcknowledgement> = [], page: OperationRecoveryPage) async throws -> OperationRecoveryInspection {
        try await worker(archiveAction: .read) { cancellation in
            let adoptionUndoHint: Bool
            switch self.downloadAdoptionPolicy {
            case .held: adoptionUndoHint = false
            case .sourceQualification: adoptionUndoHint = true
            }
            return try OperationHistoryInspector.inspect(self.directory, after: after, limit: limit,
                cancellation: cancellation, allowDownloadAdoptionUndoHint: adoptionUndoHint,
                nativeArchiveUpdateVersions: self.admittedNativeArchiveUpdateVersions,
                allowPublicDownloadUndoHint: self.receivedDownloadPublicQuarantinePolicy == .sourceQualification,
                allowPublicZIPExtractionUndoHint: self.zipOneFilePublicExtractionPolicy == .sourceQualification,
                allowPublicTARExtractionUndoHint: self.tarOneFilePublicExtractionPolicy == .sourceQualification,
                allowReceivedFolderUndoHint: self.receivedFolderPublicQuarantinePolicy == .sourceQualification,
                allowZIPTreeUndoHint: self.zipTreePublicExtractionPolicy == .sourceQualification,
                allowTARTreeUndoHint: self.tarTreePublicExtractionPolicy == .sourceQualification,
                acknowledging: acknowledging, page: page)
        }
    }

    /// Explicit writable history preparation. Passive callers use inspectExistingHistory.
    public func recoveryRecords(after: UUID? = nil, limit: Int = 64) async throws -> OperationRecoveryInspection {
        try await worker(archiveAction: .read) { cancellation in
            let journal = try OperationJournal(self.directory, hooks: self.hooks.journalHooks, cancellation: cancellation)
            let page = try journal.inspectSummaries(after: after, limit: limit,
                nativeArchiveUpdateVersions: self.admittedNativeArchiveUpdateVersions,
                allowPublicDownloadUndoHint: self.receivedDownloadPublicQuarantinePolicy == .sourceQualification,
                allowPublicZIPExtractionUndoHint: self.zipOneFilePublicExtractionPolicy == .sourceQualification,
                allowPublicTARExtractionUndoHint: self.tarOneFilePublicExtractionPolicy == .sourceQualification,
                allowReceivedFolderUndoHint: self.receivedFolderPublicQuarantinePolicy == .sourceQualification,
                allowZIPTreeUndoHint: self.zipTreePublicExtractionPolicy == .sourceQualification,
                allowTARTreeUndoHint: self.tarTreePublicExtractionPolicy == .sourceQualification)
            let unfinished = try? journal.unfinishedCount()
            return OperationRecoveryInspection(records: page.records, refusedEntries: page.refused,
                nextCursor: page.next, unfinishedCount: unfinished ?? 0,
                readiness: journal.inspectionReadiness, unfinishedCountIsComplete: unfinished != nil)
        }
    }

    /// A validated committed single-output record identifies the exact output
    /// parent whose folder scope may be needed for cold Undo. Authored Create
    /// ZIP/TAR and disk image creation use the v3 checked publication shape.
    /// This passive read neither opens that destination nor changes history;
    /// Undo repeats all live checks.
    public func undoAccessRequirement(recordID: UUID) async throws -> OperationUndoAccessRequirement? {
        try await worker(archiveAction: .read) { cancellation in
            let catalog = try OperationHistoryInspector.record(self.directory, id: recordID,
                                                               cancellation: cancellation)
            let record: JournalRecord
            switch catalog {
            case .treeV3(let value) where value.operation == ReceivedItemOrigin.diskImageCreation.fileHistoryTitle
                || value.operation == ReceivedItemOrigin.syncedTextCopy.fileHistoryTitle
                || value.operation == ReceivedItemOrigin.syncedMediaCopy.fileHistoryTitle
                || AuthoredArchiveFormat.allCases.contains(where: { $0.creationLabel.title == value.operation }):
                // v3 also records other file work. The title alone is not a
                // sufficient reason to ask the user for destination access.
                let prefix = ".mac-explorer-recovery-"
                guard value.areas.count == 1, value.steps.count == 1, let area = value.areas.first,
                      let step = value.steps.first, let after = step.after else {
                    throw FileOperationFailure.recoveryUncertain
                }
                let stageParent = area.url.deletingLastPathComponent()
                let besideOutput = OperationJournal.sameURLRepresentation(stageParent, step.destination.deletingLastPathComponent())
                let inAppState = OperationJournal.sameURLRepresentation(stageParent, PrivateTransferStorage.url(for: self.directory))
                    && self.protectedLocations.contains {
                        OperationJournal.sameURLRepresentation($0, self.directory.deletingLastPathComponent())
                    }
                guard value.trashIntents.isEmpty, area.stagingProof == nil,
                      area.url.lastPathComponent.hasPrefix(prefix),
                      UUID(uuidString: String(area.url.lastPathComponent.dropFirst(prefix.count)))?.uuidString
                          == String(area.url.lastPathComponent.dropFirst(prefix.count)),
                      step.before.identity.type == S_IFREG, after.identity.type == S_IFREG,
                      step.before.identity.sameObject(as: after.identity),
                      step.sourceParent.sameObject(as: area.identity),
                      step.destinationParent.device == area.identity.device,
                      OperationJournal.sameURLRepresentation(step.source, area.url.appendingPathComponent("payload")),
                      besideOutput || inAppState,
                      value.locations.contains(where: { OperationJournal.sameURLRepresentation($0, area.url) }),
                      value.locations.contains(where: { OperationJournal.sameURLRepresentation($0, step.destination) })
                else { throw FileOperationFailure.recoveryUncertain }
                record = value
            case .receivedPublicDownloadV14(let value):
                guard self.receivedDownloadPublicQuarantinePolicy == .sourceQualification else {
                    throw FileOperationFailure.unsupported
                }
                record = value
            case .publicZIPExtractionFileV15(let value):
                guard self.zipOneFilePublicExtractionPolicy == .sourceQualification else {
                    throw FileOperationFailure.unsupported
                }
                record = value
            case .publicTARExtractionFileV17(let value):
                guard self.tarOneFilePublicExtractionPolicy == .sourceQualification else {
                    throw FileOperationFailure.unsupported
                }
                record = value
            case .publicProducedTreeV16(let value):
                guard let purpose = value.producedTreeV16 else { throw FileOperationFailure.recoveryUncertain }
                switch purpose {
                case .receivedFolder:
                    guard self.receivedFolderPublicQuarantinePolicy == .sourceQualification else {
                        throw FileOperationFailure.unsupported
                    }
                case .zipExtraction:
                    guard self.zipTreePublicExtractionPolicy == .sourceQualification else {
                        throw FileOperationFailure.unsupported
                    }
                case .tarExtraction:
                    guard self.tarTreePublicExtractionPolicy == .sourceQualification else {
                        throw FileOperationFailure.unsupported
                    }
                }
                record = value
            default: return nil
            }
            if self.archiveFixtureRoot != nil {
                switch self.archiveFixtureOperations {
                case .authored:
                    guard ["Create ZIP", "Create TAR", "Create TAR.gz", "Create TAR.bz2"].contains(record.operation)
                        || ArchiveUpdateProfile.isUpdate(record.version)
                            && record.operation == ArchiveUpdateProfile.title(version: record.version) else {
                        throw FileOperationFailure.unsupported
                    }
                case .publicTARExtraction:
                    guard record.operation == "Extract TAR",
                          record.version == 17
                            || record.version == 16
                                && record.producedTreeV16?.isTARExtraction == true else {
                        throw FileOperationFailure.unsupported
                    }
                }
            }
            try self.requireArchiveFixturePaths(record.locations
                + record.steps.flatMap { [$0.source, $0.destination] }
                + record.areas.map(\.url))
            guard record.state == "committed", record.steps.count == 1,
                  let step = record.steps.first, step.after != nil, !step.undone else {
                throw FileOperationFailure.recoveryUncertain
            }
            if let area = record.areas.first {
                _ = try PrivateTransferStorage.recordedProductionRoot(for: area, journalDirectory: self.directory,
                    protecting: self.protectedLocations)
            }
            return OperationUndoAccessRequirement(recordID: recordID,
                directory: step.destination.deletingLastPathComponent())
        }
    }

    public func undo(recordID: UUID, chosenCloudRoots: [URL] = [],
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        await reverse(recordID: recordID, recovering: false, chosenCloudRoots: chosenCloudRoots, progress: progress)
    }

    @_spi(ApplicationOwnership)
    public func undo(checked record: OperationRecoveryRecord, chosenCloudRoots: [URL] = [],
        requiringApplicationGroup: Bool = false,
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        guard let catalog = record.localUndoCatalog else { return failure(FileOperationFailure.sourceChanged, transferIsSettled: true) }
        return await reverse(recordID: record.id, recovering: false, chosenCloudRoots: chosenCloudRoots,
            requiringApplicationGroup: requiringApplicationGroup, matchingCatalog: catalog, progress: progress)
    }

    @_spi(ApplicationOwnership)
    public func undoApplicationGroupedCopy(recordID: UUID, chosenCloudRoots: [URL],
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        await reverse(recordID: recordID, recovering: false, chosenCloudRoots: chosenCloudRoots,
                      requiringApplicationGroup: true, progress: progress)
    }

    public func restoreOwnedTrashEntry(_ plan: OwnedTrashRestorePlan, chosenCloudRoots: [URL] = [],
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        await reverse(recordID: plan.recordID, recovering: false, selectedTrashRestore: plan,
                      chosenCloudRoots: chosenCloudRoots, progress: progress)
    }
    public func recover(recordID: UUID, chosenCloudRoots: [URL] = [],
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        await reverse(recordID: recordID, recovering: true, chosenCloudRoots: chosenCloudRoots, progress: progress)
    }
    /// Restore only a v13 old ZIP whose first rename and native-security checks
    /// were durably acknowledged before any replacement intent existed.
    public func restoreInterruptedOriginalZIP(recordID: UUID,
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        await restoreInterruptedOriginalArchive(recordID: recordID, progress: progress)
    }
    /// Format admission is checked against the persisted v13 ZIP or v18 TAR
    /// record, before any retained original can be restored.
    public func restoreInterruptedOriginalArchive(recordID: UUID,
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        await reverse(recordID: recordID, recovering: true,
            restoringInterruptedOriginalZIP: true, progress: progress)
    }
    func reverse(recordID: UUID, recovering: Bool,
        restoringInterruptedOriginalZIP: Bool = false,
        selectedTrashRestore: OwnedTrashRestorePlan? = nil,
        chosenCloudRoots: [URL] = [],
        requiringApplicationGroup: Bool = false,
        matchingCatalog: LocalUndoCatalogIdentity? = nil,
        progress: (@Sendable (OperationProgress) -> Void)?) async -> RecoverableOperationResult {
        let reporter = OperationProgressReporter(callback: progress)
        let result = await reverseWorker(recordID: recordID, recovering: recovering,
            restoringInterruptedOriginalZIP: restoringInterruptedOriginalZIP,
            selectedTrashRestore: selectedTrashRestore, chosenCloudRoots: chosenCloudRoots,
            requiringApplicationGroup: requiringApplicationGroup, matchingCatalog: matchingCatalog, reporter: reporter)
        reporter.finish(success: result.result.disposition == .succeeded && result.recordID != nil)
        return result
    }
    func reverseWorker(recordID: UUID, recovering: Bool,
        restoringInterruptedOriginalZIP: Bool, selectedTrashRestore: OwnedTrashRestorePlan?,
        chosenCloudRoots: [URL], requiringApplicationGroup: Bool,
        matchingCatalog: LocalUndoCatalogIdentity?,
        reporter: OperationProgressReporter) async -> RecoverableOperationResult {
        do {
            return try await worker(progress: reporter, archiveAction: .inverse,
                                    preventingMaterialization: selectedTrashRestore != nil) { cancellation in
                reporter.begin(.verifying)
                if let plan = selectedTrashRestore {
                    guard self.archiveFixtureRoot == nil, plan.engine == self.continuationSession,
                          plan.claim.consume() else { throw FileOperationFailure.invalidRequest }
                }
                let journal: OperationJournal
                let selected: OperationCatalogRecord?
                do {
                    // Server-tab Undo carries the exact catalog of the observed
                    // local candidate through the writer's native reopen.
                    let existing = try matchingCatalog.map { expected in
                        let history = try SelectionGroupHistoryIdentity(self.directory)
                        guard expected.matches(history) else { throw FileOperationFailure.sourceChanged }
                        return history
                    }
                    journal = try OperationJournal(self.directory, hooks: self.hooks.journalHooks, cancellation: cancellation,
                        existingHistory: existing)
                    selected = try journal.inspectCatalogRecord(recordID)
                    if existing != nil, selected == nil { throw FileOperationFailure.sourceChanged }
                } catch {
                    if matchingCatalog != nil { return self.failure(error, transferIsSettled: true) }
                    throw error
                }
                if case .groupedCopyV1? = selected {
                    guard selectedTrashRestore == nil, self.archiveFixtureRoot == nil else { throw FileOperationFailure.unsupported }
                    // Restore Original State is the legacy inverse action, never
                    // authority to confirm or replay grouped Copy recovery.
                    guard !recovering, let edit = try journal.openGroupedEdit(recordID) else { throw FileOperationFailure.unsupported }
                    if requiringApplicationGroup {
                        guard self.automaticallyGroupsPrivateCopies, edit.snapshot.head.permitsDirectApplicationUndo else {
                            throw FileOperationFailure.sourceChanged
                        }
                    }
                    return try withoutMaterialization {
                        let cloud = requiringApplicationGroup ? OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots) : nil
                        if let cloud {
                            let namespace = try GroupedCopyFilesystemEvidence.recoveryNamespace(edit.snapshot,
                                journalDirectory: self.directory, protecting: self.protectedLocations)
                            try cloud.requireDirectory(namespace.destination)
                            try cloud.requireDirectory(namespace.stagingParent)
                        }
                        return self.reverseGroupedCopy(edit, journal: journal, cancellation: cancellation, cloud: cloud)
                    }
                }
                guard !requiringApplicationGroup else { throw FileOperationFailure.unsupported }
                if case .textRevisionV3(let record)? = selected {
                    guard selectedTrashRestore == nil, self.archiveFixtureRoot == nil else { throw FileOperationFailure.unsupported }
                    guard !recovering else { throw FileOperationFailure.unsupported }
                    return self.reverseLocalTextV2(record, journal: journal, cancellation: cancellation)
                }
                guard let record = try journal.openEdit(recordID) else { throw FileOperationFailure.recoveryUncertain }
                guard !record.snapshot.creationDidNotPublish,
                      !record.snapshot.hasSettledTransferBeforePublication || record.steps.contains(where: { $0.after != nil && !$0.undone })
                else { throw FileOperationFailure.invalidRequest }
                if let plan = selectedTrashRestore {
                    guard record.snapshot.owner == plan.journalOwner, record.revision == plan.revision else {
                        throw FileOperationFailure.sourceChanged
                    }
                    try OwnedTrashPolicy.requireSelectedRestore(record.snapshot, at: plan.entry.id, alternateName: plan.alternateName)
                }
                let restoringNativeTrash = !recovering && record.snapshot.operation == "Move to Trash"
                    && [11, 12].contains(record.snapshot.version)
                let ordinaryTransfer = ["Copy", "Move"].contains(record.snapshot.operation)
                let inverseCloud = (restoringNativeTrash || ordinaryTransfer) ? OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots) : nil
                let restoreProtection = try selectedTrashRestore.map { _ in
                    try HistoryProtection(self.directory, cancellation: cancellation, protecting: self.protectedLocations)
                }
                if self.archiveFixtureRoot != nil {
                    let title = record.snapshot.operation
                    switch self.archiveFixtureOperations {
                    case .authored:
                        let authoredCreate = ["Create ZIP", "Create TAR", "Create TAR.gz", "Create TAR.bz2"].contains(title)
                        let authoredUpdate = ArchiveUpdateProfile.isUpdate(record.snapshot.version)
                            && title == ArchiveUpdateProfile.title(version: record.snapshot.version)
                        guard authoredCreate || authoredUpdate else { throw FileOperationFailure.unsupported }
                    case .publicTARExtraction:
                        guard !recovering, !restoringInterruptedOriginalZIP, title == "Extract TAR",
                              record.snapshot.version == 17
                                || record.snapshot.version == 16
                                    && record.snapshot.producedTreeV16?.isTARExtraction == true else {
                            throw FileOperationFailure.unsupported
                        }
                    }
                    try self.requireArchiveFixturePaths(record.locations
                        + record.steps.flatMap { [$0.source, $0.destination] }
                        + record.areas.map(\.url))
                }
                if record.snapshot.version == 14 {
                    guard !recovering,
                          self.receivedDownloadPublicQuarantinePolicy == .sourceQualification else {
                        throw FileOperationFailure.unsupported
                    }
                }
                if record.snapshot.version == 15 {
                    guard !recovering,
                          self.zipOneFilePublicExtractionPolicy == .sourceQualification else {
                        throw FileOperationFailure.unsupported
                    }
                }
                if record.snapshot.version == 17 {
                    guard !recovering,
                          self.tarOneFilePublicExtractionPolicy == .sourceQualification else {
                        throw FileOperationFailure.unsupported
                    }
                }
                if record.snapshot.version == 16 {
                    guard !recovering, let purpose = record.snapshot.producedTreeV16 else {
                        throw FileOperationFailure.unsupported
                    }
                    switch purpose {
                    case .receivedFolder:
                        guard self.receivedFolderPublicQuarantinePolicy == .sourceQualification else {
                            throw FileOperationFailure.unsupported
                        }
                    case .zipExtraction:
                        guard self.zipTreePublicExtractionPolicy == .sourceQualification else {
                            throw FileOperationFailure.unsupported
                        }
                    case .tarExtraction:
                        guard self.tarTreePublicExtractionPolicy == .sourceQualification else {
                            throw FileOperationFailure.unsupported
                        }
                    }
                }
                if restoringInterruptedOriginalZIP {
                    guard recovering,
                          self.nativeArchiveUpdateEnabled(version: record.snapshot.version),
                          OperationJournal.hasRecordedNativeArchiveOriginalOnly(record.snapshot) else {
                        throw FileOperationFailure.unsupported
                    }
                    let step = record.steps[0]
                    let originalParent = try DirectoryAnchor(step.source.deletingLastPathComponent(), resolve: false)
                    let retainedParent = try DirectoryAnchor(step.destination.deletingLastPathComponent(), resolve: false)
                    guard try record.matchesPersisted(step.sourceParent, originalParent.identity, in: originalParent),
                          try record.matchesPersisted(step.destinationParent, retainedParent.identity, in: retainedParent) else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                    try requireAbsent(step.source.lastPathComponent, in: originalParent.fd)
                    try originalParent.validate(); try retainedParent.validate()
                }
                if record.snapshot.operation == "Move to Trash" {
                    switch self.nativeTrashPolicy {
                    case .held: throw FileOperationFailure.unsupported
                    case .regularFilesOnly:
                        guard record.snapshot.version == 11 else { throw FileOperationFailure.unsupported }
                    case .regularFilesAndDirectories:
                        guard [11, 12].contains(record.snapshot.version) else { throw FileOperationFailure.unsupported }
                    case .existingVerifiedPaths: break
                    }
                }
                guard ![8, 10].contains(record.snapshot.version) else { throw FileOperationFailure.unsupported }
                let hasPrivateProduction = record.areas.first?.privateProductionRoot != nil
                let hasExternalStaging = record.areas.contains { ExternalCopyStorage.contains($0.url) }
                @Sendable func readInverse<T>(_ body: () throws -> T) throws -> T {
                    if hasPrivateProduction || hasExternalStaging || inverseCloud != nil { return try withoutMaterialization(body) }
                    return try body()
                }
                @Sendable func observedInverseSource(_ url: URL) -> OrdinaryCloudSource? {
                    inverseCloud.map { OrdinaryCloudSource(root: url, access: $0, allowsPrivateStage: hasExternalStaging) }
                }
                @Sendable func requireInversePath(_ url: URL, directory: Bool) throws {
                    try inverseCloud?.requirePath(directory ? url : url.deletingLastPathComponent())
                }
                let externalAreas = hasExternalStaging
                    ? try readInverse { try ExternalCopyStorage.validateRecordedAreas(record.snapshot, journalDirectory: self.directory) }
                    : [:]
                if hasPrivateProduction {
                    try withoutMaterialization {
                        try PrivateTransferStorage.validateRecordedProductionArea(record.snapshot,
                            journalDirectory: self.directory, protecting: self.protectedLocations)
                    }
                }
                // V13 generic reconciliation cannot infer an unacknowledged
                // native mark change; only the explicit one-step action proceeds.
                guard (record.snapshot.version != 12 || !recovering),
                      (!ArchiveUpdateProfile.isNativeUpdate(record.snapshot.version) || !recovering || restoringInterruptedOriginalZIP) else {
                    throw FileOperationFailure.unsupported
                }
                if record.nameRename != nil {
                    return self.reverseNameRename(record, journal: journal, recovering: recovering, cancellation: cancellation)
                }
                guard
                      recovering ? ["preparing", "mutating", "needsReview", "undoing"].contains(record.state) : record.state == "committed",
                      !record.steps.isEmpty,
                      record.trashIntents.allSatisfy({ intent in record.steps.contains { $0.source == intent.source && $0.after != nil } }) else {
                    throw FileOperationFailure.recoveryUncertain
                }
                // V5 does not identify its producer; only the native-stage
                // qualification may undo its changed backup. V6 identifies the
                // strict cloned producer and requires that qualification before
                // any inverse mutation. Both require the exact recorded image.
                let archiveUpdate = ArchiveUpdateProfile.isUpdate(record.snapshot.version)
                let adoptedDownload = record.snapshot.version == 7 ? record.downloadAdoption : nil
                if record.snapshot.version == 7 {
                    guard !recovering, record.state == "committed", record.steps.count == 1,
                          let adoptedDownload, let finalAfter = record.steps[0].after,
                          case .sourceQualification = self.downloadAdoptionPolicy else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                    let final = record.steps[0].destination
                    let finalParent = try DirectoryAnchor(final.deletingLastPathComponent(), resolve: false)
                    let pin = try pinEntry(parent: finalParent.fd,
                        name: final.lastPathComponent, matching: finalAfter.identity)
                    defer { close(pin) }
                    try adoptedDownload.security.require(pin, at: final)
                }
                let nativeZIPDisplacement: Bool = archiveUpdate
                    && record.snapshot.operation == ArchiveUpdateProfile.title(version: record.snapshot.version)
                    && record.steps.count == 2
                    && record.areas.contains { record.steps[0].destination == $0.url.appendingPathComponent("displaced") }
                    && record.steps[1].source == record.steps[0].destination.deletingLastPathComponent().appendingPathComponent("payload")
                    && record.steps[1].destination == record.steps[0].source
                    && record.steps[0].after.map { !record.steps[0].before.matches($0)
                        && record.steps[0].before.identity.sameObject(as: $0.identity) } == true
                let retainedNativeZIPTransition = restoringInterruptedOriginalZIP
                    && record.steps[0].after.map { !record.steps[0].before.matches($0)
                        && record.steps[0].before.identity.sameObject(as: $0.identity) } == true
                let candidateZIPPolicy: Bool
                if ArchiveUpdateProfile.isNativeUpdate(record.snapshot.version) {
                    candidateZIPPolicy = self.nativeArchiveUpdateEnabled(version: record.snapshot.version)
                } else {
                    switch (record.snapshot.version, self.authoredZIPMetadataPolicy) {
                    case (5, .nativeStageQualification), (6, .exactSourceCloneQualification):
                        candidateZIPPolicy = true
                    default: candidateZIPPolicy = false
                    }
                }
                // V6 and v13 identify their producer policy. Neither may borrow
                // the v5 inverse or another candidate's authority.
                guard !(record.snapshot.version == 6 || ArchiveUpdateProfile.isNativeUpdate(record.snapshot.version)) || candidateZIPPolicy else {
                    throw FileOperationFailure.recoveryUncertain
                }
                guard !nativeZIPDisplacement || (!recovering && candidateZIPPolicy) else {
                    throw FileOperationFailure.recoveryUncertain
                }
                var outcomes: [FileOperationOutcome] = []
                var transferIsSettled = false
                var inverseCheckpoint: OperationDiagnosticCheckpoint?
                var inverseFinding: NativeTrashFamilyFinding?
                var activeReverseStep: Int?
                var activeReverseRenamed = false
                var inverseIntentAttempted = false
                var inverseIntentSaved = false
                var inverseRenameEntered = false
                var nativeTrashRenameEntered = false
                do {
                    if ordinaryTransfer {
                        // Reject a newly chosen sync root before inspecting any
                        // recorded payload or interpreting an interrupted step.
                        for step in record.steps where !step.undone {
                            try cancellation.check()
                            try requireInversePath(step.source, directory: step.before.identity.isDirectory)
                            try requireInversePath(step.destination, directory: (step.after ?? step.before).identity.isDirectory)
                        }
                    }
                    if record.snapshot.operation == "Move to Trash",
                       record.steps.contains(where: { $0.before.identity.isDirectory &&
                           (record.snapshot.version == 12 || record.snapshot.version == 9
                               && $0.nativeTrashRootAddition != nil) }) {
                        inverseCheckpoint = .nativeTrashInversePreflight
                    }
                    if recovering && !restoringInterruptedOriginalZIP {
                        try readInverse {
                            try self.reconcile(record, cancellation: cancellation, cloudAccess: inverseCloud,
                                allowsExternalStage: hasExternalStaging)
                        }
                    }
                    // Check every final occupant before the first reverse mutation. Earlier steps
                    // can share paths with later steps; only currently exposed occupants are checked.
                    var hidden = Set<String>()
                    var relocations: [(URL, URL)] = []
                    func currentLocation(_ original: URL) throws -> URL {
                        var url = original
                        var visited = Set<String>()
                        for _ in 0..<OperationLimits.maximumDepth {
                            guard visited.insert(url.path).inserted else { throw FileOperationFailure.recoveryUncertain }
                            guard let mapping = relocations.filter({ url.path == $0.0.path || url.path.hasPrefix($0.0.path + "/") })
                                .max(by: { $0.0.path.count < $1.0.path.count }) else { return url }
                            let suffix = String(url.path.dropFirst(mapping.0.path.count))
                            url = URL(fileURLWithPath: mapping.1.path + suffix)
                        }
                        throw FileOperationFailure.recoveryUncertain
                    }
                    let selectedOrdinal = selectedTrashRestore?.entry.id
                    let pending = record.steps.indices.reversed().filter {
                        !record.steps[$0].undone && (selectedOrdinal == nil || selectedOrdinal == $0)
                    }
                    if restoringNativeTrash, let inverseCloud {
                        // A known blocked destination should leave the whole group
                        // available for Restore. Check all slots before reading
                        // items in Trash or recording any inverse intent.
                        for index in pending {
                            let step = record.steps[index]
                            let target = selectedTrashRestore?.destinationURL ?? step.source
                            do {
                                try readInverse {
                                    try cancellation.check()
                                    try inverseCloud.requirePath(target)
                                    try inverseCloud.requirePath(step.destination)
                                    let original = try DirectoryAnchor(step.source.deletingLastPathComponent(), resolve: false)
                                    try inverseCloud.requireDirectory(original)
                                    guard try record.matchesPersisted(step.sourceParent, original.identity, in: original) else {
                                        throw FileOperationFailure.destinationChanged
                                    }
                                    try requireAbsent(target.lastPathComponent, in: original.fd)
                                }
                            } catch {
                                let refused = FileOperationOutcome(source: step.destination, destination: target,
                                    status: operationStatus(error), recoveryURLs: [])
                                return RecoverableOperationResult(result: FileOperationResult(items: [refused],
                                    cancellationRequested: cancellation.isCancelled), recordID: record.id)
                            }
                        }
                    }
                    do {
                        let preflightRecord = record.snapshot
                        @Sendable func verifyOccupant(_ index: Int, at location: URL) throws {
                            let step = preflightRecord.steps[index]
                            guard let after = step.after else { throw FileOperationFailure.recoveryUncertain }
                            try cancellation.check()
                            try readInverse {
                                try requireInversePath(location, directory: after.identity.isDirectory)
                                let parent = try DirectoryAnchor(location.deletingLastPathComponent(), resolve: false)
                                try inverseCloud?.requireDirectory(parent)
                                #if DEBUG
                                let synthetic = (preflightRecord.version == 9 && step.nativeTrashRootAddition != nil
                                    || preflightRecord.version == 12 && step.before.identity.isDirectory)
                                    ? self.hooks.nativeTrashSyntheticRootMetadata : nil
                                #else
                                let synthetic: NativeTrashSyntheticRootMetadata? = nil
                                #endif
                                let preflightFamilies = preflightRecord.version == 12 && step.before.identity.isDirectory
                                    ? NativeTrashFamilyCollector() : nil
                                let observed = try verifiedTree(parent: parent.fd, name: location.lastPathComponent,
                                    cancellation: cancellation, rootURL: location,
                                    requiresMaterialized: hasPrivateProduction || restoringNativeTrash
                                        || preflightRecord.version == 12 && step.before.identity.isDirectory,
                                    nativeTrashFamilyCollector: preflightFamilies, nativeTrashSyntheticRootMetadata: synthetic,
                                    osManagedSecurityV1: [14, 15, 16, 17].contains(preflightRecord.version),
                                    publicTreeRequiresEveryNode: preflightRecord.producedTreeV16?.requiresMarkOnEveryNode,
                                    ordinarySource: observedInverseSource(location))
                                if preflightRecord.version == 14 || step.publicZIPExtractionMarkRequired == true
                                    || step.publicTARExtractionMarkRequired == true {
                                    let pin = try pinEntry(parent: parent.fd, name: location.lastPathComponent,
                                        matching: observed.identity)
                                    defer { close(pin) }
                                    try requireReceivedPublicQuarantine(parent: parent, name: location.lastPathComponent,
                                        descriptor: pin, identity: observed.identity)
                                }
                                let directoryIdentityMatches = preflightFamilies == nil
                                    || preflightFamilies?.snapshot()?.directoryDescendantIdentityWitness
                                        == step.nativeTrashDirectoryDescendantIdentity
                                guard try preflightRecord.matchesPersisted(after, observed, in: parent),
                                      directoryIdentityMatches else { throw FileOperationFailure.sourceChanged }
                            }
                        }
                        if !recovering, Self.permitsParallelMoveUndoVerification(preflightRecord, pending: pending) {
                            try self.verifyIndependentMoveUndo(preflightRecord, pending: pending,
                                cancellation: cancellation, verifying: verifyOccupant)
                        } else {
                            for index in pending {
                                let step = preflightRecord.steps[index]
                                if !hidden.contains(step.destination.path) {
                                    try verifyOccupant(index, at: currentLocation(step.destination))
                                }
                                hidden.insert(step.source.path)
                                if step.before.identity.isDirectory { relocations.append((step.source, step.destination)) }
                            }
                        }
                    }
                    try cancellation.check()
                    if inverseCheckpoint != nil { inverseCheckpoint = .nativeTrashInverseJournal }
                    inverseIntentAttempted = true
                    if let selectedOrdinal {
                        try record.beginSelectedTrashRestore(at: selectedOrdinal, alternateName: selectedTrashRestore?.alternateName)
                    }
                    else { record.setState("undoing") }
                    try journal.save(record)
                    inverseIntentSaved = true
                    let inverseCancellation = archiveUpdate ? cancellation.segment() : cancellation
                    for index in pending {
                        try inverseCancellation.check()
                        activeReverseStep = index
                        activeReverseRenamed = false
                        let step = record.steps[index]
                        let target = selectedOrdinal == index ? step.trashRestoreDestination : step.source
                        let targetName = target.lastPathComponent
                        let additiveDirectoryStep = record.snapshot.version == 9
                            && record.snapshot.operation == "Move to Trash"
                            && step.before.identity.isDirectory
                            && step.nativeTrashRootAddition != nil
                        let nativeDirectoryInverse = record.snapshot.version == 12
                            && record.snapshot.operation == "Move to Trash"
                            && step.before.identity.isDirectory
                            && record.trashIntents.contains { $0.source == step.source && $0.before == step.before }
                        inverseCheckpoint = additiveDirectoryStep || nativeDirectoryInverse
                            ? .nativeTrashInversePreflight : nil
                        inverseFinding = nil
                        let (source, destination) = try readInverse {
                            try requireInversePath(target, directory: step.before.identity.isDirectory)
                            try requireInversePath(step.destination, directory: (step.after ?? step.before).identity.isDirectory)
                            let source = try DirectoryAnchor(step.destination.deletingLastPathComponent(), resolve: false)
                            let destination = try DirectoryAnchor(step.source.deletingLastPathComponent(), resolve: false)
                            try inverseCloud?.requireDirectory(source); try inverseCloud?.requireDirectory(destination)
                            return (source, destination)
                        }
                        try restoreProtection?.requireEntry(parent: source, name: step.destination.lastPathComponent)
                        try restoreProtection?.requireEntry(parent: destination, name: targetName)
                        let beforeSecurity = NativeRenameSecurityProjection()
                        let ordinaryTrashInverse = [11, 12].contains(record.snapshot.version)
                            && record.snapshot.operation == "Move to Trash"
                            && step.before.identity.type == S_IFREG
                            && record.trashIntents.contains { $0.source == step.source && $0.before == step.before }
                        #if DEBUG
                        let synthetic = (record.snapshot.version == 9 && step.nativeTrashRootAddition != nil
                            || nativeDirectoryInverse)
                            ? self.hooks.nativeTrashSyntheticRootMetadata : nil
                        #else
                        let synthetic: NativeTrashSyntheticRootMetadata? = nil
                        #endif
                        let beforeFamilies = ordinaryTrashInverse || additiveDirectoryStep || nativeDirectoryInverse
                            ? NativeTrashFamilyCollector() : nil
                        let origin = NativeProcessSecurityOrigin.current
                        let currentAfter = try readInverse { try verifiedTree(parent: source.fd, name: step.destination.lastPathComponent,
                                                            cancellation: inverseCancellation,
                                                            rootURL: step.destination,
                                                            requiresMaterialized: hasPrivateProduction || restoringNativeTrash || nativeDirectoryInverse, nativeRename: beforeSecurity,
                                                            nativeTrashFamilyCollector: beforeFamilies,
                                                            nativeTrashSyntheticRootMetadata: synthetic,
                                                            osManagedSecurityV1: [14, 15, 16, 17].contains(record.snapshot.version),
                                                            publicTreeRequiresEveryNode: record.snapshot.producedTreeV16?.requiresMarkOnEveryNode,
                                                            ordinarySource: observedInverseSource(step.destination)) }
                        guard try record.matchesPersisted(step.destinationParent, source.identity, in: source),
                              try record.matchesPersisted(step.sourceParent, destination.identity, in: destination),
                              let after = step.after,
                              try record.matchesPersisted(after, currentAfter, in: source),
                              !nativeDirectoryInverse || beforeFamilies?.snapshot()?.directoryDescendantIdentityWitness
                                  == step.nativeTrashDirectoryDescendantIdentity else {
                            throw FileOperationFailure.sourceChanged
                        }
                        // The proof binds the saved full Trash image. The fresh
                        // walk above separately binds its current object and digest;
                        // ctime alone is not a new metadata authority.
                        let qualifiedDirectoryInverse = additiveDirectoryStep && !recovering
                            && self.nativeTrashDirectoryAdmission == .additiveRootOnlyCandidate
                            && step.nativeTrashRootAddition?.validatesAdditiveRoot(
                                before: step.before, after: after) == true
                        let pinned = try pinEntry(parent: source.fd, name: step.destination.lastPathComponent,
                                                  matching: currentAfter.identity)
                        defer { close(pinned) }
                        if record.snapshot.version == 14 || step.publicZIPExtractionMarkRequired == true
                            || step.publicTARExtractionMarkRequired == true {
                            try requireReceivedPublicQuarantine(parent: source, name: step.destination.lastPathComponent,
                                descriptor: pinned, identity: currentAfter.identity)
                        }
                        let originalMetadata = archiveUpdate && index == 0
                            ? try ArchiveOriginalRootMetadata.observe(step.destination) : nil
                        try requireAbsent(targetName, in: destination.fd)
                        try source.validate(); try destination.validate()
                        reporter.begin(.publishing, source: step.destination, destination: target)
                        if additiveDirectoryStep || nativeDirectoryInverse { inverseCheckpoint = .nativeTrashInverseTransition }
                        if archiveUpdate { try inverseCancellation.beginMutation() }
                        self.hooks.beforeRename?()
                        try inverseCancellation.check()
                        try self.hooks.beforeExclusiveRename?(step.destination, target)
                        if hasPrivateProduction {
                            try withoutMaterialization {
                                try PrivateTransferStorage.validateRecordedProductionArea(record.snapshot,
                                    journalDirectory: self.directory, protecting: self.protectedLocations)
                                if archiveUpdate {
                                    guard try EntrySnapshot(fd: pinned) == currentAfter.identity,
                                          try EntrySnapshot(parent: source.fd, name: step.destination.lastPathComponent) == currentAfter.identity
                                    else { throw FileOperationFailure.sourceChanged }
                                    try source.validate()
                                    try destination.validate()
                                }
                            }
                        }
                        if [14, 15, 16, 17].contains(record.snapshot.version) {
                            let lateOutput = try readInverse { try verifiedTree(parent: source.fd,
                                name: step.destination.lastPathComponent, cancellation: inverseCancellation,
                                rootURL: step.destination, requiresMaterialized: hasPrivateProduction, osManagedSecurityV1: true,
                                publicTreeRequiresEveryNode: record.snapshot.producedTreeV16?.requiresMarkOnEveryNode) }
                            guard currentAfter.matches(lateOutput) else { throw FileOperationFailure.sourceChanged }
                            if record.snapshot.version == 14 || step.publicZIPExtractionMarkRequired == true
                                || step.publicTARExtractionMarkRequired == true {
                                try requireReceivedPublicQuarantine(parent: source, name: step.destination.lastPathComponent,
                                    descriptor: pinned, identity: currentAfter.identity)
                            }
                        }
                        try readInverse {
                            if hasExternalStaging {
                                guard let area = externalAreas[step.source] else { throw FileOperationFailure.recoveryUncertain }
                                try ExternalCopyStorage.validateOwnedArea(area, record: record.snapshot, journalDirectory: self.directory)
                                let cloud = OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots)
                                try cloud.requireItem(in: source, name: step.destination.lastPathComponent, matching: currentAfter.identity)
                                try cloud.requireDirectory(destination)
                                guard try EntrySnapshot(fd: pinned) == currentAfter.identity else { throw FileOperationFailure.sourceChanged }
                                try requireAbsent(targetName, in: destination.fd)
                            }
                            if let inverseCloud {
                                let identity = try EntrySnapshot(fd: pinned)
                                guard identity == currentAfter.identity else {
                                    throw FileOperationFailure.sourceChanged
                                }
                                try inverseCloud.requireTree(in: source, name: step.destination.lastPathComponent,
                                    matching: identity, cancellation: inverseCancellation)
                                try inverseCloud.requireDirectory(destination)
                                try restoreProtection?.requireEntry(parent: source, name: step.destination.lastPathComponent, snapshot: identity)
                                try restoreProtection?.requireEntry(parent: destination, name: targetName)
                                try requireAbsent(targetName, in: destination.fd)
                            }
                            try inverseCancellation.check()
                            if restoringNativeTrash { nativeTrashRenameEntered = true }
                            inverseRenameEntered = true
                            try exclusiveRename(from: source.fd, name: step.destination.lastPathComponent,
                                to: destination.fd, name: targetName)
                        }
                        activeReverseRenamed = true
                        self.hooks.afterRename?()
                        if selectedOrdinal != nil || qualifiedDirectoryInverse || nativeDirectoryInverse {
                            // The inverse moves this same object out of Trash.
                            // No other object may appear under its old name.
                            try requireAbsent(step.destination.lastPathComponent, in: source.fd)
                        }
                        let known = [source.currentURL?.appendingPathComponent(step.destination.lastPathComponent),
                                     destination.currentURL?.appendingPathComponent(targetName),
                                     entryURL(for: pinned, matching: currentAfter.identity)].compactMap { $0 }
                        try record.appendNewLocations(known)
                        let afterSecurity = NativeRenameSecurityProjection()
                        let afterFamilies = ordinaryTrashInverse || additiveDirectoryStep || nativeDirectoryInverse
                            ? NativeTrashFamilyCollector() : nil
                        #if DEBUG
                        let restoredSynthetic = additiveDirectoryStep || nativeDirectoryInverse
                            ? self.hooks.nativeTrashInverseRestoredSyntheticRootMetadata ?? synthetic : synthetic
                        #else
                        let restoredSynthetic = synthetic
                        #endif
                        if additiveDirectoryStep || nativeDirectoryInverse { inverseCheckpoint = .nativeTrashInversePostWalk }
                        let restored = try readInverse { try verifiedTree(parent: destination.fd, name: targetName,
                            cancellation: inverseCancellation.draining(),
                            rootURL: target,
                            requiresMaterialized: hasPrivateProduction || restoringNativeTrash || nativeDirectoryInverse, nativeRename: afterSecurity,
                            nativeTrashFamilyCollector: afterFamilies,
                            nativeTrashSyntheticRootMetadata: restoredSynthetic,
                            osManagedSecurityV1: [14, 15, 16, 17].contains(record.snapshot.version),
                            publicTreeRequiresEveryNode: record.snapshot.producedTreeV16?.requiresMarkOnEveryNode,
                            ordinarySource: observedInverseSource(target)) }
                        if record.snapshot.version == 14 || step.publicZIPExtractionMarkRequired == true
                            || step.publicTARExtractionMarkRequired == true {
                            try requireReceivedPublicQuarantine(parent: destination, name: targetName,
                                descriptor: pinned, identity: restored.identity)
                        }
                        if additiveDirectoryStep || nativeDirectoryInverse { try source.validate(); try destination.validate() }
                        let boundedTrashUndo: Bool
                        if ordinaryTrashInverse,
                           let prior = beforeFamilies?.snapshot(), let later = afterFamilies?.snapshot() {
                            boundedTrashUndo = prior.permitsOrdinaryTrashUndoRootQuarantineRewrite(
                                comparedWith: later, before: currentAfter, restored: restored)
                        } else {
                            boundedTrashUndo = false
                        }
                        if additiveDirectoryStep || nativeDirectoryInverse, !currentAfter.matches(restored) {
                            if let prior = beforeFamilies?.snapshot(), let later = afterFamilies?.snapshot() {
                                inverseFinding = prior.finding(comparedWith: later,
                                    before: currentAfter, returned: restored)
                            } else { inverseFinding = .unavailable }
                        }
                        let qualifiedNamespaceMove: Bool
                        if qualifiedDirectoryInverse {
                            let pinnedIdentity = try EntrySnapshot(fd: pinned)
                            qualifiedNamespaceMove = currentAfter.identity.sameObject(as: restored.identity)
                                && pinnedIdentity.sameObject(as: restored.identity)
                        } else { qualifiedNamespaceMove = false }
                        let verifiedDirectoryUndo: Bool
                        if nativeDirectoryInverse {
                            let pinnedIdentity = try EntrySnapshot(fd: pinned)
                            let exactOrBounded: Bool
                            if let prior = beforeFamilies?.snapshot(), let later = afterFamilies?.snapshot() {
                                exactOrBounded = prior.matchesPreMutationRewalk(later,
                                    before: currentAfter, current: restored)
                                    || prior.permitsDirectoryRootSecurityRewrite(
                                        comparedWith: later, before: currentAfter, renamed: restored)
                            } else { exactOrBounded = false }
                            verifiedDirectoryUndo = currentAfter.identity.sameObject(as: restored.identity)
                                && pinnedIdentity.sameObject(as: restored.identity) && exactOrBounded
                        } else { verifiedDirectoryUndo = false }
                        // The v9 additive-root witness and explicit qualification
                        // admit an exclusive namespace move of the current directory
                        // object. They make no promise to restore historical opaque
                        // metadata. Other inverses retain their existing rules.
                        guard (nativeDirectoryInverse ? verifiedDirectoryUndo :
                            currentAfter.matches(restored) || (step.nativeTrashRootAddition == nil
                            && beforeSecurity.permitsNativeTransition(to: afterSecurity,
                                before: currentAfter, after: restored, origin: origin))
                            || boundedTrashUndo
                            || qualifiedNamespaceMove)
                        else { throw FileOperationFailure.recoveryUncertain }
                        if let adoptedDownload {
                            try adoptedDownload.security.require(pinned, at: target)
                            guard restored.identity.sameObject(as: adoptedDownload.sourceIdentity) else {
                                throw FileOperationFailure.recoveryUncertain
                            }
                        }
                        if archiveUpdate && !step.before.matches(restored) {
                            // A qualified ZIP Update may have gained a native
                            // mark during the first forward rename. Its exact
                            // recorded after-image is the cold Undo authority;
                            // the reverse rename must retain that entire image.
                            guard (nativeZIPDisplacement || retainedNativeZIPTransition), index == 0,
                                  (!recovering || restoringInterruptedOriginalZIP), candidateZIPPolicy,
                                  currentAfter.matches(restored),
                                  step.before.identity.sameObject(as: restored.identity) else {
                                throw FileOperationFailure.recoveryUncertain
                            }
                        }
                        try originalMetadata?.requireMatch(target)
                        reporter.begin(.syncing, source: step.destination, destination: target)
                        if additiveDirectoryStep || nativeDirectoryInverse { inverseCheckpoint = .nativeTrashInverseSync }
                        try source.validate(); try destination.validate(); try self.hooks.beforeSync?(target); try syncDirectory(source); try syncDirectory(destination)
                        if restoringNativeTrash {
                            try requireAbsent(step.destination.lastPathComponent, in: source.fd)
                            guard try EntrySnapshot(parent: destination.fd, name: targetName) == restored.identity,
                                  try EntrySnapshot(fd: pinned) == restored.identity else {
                                throw FileOperationFailure.recoveryUncertain
                            }
                        }
                        let settled: VerifiedTree
                        if nativeDirectoryInverse {
                            let syncedFamilies = NativeTrashFamilyCollector()
                            let synced = try readInverse { try verifiedTree(parent: destination.fd, name: targetName,
                                cancellation: inverseCancellation.draining(), rootURL: target, requiresMaterialized: true,
                                nativeTrashFamilyCollector: syncedFamilies, nativeTrashSyntheticRootMetadata: restoredSynthetic,
                                ordinarySource: observedInverseSource(target)) }
                            try source.validate(); try destination.validate()
                            try requireAbsent(step.destination.lastPathComponent, in: source.fd)
                            guard let renamedFamilies = afterFamilies?.snapshot(),
                                  let finalFamilies = syncedFamilies.snapshot(),
                                  renamedFamilies.matchesPreMutationRewalk(finalFamilies,
                                      before: restored, current: synced) else {
                                throw FileOperationFailure.sourceChanged
                            }
                            settled = synced
                        } else { settled = restored }
                        // Persist the complete latest materialized image together with
                        // the inverse bit. Recovery never infers a missing transition.
                        try record.bindPersistentVolume(in: destination)
                        try record.setStepOutcome(settled, at: index)
                        try record.markStepUndone(at: index)
                        if selectedOrdinal != nil { try record.finishSelectedTrashRestore() }
                        if additiveDirectoryStep || nativeDirectoryInverse { inverseCheckpoint = .nativeTrashInverseJournal }
                        try journal.save(record)
                        if (qualifiedDirectoryInverse || nativeDirectoryInverse), let inverseFinding {
                            reporter.observeNativeTrashInverseChange(inverseFinding, recordID: record.id)
                        }
                        outcomes.append(FileOperationOutcome(source: step.destination, destination: target, status: .succeeded, recoveryURLs: []))
                        activeReverseStep = nil
                        activeReverseRenamed = false
                        nativeTrashRenameEntered = false
                    }
                    if selectedOrdinal == nil {
                        if inverseCheckpoint != nil { inverseCheckpoint = .nativeTrashInverseJournal }
                        record.setState("undone"); try journal.save(record)
                    }
                    if outcomes.isEmpty { outcomes.append(FileOperationOutcome(source: nil, destination: nil, status: .succeeded, recoveryURLs: [], role: .job)) }
                } catch {
                    if let inverseCheckpoint {
                        reporter.observeCaughtFailure(inverseCheckpoint, error: error,
                            recordID: record.id, nativeTrashFinding: inverseFinding)
                    }
                    var status = operationStatus(error)
                    let nativeTrashConflict = status == .failed(.conflict)
                    let stoppedBeforeRename = !recovering && !inverseRenameEntered && status == .cancelled
                    let stoppedTransfer = stoppedBeforeRename && ordinaryTransfer
                    let refusedCloudTransfer = ordinaryTransfer && !inverseRenameEntered && status == .failed(.cloudOperationUnsupported)
                    if let plan = selectedTrashRestore {
                        let entry = plan.entry
                        var settled = !inverseIntentAttempted
                        if inverseIntentSaved && !activeReverseRenamed
                            && (!nativeTrashRenameEntered || nativeTrashConflict) {
                            do {
                                try record.finishSelectedTrashRestore()
                                try journal.save(record)
                                settled = true
                            } catch { /* Cold review can read the durable selected intent. */ }
                        }
                        let item = FileOperationOutcome(source: entry.trashedURL, destination: plan.destinationURL,
                            status: settled ? status : .failed(.recoveryUncertain),
                            recoveryURLs: settled ? [] : [entry.trashedURL, plan.destinationURL])
                        return RecoverableOperationResult(result: FileOperationResult(items: [item],
                            cancellationRequested: cancellation.isCancelled), recordID: record.id)
                    }
                    let retryableTrashStop = restoringNativeTrash && !activeReverseRenamed
                        && (nativeTrashConflict || !nativeTrashRenameEntered && status == .cancelled)
                    if inverseIntentSaved, record.state == "undoing",
                       stoppedBeforeRename || retryableTrashStop || (refusedCloudTransfer && !recovering) {
                        // An inverse refused before submission can remain
                        // committed. Native Trash can also retain already restored
                        // entries after a definite occupied-name refusal.
                        do {
                            record.setState("committed")
                            try journal.save(record)
                            if let activeReverseStep {
                                let step = record.steps[activeReverseStep]
                                outcomes.append(.init(source: step.destination, destination: step.source,
                                    status: status, recoveryURLs: []))
                            } else {
                                outcomes.append(.init(source: nil, destination: nil, status: status,
                                    recoveryURLs: [], role: .job))
                            }
                            outcomes += Self.pendingInverseOutcomes(record, except: activeReverseStep)
                            return RecoverableOperationResult(result: FileOperationResult(items: outcomes,
                                cancellationRequested: cancellation.isCancelled), recordID: record.id,
                                transferIsSettled: stoppedTransfer || refusedCloudTransfer)
                        } catch {
                            // Without the durable transition, keep the inverse in review.
                            status = .failed(.recoveryUncertain)
                        }
                    }
                    // No inverse intent or filesystem change has begun. A cold
                    // public Download or one-file ZIP folder denial must not
                    // strand the committed output before parent reselection.
                    let preflightAccessDenied = [14, 15, 16, 17].contains(record.snapshot.version) && !recovering
                        && !inverseIntentAttempted && status == .failed(.accessDenied)
                    let preflightStop = stoppedBeforeRename && !inverseIntentAttempted
                    let preflightCloudRefusal = refusedCloudTransfer && !inverseIntentAttempted
                    transferIsSettled = (preflightStop && stoppedTransfer) || preflightCloudRefusal
                    let preflightRefusal = !inverseIntentAttempted && !activeReverseRenamed && !recovering
                    if !preflightAccessDenied && !preflightStop && !preflightCloudRefusal && !preflightRefusal {
                        record.setState("needsReview"); try? journal.save(record)
                    }
                    outcomes.append(FileOperationOutcome(source: nil, destination: nil, status: status,
                        recoveryURLs: preflightStop || preflightCloudRefusal ? [] : record.locations, role: .job))
                    if let activeReverseStep {
                        let step = record.steps[activeReverseStep]
                        outcomes.append(FileOperationOutcome(source: step.destination,
                            destination: step.source,
                            status: activeReverseRenamed ? .failed(.recoveryUncertain) : status,
                            recoveryURLs: activeReverseRenamed ? record.locations : []))
                    }
                    outcomes += Self.pendingInverseOutcomes(record, except: activeReverseStep)
                }
                if archiveUpdate {
                    // The two durable renames are one user-visible ZIP update.
                    // Keep their exact locations in the journal, not two public
                    // Undo units that invite an independent second action.
                    let status: FileOperationStatus = record.snapshot.state == "undone" ? .succeeded
                        : outcomes.first(where: { $0.role == .job })?.status ?? .failed(.recoveryUncertain)
                    let original = record.steps.first?.source
                    outcomes = [.init(source: nil, destination: original, status: status,
                                      recoveryURLs: status == .succeeded ? [] : record.locations)]
                }
                return RecoverableOperationResult(result: FileOperationResult(items: outcomes, cancellationRequested: cancellation.isCancelled),
                    recordID: record.id, transferIsSettled: transferIsSettled)
            }
        } catch {
            // Once an inverse can mutate files, its own result settles or
            // preserves the durable intent. Cancellation here has no inverse.
            let stoppedBeforeUndo = !recovering && selectedTrashRestore == nil && error is CancellationError
            return failure(error, transferIsSettled: stoppedBeforeUndo)
        }
    }

    static let parallelMoveProofSizes = Int64(8 << 20)...Int64(128 << 20)

    static func permitsParallelMoveUndoVerification(_ record: JournalRecord, pending: [Int]) -> Bool {
        guard record.version == 3, record.operation == "Move", record.state == "committed", record.areas.isEmpty,
              pending.count == record.steps.count, (4...16).contains(pending.count),
              ProcessInfo.processInfo.activeProcessorCount >= 4, let first = record.steps.first,
              !first.sourceParent.sameObject(as: first.destinationParent),
              first.sourceParent.device == first.destinationParent.device,
              record.persistentVolumes?.contains(device: first.sourceParent.device) == true else { return false }
        let origin = first.source.deletingLastPathComponent()
        let receiver = first.destination.deletingLastPathComponent()
        guard origin != receiver else { return false }
        var originalNames = Set<Data>(), movedNames = Set<Data>()
        return record.steps.allSatisfy { step in
            guard let after = step.after, step.before.identity.type == S_IFREG, after.identity.type == S_IFREG,
                  parallelMoveProofSizes.contains(after.identity.size),
                  step.before.identity.device == first.sourceParent.device, after.identity.device == first.destinationParent.device,
                  step.sourceParent.sameObject(as: first.sourceParent), step.destinationParent.sameObject(as: first.destinationParent),
                  step.source.deletingLastPathComponent() == origin, step.destination.deletingLastPathComponent() == receiver
            else { return false }
            return originalNames.insert(Data(step.source.lastPathComponent.utf8)).inserted
                && movedNames.insert(Data(step.destination.lastPathComponent.utf8)).inserted
        }
    }

    /// Readers share only an immutable catalog. The joined preflight leaves
    /// the existing per-rename rechecks and single journal writer in charge.
    func verifyIndependentMoveUndo(_ record: JournalRecord, pending: [Int], cancellation: OperationCancellation,
                                           verifying verify: @escaping @Sendable (Int, URL) throws -> Void) throws {
        let entered = hooks.beforeMoveUndoVerificationLane
        let results = Mutex(Array<Result<Void, any Error>?>(repeating: nil, count: pending.count))
        DispatchQueue.concurrentPerform(iterations: 2) { lane in
            entered?(lane, cancellation)
            for position in stride(from: lane, to: pending.count, by: 2) {
                let index = pending[position]
                let outcome = Result {
                    try autoreleasepool {
                        try FileOperationDiagnostics.withScope(cancellation.progress) {
                            try cancellation.check()
                            try verify(index, record.steps[index].destination)
                        }
                    }
                }
                results.withLock { $0[position] = outcome }
                if case .failure = outcome { break }
            }
        }
        try results.withLock { outcomes in
            for outcome in outcomes {
                guard let outcome else { throw FileOperationFailure.recoveryUncertain }
                try outcome.get()
            }
        }
    }

    func verifyIndependentMoveSources(_ entries: [TransferEntry], cloudAccess: OrdinaryCloudAccess,
        cancellation: OperationCancellation) throws -> [UUID: Result<ContinuationGuard, any Error>] {
        let entered = hooks.beforeMoveSourceVerificationLane
        let results = Mutex(Array<Result<ContinuationGuard, any Error>?>(repeating: nil, count: entries.count))
        DispatchQueue.concurrentPerform(iterations: 2) { lane in
            entered?(lane, cancellation)
            for index in stride(from: lane, to: entries.count, by: 2) where !cancellation.isCancelled {
                let entry = entries[index]
                let verified = Result {
                    try autoreleasepool {
                        try FileOperationDiagnostics.withScope(cancellation.progress) {
                            try withoutMaterialization {
                                try cancellation.check()
                                try self.validate(entry, cloudAccess: cloudAccess)
                                return try ContinuationGuard.observe(entry.source, cancellation: cancellation,
                                    budget: TraversalBudget(maximumObservedNodes: 1,
                                        maximumObservedLogicalBytes: Self.parallelMoveProofSizes.upperBound), cloudAccess: cloudAccess)
                            }
                        }
                    }
                }
                results.withLock { $0[index] = verified }
            }
        }
        try cancellation.check()
        return try results.withLock { outcomes in
            try Dictionary(uniqueKeysWithValues: zip(entries, outcomes).map { entry, outcome in
                guard let outcome else { throw FileOperationFailure.invalidRequest }
                return (entry.id, outcome)
            })
        }
    }

    static func pendingInverseOutcomes(_ record: JournalEditSession, except active: Int?) -> [FileOperationOutcome] {
        record.steps.enumerated().compactMap { index, step in
            guard index != active, !step.undone else { return nil }
            return .init(source: step.destination, destination: step.source, status: .notStarted, recoveryURLs: [])
        }
    }

    /// Reconciles only an unambiguous last rename intent, or an interrupted reverse rename.
    /// No filesystem changes occur here. Unknown occupants and unavailable parents fail closed.
    func reconcile(_ record: JournalEditSession, cancellation: OperationCancellation,
                           cloudAccess: OrdinaryCloudAccess?, allowsExternalStage: Bool) throws {
        guard ![8, 10].contains(record.snapshot.version) else { throw FileOperationFailure.unsupported }
        for index in record.steps.indices.reversed() {
            let step = record.steps[index]
            if step.undone { continue }
            let from = try DirectoryAnchor(step.source.deletingLastPathComponent(), resolve: false)
            let to = try DirectoryAnchor(step.destination.deletingLastPathComponent(), resolve: false)
            try cloudAccess?.requireDirectory(from)
            try cloudAccess?.requireDirectory(to)
            let parentsMatch: Bool
            if step.after != nil {
                let sourceMatch = try record.matchesPersisted(step.sourceParent, from.identity, in: from)
                let destinationMatch = try record.matchesPersisted(step.destinationParent, to.identity, in: to)
                parentsMatch = sourceMatch && destinationMatch
            } else {
                // An unacknowledged rename has no durable after-image. Device
                // drift must not make its unknown outcome newly recoverable.
                parentsMatch = from.identity.sameObject(as: step.sourceParent) &&
                    to.identity.sameObject(as: step.destinationParent)
            }
            guard parentsMatch else {
                throw FileOperationFailure.recoveryUncertain
            }
            func observed(_ url: URL, in parent: DirectoryAnchor) throws -> VerifiedTree? {
                do {
                    let image = try verifiedTree(parent: parent.fd, name: url.lastPathComponent, cancellation: cancellation, rootURL: url,
                        osManagedSecurityV1: [14, 15, 16, 17].contains(record.snapshot.version),
                        publicTreeRequiresEveryNode: record.snapshot.producedTreeV16?.requiresMarkOnEveryNode,
                        ordinarySource: cloudAccess.map { .init(root: url, access: $0, allowsPrivateStage: allowsExternalStage) })
                    if record.snapshot.version == 14 || step.publicZIPExtractionMarkRequired == true
                        || step.publicTARExtractionMarkRequired == true {
                        let pin = try pinEntry(parent: parent.fd, name: url.lastPathComponent,
                            matching: image.identity)
                        defer { close(pin) }
                        try requireReceivedPublicQuarantine(parent: parent, name: url.lastPathComponent,
                            descriptor: pin, identity: image.identity)
                    }
                    return image
                }
                catch FileOperationFailure.notFound { return nil }
            }
            let source = try observed(step.source, in: from)
            let destination = try observed(step.destination, in: to)
            try from.validate(); try to.validate()
            if step.after == nil {
                if let destination, source == nil, step.before.matches(destination) {
                    try record.setStepOutcome(destination, at: index)
                } else if let source, destination == nil, step.before.matches(source) {
                    // No completed after-image exists: the durable intent never renamed.
                    try record.markStepUndone(at: index)
                } else { throw FileOperationFailure.recoveryUncertain }
            } else if record.state == "undoing" || record.state == "needsReview" {
                if let source, destination == nil, let after = step.after,
                   try record.matchesPersisted(after, source, in: from) {
                    try record.markStepUndone(at: index)
                }
            }
            // Earlier steps can be concealed by this later committed step. Their checks run
            // after reversal exposes them; do not interpret their present paths as intentions.
            if !record.steps[index].undone { break }
        }
    }

}
