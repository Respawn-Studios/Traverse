import Darwin
import Dispatch
import Foundation

/// Held by default. The App supplies the explicit policy for its qualified
/// SFTP regular-file composition or a counted generated review. Concrete
/// transport/storage admission remains independent of this engine policy.
public enum ReceivedDownloadPublicQuarantinePolicy: Sendable, Equatable {
    case held, sourceQualification
}

/// Independent gate for one selected regular ZIP member. The App may compose
/// it only for its separately qualified narrow path; Download stays separate.
public enum ZIPOneFilePublicExtractionPolicy: Sendable, Equatable {
    case held, sourceQualification
}
public enum TAROneFilePublicExtractionPolicy: Sendable, Equatable {
    case held, sourceQualification
}

/// Independent v16 directory gates. Declaring one never enables the other,
/// the v14/v15 single-file paths, or an ordinary App composition by default.
public enum ReceivedFolderPublicQuarantinePolicy: Sendable, Equatable {
    case held, sourceQualification
}
public enum ZIPTreePublicExtractionPolicy: Sendable, Equatable {
    case held, sourceQualification
}
public enum TARTreePublicExtractionPolicy: Sendable, Equatable {
    case held, sourceQualification
}

/// The generated signed review has two distinct archive execution phases.
/// A phase only restricts an engine that also has a fixture root.
public enum ArchiveFixturePhase: Sendable, Equatable {
    case warmForward, coldInverse
}

/// The generated signed promise review has a separate operation vocabulary.
/// Neither profile grants a producer policy or filesystem access by itself.
@_spi(ArchiveFixtureOperations) public enum ArchiveFixtureOperations: Sendable, Equatable {
    case authored, publicTARExtraction
}

internal enum ArchiveFixtureAction: Equatable {
    case read, forward, inverse, tarRead, tarForward
}

/// Opt-in, serial off-main operations with explicit retention and manual recovery.
/// Recovery folders are never automatically deleted. Undo is a guarded reverse rename sequence.
public final class RecoverableFileOperations: @unchecked Sendable {
    internal let directory: URL
    internal let protectedLocations: [URL]
    internal let prefersPrivateTransferStorage: Bool
    /// Optional restriction for the one generated signed archive review. It
    /// cannot enable any operation or relax an existing producer policy.
    internal let archiveFixtureRoot: URL?
    internal let archiveFixturePhase: ArchiveFixturePhase?
    internal let archiveFixtureOperations: ArchiveFixtureOperations
    internal let archiveFixtureBaselineBytes: UInt64
    internal let continuationSession = UUID()
    private let queue: OperationQueue
    private let activity: (@Sendable () throws -> any Sendable)?
    private let admissionLock = NSLock()
    private var submissions = 0
    private var tarFixtureForwardAttempts = 0, tarFixtureInverseAttempts = 0
    private var tarFixtureReservedBytes: UInt64 = 0
    private var tarFixtureReservedNodes = 0
    private var previewReservation: UUID?
    private var enabledCopyPreview: ProductionCopySession?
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
    private var generatedResponsivenessCapability: GeneratedCopyResponsivenessCapability?

    internal func installGeneratedResponsivenessCapability(_ capability: GeneratedCopyResponsivenessCapability) throws {
        try admissionLock.withLock {
            guard generatedResponsivenessCapability == nil, submissions == 0,
                  case .generatedFixture = copyExecutionAuthorization,
                  directory == capability.journal else { throw FileOperationFailure.invalidRequest }
            generatedResponsivenessCapability = capability
        }
    }

    private func validateGeneratedResponsivenessCapability(sources: [URL], destination: URL, move: Bool,
        metadataPolicy: TransferMetadataPolicy, cancellation: OperationCancellation) throws {
        let capability = admissionLock.withLock { generatedResponsivenessCapability }
        try capability?.validateCopy(sources: sources, destination: destination, move: move,
                                     metadataPolicy: metadataPolicy, cancellation: cancellation)
    }
    #endif

    public convenience init(journalDirectory: URL, protecting: [URL] = [], activity: (@Sendable () throws -> any Sendable)? = nil,
                            prefersPrivateTransferStorage: Bool = false,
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
    internal init(journalDirectory: URL, hooks: RecoveryHooks, legacy: LocalFileOperations = LocalFileOperations(),
                  copyExecutionAuthorization: CopyExecutionAuthorization? = nil,
                  qualifiedCopyPreview: QualifiedCopyPreviewScope? = nil,
                  protecting: [URL] = [],
                  activity: (@Sendable () throws -> any Sendable)? = nil,
                  prefersPrivateTransferStorage: Bool = false,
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
        self.hooks = hooks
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
        }
        catch { result = failure(error, sources: plan.sources) }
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
    public func restoreOwnedTrashEntry(_ plan: OwnedTrashRestorePlan, chosenCloudRoots: [URL] = [],
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        await reverse(recordID: plan.recordID, recovering: false, selectedTrashRestore: plan,
                      chosenCloudRoots: chosenCloudRoots, progress: progress)
    }
    public func recover(recordID: UUID, progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> RecoverableOperationResult {
        await reverse(recordID: recordID, recovering: true, progress: progress)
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
    private func reverse(recordID: UUID, recovering: Bool,
        restoringInterruptedOriginalZIP: Bool = false,
        selectedTrashRestore: OwnedTrashRestorePlan? = nil,
        chosenCloudRoots: [URL] = [],
        progress: (@Sendable (OperationProgress) -> Void)?) async -> RecoverableOperationResult {
        let reporter = OperationProgressReporter(callback: progress)
        let result = await reverseWorker(recordID: recordID, recovering: recovering,
            restoringInterruptedOriginalZIP: restoringInterruptedOriginalZIP,
            selectedTrashRestore: selectedTrashRestore, chosenCloudRoots: chosenCloudRoots, reporter: reporter)
        reporter.finish(success: result.result.disposition == .succeeded && result.recordID != nil)
        return result
    }
    private func reverseWorker(recordID: UUID, recovering: Bool,
        restoringInterruptedOriginalZIP: Bool, selectedTrashRestore: OwnedTrashRestorePlan?,
        chosenCloudRoots: [URL], reporter: OperationProgressReporter) async -> RecoverableOperationResult {
        do {
            return try await worker(progress: reporter, archiveAction: .inverse,
                                    preventingMaterialization: selectedTrashRestore != nil) { cancellation in
                reporter.begin(.verifying)
                if let plan = selectedTrashRestore {
                    guard self.archiveFixtureRoot == nil, plan.engine == self.continuationSession,
                          plan.claim.consume() else { throw FileOperationFailure.invalidRequest }
                }
                let journal = try OperationJournal(self.directory, hooks: self.hooks.journalHooks, cancellation: cancellation)
                if case .textRevisionV3(let record)? = try journal.inspectCatalogRecord(recordID) {
                    guard selectedTrashRestore == nil, self.archiveFixtureRoot == nil else { throw FileOperationFailure.unsupported }
                    guard !recovering else { throw FileOperationFailure.unsupported }
                    return self.reverseLocalTextV2(record, journal: journal, cancellation: cancellation)
                }
                if case .groupedCopyV1? = try journal.inspectCatalogRecord(recordID) {
                    guard selectedTrashRestore == nil, self.archiveFixtureRoot == nil else { throw FileOperationFailure.unsupported }
                    // Restore Original State is the legacy inverse action, never
                    // authority to confirm or replay grouped Copy recovery.
                    guard !recovering, let edit = try journal.openGroupedEdit(recordID) else { throw FileOperationFailure.unsupported }
                    return try withoutMaterialization {
                        self.reverseGroupedCopy(edit, journal: journal, cancellation: cancellation)
                    }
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
                let restoreCloud = restoringNativeTrash ? OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots) : nil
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
                func readInverse<T>(_ body: () throws -> T) throws -> T {
                    if hasPrivateProduction || hasExternalStaging || restoringNativeTrash { return try withoutMaterialization(body) }
                    return try body()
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
                var inverseCheckpoint: OperationDiagnosticCheckpoint?
                var inverseFinding: NativeTrashFamilyFinding?
                var activeReverseStep: Int?
                var activeReverseRenamed = false
                var inverseIntentAttempted = false
                var inverseIntentSaved = false
                var inverseRenameEntered = false
                var nativeTrashRenameEntered = false
                do {
                    if record.snapshot.operation == "Move to Trash",
                       record.steps.contains(where: { $0.before.identity.isDirectory &&
                           (record.snapshot.version == 12 || record.snapshot.version == 9
                               && $0.nativeTrashRootAddition != nil) }) {
                        inverseCheckpoint = .nativeTrashInversePreflight
                    }
                    if recovering && !restoringInterruptedOriginalZIP {
                        if hasExternalStaging {
                            try readInverse { try self.reconcile(record, cancellation: cancellation) }
                        } else { try self.reconcile(record, cancellation: cancellation) }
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
                    if let restoreCloud {
                        // A known blocked destination should leave the whole group
                        // available for Restore. Check all slots before reading
                        // items in Trash or recording any inverse intent.
                        for index in pending {
                            let step = record.steps[index]
                            let target = selectedTrashRestore?.destinationURL ?? step.source
                            do {
                                try readInverse {
                                    try cancellation.check()
                                    try restoreCloud.requirePath(target)
                                    try restoreCloud.requirePath(step.destination)
                                    let original = try DirectoryAnchor(step.source.deletingLastPathComponent(), resolve: false)
                                    try restoreCloud.requireDirectory(original)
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
                    for index in pending {
                        let step = record.steps[index]
                        if !hidden.contains(step.destination.path) {
                            guard let after = step.after else { throw FileOperationFailure.recoveryUncertain }
                            let location = try currentLocation(step.destination)
                            let parent = try readInverse {
                                try restoreCloud?.requirePath(location)
                                let directory = try DirectoryAnchor(location.deletingLastPathComponent(), resolve: false)
                                try restoreCloud?.requireDirectory(directory)
                                return directory
                            }
                            #if DEBUG
                            let synthetic = (record.snapshot.version == 9 && step.nativeTrashRootAddition != nil
                                || record.snapshot.version == 12 && step.before.identity.isDirectory)
                                ? self.hooks.nativeTrashSyntheticRootMetadata : nil
                            #else
                            let synthetic: NativeTrashSyntheticRootMetadata? = nil
                            #endif
                            let preflightFamilies = record.snapshot.version == 12 && step.before.identity.isDirectory
                                ? NativeTrashFamilyCollector() : nil
                            let observed = try readInverse { try verifiedTree(parent: parent.fd, name: location.lastPathComponent,
                                                            cancellation: cancellation,
                                                            rootURL: location,
                                                            requiresMaterialized: hasPrivateProduction || restoringNativeTrash || record.snapshot.version == 12
                                                                && step.before.identity.isDirectory,
                                                            nativeTrashFamilyCollector: preflightFamilies,
                                                            nativeTrashSyntheticRootMetadata: synthetic,
                                                            osManagedSecurityV1: [14, 15, 16, 17].contains(record.snapshot.version),
                                                            publicTreeRequiresEveryNode: record.snapshot.producedTreeV16?.requiresMarkOnEveryNode,
                                                            ordinarySource: restoreCloud.map { OrdinaryCloudSource(root: location, access: $0) }) }
                            if record.snapshot.version == 14 || step.publicZIPExtractionMarkRequired == true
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
                            guard try record.matchesPersisted(after, observed, in: parent),
                                  directoryIdentityMatches else {
                                throw FileOperationFailure.sourceChanged
                            }
                        }
                        hidden.insert(step.source.path)
                        if step.before.identity.isDirectory { relocations.append((step.source, step.destination)) }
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
                            try restoreCloud?.requirePath(target); try restoreCloud?.requirePath(step.destination)
                            let source = try DirectoryAnchor(step.destination.deletingLastPathComponent(), resolve: false)
                            let destination = try DirectoryAnchor(step.source.deletingLastPathComponent(), resolve: false)
                            try restoreCloud?.requireDirectory(source); try restoreCloud?.requireDirectory(destination)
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
                                                            ordinarySource: restoreCloud.map { OrdinaryCloudSource(root: step.destination, access: $0) }) }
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
                            if let restoreCloud {
                                let identity = try EntrySnapshot(fd: pinned)
                                guard identity == currentAfter.identity else {
                                    throw FileOperationFailure.sourceChanged
                                }
                                try restoreCloud.requireTree(in: source, name: step.destination.lastPathComponent,
                                    matching: identity, cancellation: inverseCancellation)
                                try restoreCloud.requireDirectory(destination)
                                try restoreProtection?.requireEntry(parent: source, name: step.destination.lastPathComponent, snapshot: identity)
                                try restoreProtection?.requireEntry(parent: destination, name: targetName)
                                try requireAbsent(targetName, in: destination.fd)
                            }
                            try inverseCancellation.check()
                            if restoreCloud != nil { nativeTrashRenameEntered = true }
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
                            ordinarySource: restoreCloud.map { OrdinaryCloudSource(root: target, access: $0) }) }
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
                                ordinarySource: restoreCloud.map { OrdinaryCloudSource(root: target, access: $0) }) }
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
                    if inverseIntentSaved, record.state == "undoing", stoppedBeforeRename || retryableTrashStop {
                        // A stopped inverse with no submitted rename can remain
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
                                cancellationRequested: cancellation.isCancelled), recordID: record.id)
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
                    if !preflightAccessDenied && !preflightStop {
                        record.setState("needsReview"); try? journal.save(record)
                    }
                    outcomes.append(FileOperationOutcome(source: nil, destination: nil, status: status,
                        recoveryURLs: preflightStop ? [] : record.locations, role: .job))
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
                return RecoverableOperationResult(result: FileOperationResult(items: outcomes, cancellationRequested: cancellation.isCancelled), recordID: record.id)
            }
        } catch { return failure(error) }
    }

    private static func pendingInverseOutcomes(_ record: JournalEditSession, except active: Int?) -> [FileOperationOutcome] {
        record.steps.enumerated().compactMap { index, step in
            guard index != active, !step.undone else { return nil }
            return .init(source: step.destination, destination: step.source, status: .notStarted, recoveryURLs: [])
        }
    }

    /// Reconciles only an unambiguous last rename intent, or an interrupted reverse rename.
    /// No filesystem changes occur here. Unknown occupants and unavailable parents fail closed.
    private func reconcile(_ record: JournalEditSession, cancellation: OperationCancellation) throws {
        guard ![8, 10].contains(record.snapshot.version) else { throw FileOperationFailure.unsupported }
        for index in record.steps.indices.reversed() {
            let step = record.steps[index]
            if step.undone { continue }
            let from = try DirectoryAnchor(step.source.deletingLastPathComponent(), resolve: false)
            let to = try DirectoryAnchor(step.destination.deletingLastPathComponent(), resolve: false)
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
            func observed(_ url: URL) throws -> VerifiedTree? {
                do {
                    let image = try verifiedTree(url, cancellation: cancellation,
                        osManagedSecurityV1: [14, 15, 16, 17].contains(record.snapshot.version),
                        publicTreeRequiresEveryNode: record.snapshot.producedTreeV16?.requiresMarkOnEveryNode)
                    if record.snapshot.version == 14 || step.publicZIPExtractionMarkRequired == true
                        || step.publicTARExtractionMarkRequired == true {
                        let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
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
            let source = try observed(step.source)
            let destination = try observed(step.destination)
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

    internal func worker<T: Sendable>(progress: OperationProgressReporter? = nil,
                                      activation: UUID? = nil, ignoringCancellation: Bool = false,
                                      archiveAction: ArchiveFixtureAction? = nil,
                                      preventingMaterialization: Bool = false,
                                      _ action: @escaping @Sendable (OperationCancellation) throws -> T) async throws -> T {
        if archiveFixtureRoot != nil || archiveFixturePhase != nil || archiveFixtureOperations != .authored
            || archiveFixtureBaselineBytes != 0 {
            guard let archiveFixtureRoot, let archiveFixturePhase, let archiveAction,
                  archiveFixtureRoot.isFileURL else {
                throw FileOperationFailure.unsupported
            }
            guard archiveFixtureOperations == .publicTARExtraction
                    ? archiveFixtureBaselineBytes > 0 && archiveFixtureBaselineBytes <= 3 << 20
                    : archiveFixtureBaselineBytes == 0 else {
                throw FileOperationFailure.unsupported
            }
            let admitted: Bool
            switch archiveFixtureOperations {
            case .authored:
                admitted = archiveAction == .read
                    || archiveAction == .forward && archiveFixturePhase == .warmForward
                    || archiveAction == .inverse && archiveFixturePhase == .coldInverse
            case .publicTARExtraction:
                admitted = archiveAction == .read
                    || archiveAction == .tarRead && archiveFixturePhase == .warmForward
                    || archiveAction == .tarForward && archiveFixturePhase == .warmForward
                    || archiveAction == .inverse && archiveFixturePhase == .coldInverse
            }
            guard admitted else { throw FileOperationFailure.unsupported }
        }
        let admitted = admissionLock.withLock { () -> Bool in
            guard activation == previewReservation else { return false }
            if activation != nil, submissions != 0 { return false }
            guard submissions < OperationLimits.maximumSubmissions else { return false }
            if archiveFixtureRoot != nil && archiveFixtureOperations == .publicTARExtraction {
                switch archiveAction {
                case .some(.tarForward):
                    guard tarFixtureForwardAttempts < 6 else { return false }
                    tarFixtureForwardAttempts += 1
                case .some(.inverse):
                    guard tarFixtureInverseAttempts < 6 else { return false }
                    tarFixtureInverseAttempts += 1
                default: break
                }
            }
            submissions += 1; return true
        }
        guard admitted else { throw FileOperationFailure.unavailable }
        let cancellation = OperationCancellation(progress: progress)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    let result: Result<T, Error>
                    do {
                        try cancellation.check()
                        let activity = try self.activity?()
                        defer { withExtendedLifetime(activity) {} }
                        result = .success(try FileOperationDiagnostics.withScope(progress) {
                            try autoreleasepool(invoking: {
                                let value = try preventingMaterialization
                                    ? withoutMaterialization { try action(cancellation) }
                                    : action(cancellation)
                                if let outcome = value as? RecoverableOperationResult, let recordID = outcome.recordID {
                                    progress?.observeHistoryRecord(recordID)
                                }
                                return value
                            })
                        })
                    }
                    catch { result = .failure(error) }
                    // Admission ends after synchronous work and temporary objects
                    // drain, before an awaiting activation can inspect quiescence.
                    self.admissionLock.withLock { self.submissions -= 1 }
                    continuation.resume(with: result)
                }
            }
        } onCancel: { if !ignoringCancellation { cancellation.cancel() } }
    }

    private func prepare(sources: [URL], destination: URL, move: Bool, observing selection: FileOperationSelection?, metadataPolicy: TransferMetadataPolicy,
                         copyExecution: CopyExecutionRequest = .standard, requireVacantDestination: Bool = false,
                         cloudAccess: OrdinaryCloudAccess,
                         cancellation: OperationCancellation) throws -> TransferPlan {
        guard !sources.isEmpty, sources.count <= OperationJournal.maximumInputs else { throw FileOperationFailure.invalidRequest }
        try cloudAccess.requirePath(destination)
        try sources.forEach { try cloudAccess.requirePath($0.deletingLastPathComponent()) }
        #if DEBUG
        try validateGeneratedResponsivenessCapability(sources: sources, destination: destination,
            move: move, metadataPolicy: metadataPolicy, cancellation: cancellation)
        #endif
        try validateCopyExecutionSession(locations: sources + [destination], directories: [destination])
        cancellation.progress?.begin(.planning, destination: destination, count: sources.count, items: sources.count)
        let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
        let target = try DirectoryAnchor(destination)
        try cloudAccess.requireDirectory(target)
        try protection.requireDirectory(target)
        hooks.afterTransferDestinationObservation?()
        if !move { try CopyDestinationFilesystem.requireVerifiedStagingDestination(in: target, forceFATRefusal: hooks.forceFATCopyDestinationRefusal) }
        var conflicts: [TransferConflict] = []
        var count = 0
        func entry(_ source: URL, in destinationParent: DirectoryAnchor, depth: Int) throws -> TransferEntry {
            try cancellation.check(); count += 1
            guard depth < OperationLimits.maximumDepth, count <= OperationLimits.maximumNodes else { throw FileOperationFailure.unsupported }
            try validateName(source.lastPathComponent)
            let parent = try DirectoryAnchor(source.deletingLastPathComponent())
            let source = parent.url.appendingPathComponent(source.lastPathComponent)
            let sourceSnapshot = try EntrySnapshot(parent: parent.fd, name: source.lastPathComponent)
            try cloudAccess.requireItem(in: parent, name: source.lastPathComponent, matching: sourceSnapshot)
            try protection.requireEntry(parent: parent, name: source.lastPathComponent, snapshot: sourceSnapshot)
            guard [S_IFREG, S_IFDIR, S_IFLNK].contains(sourceSnapshot.type), sourceSnapshot.device == parent.identity.device else { throw FileOperationFailure.unsupported }
            let destination = destinationParent.url.appendingPathComponent(source.lastPathComponent)
            if CopyDestinationFilesystem.requiresStaging(move: move, sourceDevice: sourceSnapshot.device,
                destinationDevice: destinationParent.identity.device,
                forceCrossVolumeForTest: hooks.forceCrossVolumeMoveFATRefusal?() == true) {
                try CopyDestinationFilesystem.requireVerifiedStagingDestination(in: destinationParent,
                    forceFATRefusal: hooks.forceFATCopyDestinationRefusal)
            }
            guard (!move || source != destination), !destination.path.hasPrefix(source.path + "/") else { throw FileOperationFailure.invalidRequest }
            let destinationSnapshot: EntrySnapshot?
            do { destinationSnapshot = try EntrySnapshot(parent: destinationParent.fd, name: destination.lastPathComponent) }
            catch FileOperationFailure.notFound { destinationSnapshot = nil }
            // With no occupied name, the ordinary plan retains an absent-name
            // expectation through validation and exclusive publication.
            if requireVacantDestination, destinationSnapshot != nil { throw FileOperationFailure.conflict }
            let id = UUID()
            var children: [TransferEntry]?
            let protectedDestination = try protection.protects(parent: destinationParent,
                name: destination.lastPathComponent, snapshot: destinationSnapshot)
            if let existing = destinationSnapshot {
                try cloudAccess.requireItem(in: destinationParent, name: destination.lastPathComponent, matching: existing)
                let kind = try TransferConflictKind.observe(source: source, destination: destination,
                    sourceIdentity: sourceSnapshot, destinationIdentity: existing)
                let canMerge = !protectedDestination && source != destination && kind == .folders
                var conflict = TransferConflict(id: id, source: source, destination: destination, canMerge: canMerge)
                conflict.kind = kind
                conflict.destinationHistoryProtected = protectedDestination
                conflicts.append(conflict)
                if canMerge {
                    let mergedDestination = try DirectoryAnchor(destination, resolve: false)
                    guard mergedDestination.identity.sameObject(as: existing) else { throw FileOperationFailure.destinationChanged }
                    let anchor = try DirectoryAnchor(source, resolve: false)
                    let fd = openat(anchor.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                    guard fd >= 0 else { throw posixFailure() }
                    defer { close(fd) }
                    children = try childNames(in: fd, cancellation: cancellation, limit: OperationLimits.maximumNodes - count).map {
                        try entry(source.appendingPathComponent($0), in: mergedDestination, depth: depth + 1)
                    }
                    try mergedDestination.validate()
                }
            } else if protectedDestination { throw FileOperationFailure.operationHistoryProtected }
            return TransferEntry(id: id, source: source, destination: destination, sourceIdentity: sourceSnapshot,
                                 sourceParent: parent.identity, destinationIdentity: destinationSnapshot,
                                 destinationParent: destinationParent.identity, children: children)
        }
        var names = Set<String>()
        let entries = try sources.map { source in
            let name = source.lastPathComponent
            let folded = fpathconf(target.fd, _PC_CASE_SENSITIVE) == 1 ? name : name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            guard names.insert(folded).inserted else { throw FileOperationFailure.invalidRequest }
            let value = try entry(source, in: target, depth: 0)
            cancellation.progress?.advance(items: 1)
            return value
        }
        for a in entries { for b in entries where a.id != b.id {
            guard !b.source.path.hasPrefix(a.source.path + "/"), !a.sourceIdentity.sameObject(as: b.sourceIdentity) else { throw FileOperationFailure.invalidRequest }
        } }
        if let selection {
            for (url, identity) in zip(selection.urls, selection.identities) {
                if let entry = entries.first(where: { $0.source.path == url.path }) {
                    guard identity == entry.sourceIdentity else { throw FileOperationFailure.sourceChanged }
                } else if url.path == target.url.path {
                    guard identity.sameObject(as: target.identity) else { throw FileOperationFailure.destinationChanged }
                } else if let entry = entries.first(where: { $0.source.deletingLastPathComponent().path == url.path }) {
                    guard identity.sameObject(as: entry.sourceParent) else { throw FileOperationFailure.sourceChanged }
                } else { throw FileOperationFailure.invalidRequest }
            }
        }
        try validateCopyExecutionSession(locations: entries.flatMap { [$0.source, $0.destination] })
        try target.validate()
        let reporter = cancellation.progress ?? OperationProgressReporter(callback: nil)
        var plan = TransferPlan(jobID: reporter.jobID, progressReporter: reporter, conflicts: conflicts, sources: entries.map(\.source),
            destinationDirectory: target.url, isMove: move, metadataPolicy: metadataPolicy, entries: entries, cloudAccess: cloudAccess)
        if move { plan.moveReservation = MoveRecordReservation(owner: continuationSession) }
        let production = productionCopySession
        let attemptsGrouped: Bool
        switch copyExecutionAuthorization {
        case .closed: attemptsGrouped = production != nil && copyExecution == .previewIfAvailable
        case .legacyQualification: attemptsGrouped = true
        case .generatedFixture: attemptsGrouped = copyExecution == .previewIfAvailable
        }
        plan.executionDecision = .standard(copyExecution == .standard ? .previewOff : .qualificationPending)
        var qualification = hooks.groupedCopy.qualification
        if attemptsGrouped, let production {
            if move { plan.executionDecision = .standard(.move); return plan }
            if !conflicts.isEmpty { plan.executionDecision = .standard(.destinationConflict); return plan }
            if entries.contains(where: { $0.sourceIdentity.type != S_IFREG || $0.children != nil }) {
                plan.executionDecision = .standard(.unsupportedInput); return plan
            }
            var total: Int64 = 0
            let inBounds = (16...1024).contains(entries.count) && entries.allSatisfy {
                guard $0.sourceIdentity.size >= 0, $0.sourceIdentity.size <= 67_108_864 else { return false }
                let (sum, overflow) = total.addingReportingOverflow($0.sourceIdentity.size)
                total = sum; return !overflow && sum <= 134_217_728
            }
            if !inBounds { plan.executionDecision = .standard(.outsidePreviewLimits); return plan }
            do { _ = try production.checkedHistory(); qualification = GroupedCopyQualification(production: production) }
            catch { plan.executionDecision = .standard(.historyUnavailable); return plan }
        }
        if attemptsGrouped, let qualification {
            plan.groupedCopy = try GroupedCopyAdmission.prepare(entries: entries, move: move, conflicts: conflicts,
                policy: metadataPolicy, qualification: qualification, journal: directory,
                cloudAccess: cloudAccess, cancellation: cancellation)
            if plan.groupedCopy != nil { plan.executionDecision = .groupedCopy(maximumMembersPerGroup: qualification.groupSize) }
            else if move { plan.executionDecision = .standard(.move) }
            else if !conflicts.isEmpty { plan.executionDecision = .standard(.destinationConflict) }
            else if entries.contains(where: { $0.sourceIdentity.type != S_IFREG || $0.children != nil }) { plan.executionDecision = .standard(.unsupportedInput) }
            else { plan.executionDecision = .standard(.unqualifiedLocation) }
        }
        return plan
    }

    private func execute(_ plan: TransferPlan, resolutions: [UUID: TransferConflictResolution], cancellation: OperationCancellation) -> RecoverableOperationResult {
        if plan.isMove {
            do {
                guard let reservation = plan.moveReservation else { throw FileOperationFailure.invalidRequest }
                try reservation.claim(owner: continuationSession)
            } catch { return failure(error, sources: plan.sources) }
        }
        let cloud = plan.cloudAccess
        if let admission = plan.groupedCopy {
            return executeGroupedCopy(plan, admission: admission, resolutions: resolutions, cancellation: cancellation)
        }
        // A plain copy or same-volume rename into a vacant name cannot change
        // another selected file outside the receiving directory.
        let independentFiles = plan.continuation == nil && plan.conflicts.isEmpty
            && resolutions.isEmpty && plan.entries.count > 1 && plan.entries.allSatisfy {
                $0.sourceIdentity.type == S_IFREG && $0.children == nil && $0.destinationIdentity == nil
                    && !$0.sourceParent.sameObject(as: $0.destinationParent)
                    && (!plan.isMove || $0.sourceIdentity.device == $0.destinationParent.device)
            }
        var current: JournalRecord?
        var journal: OperationJournal?
        var failedCatalogCheck = false
        var attemptedRecordSave = false
        var outcomes: [FileOperationOutcome] = []
        var referenceReceipts: [MoveReferenceReceipt] = []
        var referenceReceiptBytes = 0
        let referenceMembers = Dictionary(grouping: plan.referenceMembers, by: \.unitID)
        var entries: [TransferEntry] = []
        var mergedContainers: [TransferEntry] = []
        var skippedEntries: [TransferEntry] = []
        var continuationUnits: [UUID: ContinuationUnit] = [:]
        var roots: [UUID: (id: UUID, source: URL)] = [:]
        var resolved = false
        var activeContainer: TransferEntry?
        var refusedRoots = Set<UUID>()
        var refusedDuringPreflight = false
        let inheritedContainers = plan.continuation?.containers ?? []
        let inheritedUnits = Dictionary(uniqueKeysWithValues: (plan.continuation?.units ?? []).map { ($0.entry.source.path, $0) })
        func inheritedUnit(for source: URL) -> ContinuationUnit? {
            guard !inheritedUnits.isEmpty else { return nil }
            var path = source
            for _ in 0...OperationLimits.maximumDepth {
                if let unit = inheritedUnits[path.path] { return unit }
                let parent = path.deletingLastPathComponent()
                if parent == path { break }
                path = parent
            }
            return nil
        }
        if let inherited = plan.continuation {
            roots = inherited.roots.mapValues { (id: $0.id, source: $0.source) }
        }
        func outcome(_ entry: TransferEntry, _ status: FileOperationStatus,
                     role: FileOperationOutcomeRole = .transfer, recovery: [URL] = []) -> FileOperationOutcome {
            let root = roots[entry.id] ?? (id: entry.id, source: entry.source)
            return FileOperationOutcome(source: entry.source, destination: entry.destination, status: status,
                recoveryURLs: recovery, role: role, itemID: entry.id, rootID: root.id, rootSource: root.source)
        }
        func appendRemaining() {
            let reported = Set(outcomes.compactMap(\.itemID))
            outcomes += entries.filter { !reported.contains($0.id) }.map { outcome($0, .notStarted) }
            outcomes += (mergedContainers + inheritedContainers).filter { !reported.contains($0.id) }.map {
                outcome($0, .notStarted, role: .mergeContainer)
            }
        }
        func reportedOutcomes() -> [FileOperationOutcome] {
            guard refusedDuringPreflight else { return outcomes }
            let positions = Dictionary(uniqueKeysWithValues: plan.entries.enumerated().map { ($0.element.id, $0.offset) })
            return outcomes.sorted { first, second in
                let firstIndex = first.itemID.flatMap { positions[$0] } ?? Int.max
                let secondIndex = second.itemID.flatMap { positions[$0] } ?? Int.max
                return firstIndex < secondIndex
            }
        }
        func checkingCatalog<T>(_ action: () throws -> T) rethrows -> T {
            do { return try action() }
            catch {
                failedCatalogCheck = true
                throw error
            }
        }
        func commit(_ record: JournalEditSession, in store: OperationJournal, stoppedBeforePublication: Bool = false) throws {
            record.setState("committed")
            let stage = if stoppedBeforePublication { JournalRecord.transferStoppedStage }
                else { refusedRoots.isEmpty ? nil : JournalRecord.transferRefusedStage }
            record.setFailureStage(stage)
            try store.save(record)
            current = record.snapshot
        }
        func completed(_ record: JournalRecord?, stoppedAt: UUID? = nil) -> RecoverableOperationResult {
            let eligible = Set(outcomes.filter { item in
                item.role == .transfer && (item.status == .skipped || item.status == .notStarted
                    || stoppedAt != nil && item.itemID == stoppedAt && item.status == .cancelled)
            }.compactMap(\.itemID))
            let units = (entries + skippedEntries).filter { eligible.contains($0.id) }.compactMap { continuationUnits[$0.id] }
            var dependencies = plan.continuation?.records ?? []
            if let record { dependencies.append(ContinuationRecord(id: record.id, revision: record.revision)) }
            let pendingContainers = Set(outcomes.filter { $0.role == .mergeContainer && $0.status != .succeeded }.compactMap(\.itemID))
            let retained = (mergedContainers + inheritedContainers).filter {
                pendingContainers.contains($0.id) && !refusedRoots.contains(roots[$0.id]?.id ?? $0.id)
            }
            let token = units.isEmpty || dependencies.count > OperationJournal.maximumInputs ? nil : TransferContinuation(id: UUID(), previousJobID: plan.jobID,
                previousRecordID: record?.id, remainingSources: units.map { $0.entry.source },
                destinationDirectory: plan.destinationDirectory, isMove: plan.isMove, metadataPolicy: plan.metadataPolicy,
                session: continuationSession, units: units, records: dependencies, containers: retained,
                roots: roots.mapValues { ContinuationRoot(id: $0.id, source: $0.source) }, use: ContinuationUse(),
                groupedRecords: plan.continuation?.groupedRecords ?? [], cloudAccess: cloud)
            return RecoverableOperationResult(result: FileOperationResult(items: reportedOutcomes(),
                cancellationRequested: cancellation.isCancelled || stoppedAt != nil), recordID: record?.id, continuation: token,
                referenceReceipts: referenceReceipts, transferIsSettled: true)
        }
        do {
            let protection = try checkingCatalog { try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations) }
            func requireUnprotected(_ url: URL) throws {
                do { try protection.requireEntry(url) }
                catch {
                    switch error as? FileOperationFailure {
                    case .operationHistoryProtected, .protectedLocation: break
                    default: failedCatalogCheck = true
                    }
                    throw error
                }
            }
            for entry in plan.entries { try requireUnprotected(entry.source) }
            let known = Set(plan.conflicts.map(\.id))
            guard resolutions.keys.allSatisfy(known.contains) else { throw FileOperationFailure.invalidRequest }
            let destinationAnchor = try DirectoryAnchor(plan.destinationDirectory, resolve: false)
            if plan.continuation == nil, let expected = plan.entries.first?.destinationParent,
               !destinationAnchor.identity.sameObject(as: expected) {
                throw FileOperationFailure.destinationChanged
            }
            if !plan.isMove { try CopyDestinationFilesystem.requireVerifiedStagingDestination(in: destinationAnchor, forceFATRefusal: hooks.forceFATCopyDestinationRefusal) }
            let caseSensitive = fpathconf(destinationAnchor.fd, _PC_CASE_SENSITIVE) == 1
            var reservedDestinations = Set<String>()
            var keptBoth = Set<UUID>()
            func reserve(_ entry: TransferEntry) {
                reservedDestinations.insert(DuplicateDestination.key(entry.destination, caseSensitive: caseSensitive))
                entry.children?.forEach(reserve)
            }
            plan.entries.forEach(reserve)
            var resolvedOutcomes: [FileOperationOutcome] = []
            func flatten(_ entry: TransferEntry, root: TransferEntry) throws -> [TransferEntry] {
                roots[entry.id] = plan.continuation?.roots[root.id].map { (id: $0.id, source: $0.source) } ?? (id: root.id, source: root.source)
                guard entry.destinationIdentity != nil else { try requireUnprotected(entry.destination); return [entry] }
                guard let resolution = resolutions[entry.id] else { throw FileOperationFailure.conflict }
                switch resolution {
                case .skip:
                    skippedEntries.append(entry)
                    resolvedOutcomes.append(outcome(entry, .skipped))
                    return []
                case .replace:
                    try requireUnprotected(entry.destination)
                    guard entry.source != entry.destination else { throw FileOperationFailure.invalidRequest }
                    return [entry]
                case .keepBoth:
                    try validate(entry, cloudAccess: cloud)
                    let redirected = try DuplicateDestination.choose(entry, reserved: &reservedDestinations,
                        caseSensitive: caseSensitive, cancellation: cancellation)
                    try requireUnprotected(redirected.destination)
                    keptBoth.insert(entry.id)
                    return [redirected]
                case .merge:
                    try requireUnprotected(entry.destination)
                    guard let children = entry.children else { throw FileOperationFailure.unsupported }
                    try validate(entry, cloudAccess: cloud)
                    let flattened = try children.flatMap { try flatten($0, root: root) }
                    if plan.isMove { mergedContainers.append(entry) }
                    else if children.isEmpty {
                        resolvedOutcomes.append(outcome(entry, .succeeded))
                    }
                    return flattened
                }
            }
            entries = try plan.entries.flatMap { try flatten($0, root: $0) }
            outcomes = resolvedOutcomes
            resolved = true
            // Reopen every resolved destination parent before journal creation.
            // A cross-volume Move uses the same staged descriptor copy as Copy;
            // an ordinary same-volume rename does not need this FAT gate.
            for entry in entries {
                let parent = try openTransferDestinationParent(entry)
                try cloud.requireDirectory(parent)
                if CopyDestinationFilesystem.requiresStaging(move: plan.isMove,
                    sourceDevice: entry.sourceIdentity.device, destinationDevice: parent.identity.device,
                    forceCrossVolumeForTest: hooks.forceCrossVolumeMoveFATRefusal?() == true) {
                    try CopyDestinationFilesystem.requireVerifiedStagingDestination(in: parent,
                        forceFATRefusal: hooks.forceFATCopyDestinationRefusal)
                }
            }
            func openTransferJournal() throws {
                guard journal == nil, !entries.isEmpty || !mergedContainers.isEmpty
                    || !(plan.continuation?.records.isEmpty ?? true) else { return }
                try checkingCatalog {
                    let store = try OperationJournal(directory, hooks: hooks.journalHooks, cancellation: cancellation)
                    try store.validateWritableCatalog()
                    try protection.historyOpened(store.anchor)
                    journal = store
                }
            }
            if let token = plan.continuation {
                try openTransferJournal()
                try validateContinuation(token, journal: journal, cancellation: cancellation, cloudAccess: cloud)
            }
            let originalPrivateStage = plan.continuation?.groupedRecords.compactMap(\.privateStage).first
            let externalStorage: PrivateTransferStorage?
            if prefersPrivateTransferStorage, !plan.isMove, plan.continuation == nil || originalPrivateStage != nil, plan.conflicts.isEmpty,
               !entries.isEmpty, entries.allSatisfy({ entry in
                   (entry.sourceIdentity.type == S_IFREG || entries.count == 1 && entry.sourceIdentity.isDirectory)
                       && entry.destinationIdentity == nil && entry.destinationParent.sameObject(as: destinationAnchor.identity)
               }),
               let state = try? DirectoryAnchor(directory.deletingLastPathComponent(), resolve: false),
               state.device != destinationAnchor.device {
                try openTransferJournal()
                guard let journal else { throw FileOperationFailure.invalidRequest }
                externalStorage = try ExternalCopyStorage.prepare(for: destinationAnchor, journal: journal, cloud: cloud)
            } else { externalStorage = nil }
            // Continuing a privately staged group needs the original mount's
            // registered root. It cannot fall back to a recovery area beside the files.
            if let originalPrivateStage {
                guard let externalStorage,
                      OperationJournal.sameURLRepresentation(externalStorage.root.url, originalPrivateStage.url),
                      externalStorage.root.identity.sameObject(as: originalPrivateStage.identity)
                else { throw FileOperationFailure.copyStorageUnavailable }
            }
            cancellation.progress?.begin(.planning, count: entries.count)
            let budget = TraversalBudget()
            var originals: [UUID: VerifiedTree] = [:]
            var sizes: [UUID: (Int64, Int)] = [:]
            var steps = mergedContainers.count
            var areas = mergedContainers.count
            let transferIDs = Set(entries.map(\.id))
            for entry in entries + skippedEntries {
                try cancellation.check()
                let oldBytes = budget.bytes, oldNodes = budget.nodes
                let sourceGuard: ContinuationGuard
                do {
                    try validate(entry, cloudAccess: cloud)
                    sourceGuard = try ContinuationGuard.observe(entry.source, cancellation: cancellation, budget: budget, cloudAccess: cloud)
                    guard sourceGuard.tree.identity == entry.sourceIdentity else { throw FileOperationFailure.sourceChanged }
                } catch let failure as FileOperationFailure where independentFiles
                    && [.sourceChanged, .notFound, .conflict].contains(failure) {
                    // No staging or operation record exists for this input.
                    outcomes.append(outcome(entry, .failed(failure)))
                    refusedRoots.insert(entry.id)
                    refusedDuringPreflight = true
                    continue
                }
                let tree = sourceGuard.tree
                originals[entry.id] = tree; sizes[entry.id] = (budget.bytes - oldBytes, budget.nodes - oldNodes)
                let destinationTree = try entry.destinationIdentity.map { _ in
                    try ContinuationGuard.observe(entry.destination, cancellation: cancellation, budget: budget, cloudAccess: cloud)
                }
                if let destinationTree, destinationTree.tree.identity != entry.destinationIdentity {
                    throw FileOperationFailure.destinationChanged
                }
                if let inherited = inheritedUnit(for: entry.source) {
                    let suffix = String(entry.source.path.dropFirst(inherited.entry.source.path.count))
                    let relative = suffix.hasPrefix("/") ? String(suffix.dropFirst()) : suffix
                    let source = try inherited.source.projecting(relative, onto: sourceGuard, failure: .sourceChanged)
                    let destination: ContinuationGuard?
                    if keptBoth.contains(entry.id) {
                        // validateContinuation checks the original conflict on
                        // both sides of admission. This unit uses the separately
                        // observed absent name for this attempt and later Stop.
                        guard destinationTree == nil else { throw FileOperationFailure.destinationChanged }
                        destination = nil
                    } else if let observed = destinationTree {
                        guard let original = inherited.destination else { throw FileOperationFailure.destinationChanged }
                        destination = try original.projecting(relative, onto: observed, failure: .destinationChanged)
                    } else {
                        guard inherited.destination?.identities[relative] == nil else { throw FileOperationFailure.destinationChanged }
                        destination = nil
                    }
                    continuationUnits[entry.id] = ContinuationUnit(entry: entry, source: source, destination: destination)
                } else {
                    guard plan.continuation == nil else { throw FileOperationFailure.invalidRequest }
                    continuationUnits[entry.id] = ContinuationUnit(entry: entry, source: sourceGuard, destination: destinationTree)
                }
                guard transferIDs.contains(entry.id) else { continue }
                let cross = plan.isMove && entry.sourceIdentity.device != entry.destinationParent.device
                steps += 1 + (entry.destinationIdentity == nil ? 0 : 1) + (cross ? 1 : 0)
                let needsDestinationArea = !plan.isMove || cross || entry.destinationIdentity != nil
                areas += (needsDestinationArea ? 1 : 0) + (cross ? 1 : 0)
            }
            if refusedDuringPreflight { entries.removeAll { refusedRoots.contains($0.id) } }
            guard budget.nodes + 2 * areas + mergedContainers.count <= OperationLimits.maximumNodes else { throw FileOperationFailure.unsupported }
            try openTransferJournal()
            let pathBytes = (entries + mergedContainers).map { $0.source.path.utf8.count + $0.destination.path.utf8.count }.reduce(0, +)
            try checkingCatalog {
                try journal?.reserveCapacity(steps: steps, areas: areas, locations: areas + 2 * steps, trashIntents: 0,
                    estimatedBytes: 16_384 + steps * 4096 + areas * 1024 + pathBytes * 16)
            }
            hooks.afterAdmission?()
            try cancellation.check()
            for entry in entries + mergedContainers {
                try requireUnprotected(entry.source); try requireUnprotected(entry.destination)
            }
            if let token = plan.continuation { try validateContinuation(token, journal: journal, cancellation: cancellation, cloudAccess: cloud) }
            try plan.continuation?.use.claim()
            guard !entries.isEmpty || !mergedContainers.isEmpty else {
                appendRemaining()
                return completed(nil)
            }
            guard let store = journal else { throw FileOperationFailure.invalidRequest }
            let record = try checkingCatalog {
                try store.beginEdit(operation: plan.isMove ? "Move" : "Copy", reservedID: plan.moveReservation?.recordID)
            }
            attemptedRecordSave = true
            try store.save(record); current = record.snapshot
            for (entryIndex, entry) in entries.enumerated() {
                if cancellation.isCancelled {
                    appendRemaining()
                    try commit(record, in: store)
                    return completed(record.snapshot)
                }
                let previousSteps = record.steps.count
                let previousAreas = record.areas.count
                let previousLocations = record.locations.count
                var privateStorage: PrivateTransferStorage?
                var preparedArea: DirectoryAnchor?
                var renameRefused = false
                var publicationSubmitted = false
                do {
                    try cancellation.check(); try validate(entry, cloudAccess: cloud)
                    guard let original = originals[entry.id], let size = sizes[entry.id],
                          let unit = continuationUnits[entry.id] else { throw FileOperationFailure.invalidRequest }
                    cancellation.progress?.begin(.verifying, source: entry.source, destination: entry.destination,
                        index: entryIndex + 1, count: entries.count, bytes: size.0, items: size.1)
                    guard unit.source.matches(try ContinuationGuard.observe(entry.source, cancellation: cancellation,
                        budget: TraversalBudget(), cloudAccess: cloud)) else {
                        throw FileOperationFailure.sourceChanged
                    }
                    let destinationParent = try openTransferDestinationParent(entry)
                    if CopyDestinationFilesystem.requiresStaging(move: plan.isMove,
                        sourceDevice: original.identity.device, destinationDevice: destinationParent.identity.device,
                        forceCrossVolumeForTest: hooks.forceCrossVolumeMoveFATRefusal?() == true) {
                        try CopyDestinationFilesystem.requireVerifiedStagingDestination(in: destinationParent,
                            forceFATRefusal: hooks.forceFATCopyDestinationRefusal)
                    }
                    let sameVolumeMove = plan.isMove && original.identity.device == destinationParent.identity.device
                    let needsArea = !sameVolumeMove || entry.destinationIdentity != nil
                    privateStorage = externalStorage ?? (prefersPrivateTransferStorage && needsArea
                        ? PrivateTransferStorage.prepare(for: destinationParent, journal: store, cloud: cloud) : nil)
                    if let externalStorage {
                        do { try externalStorage.externalRegistration?.requireRoot(externalStorage.root, cloud: cloud) }
                        catch { throw FileOperationFailure.copyStorageUnavailable }
                    }
                    // A plain same-volume rename needs no staging or retained original.
                    let area = try needsArea
                        ? recoveryArea(in: privateStorage?.root ?? destinationParent, record: record,
                                       journal: store, ordinaryCloudAccess: cloud) : nil
                    preparedArea = area
                    var payload: URL = entry.source
                    var payloadTree = original
                    var memberReceipts: [MoveReferenceReceipt] = []
                    if !sameVolumeMove {
                        guard let area else { throw FileOperationFailure.invalidRequest }
                        payload = area.url.appendingPathComponent("payload")
                        try hooks.beforeTransferStaging?(payload)
                        let sourceParent = try DirectoryAnchor(entry.source.deletingLastPathComponent(), resolve: false)
                        cancellation.progress?.begin(.copying, source: entry.source, destination: entry.destination,
                            index: entryIndex + 1, count: entries.count, bytes: size.0, items: size.1)
                        let receipts = StagingCopyReceipts()
                        let securityReceipts = NativeCopyReceipts()
                        try copyVerifiedNode(sourceParent: sourceParent.fd, sourceName: entry.source.lastPathComponent, destinationParent: area.fd,
                                     destinationName: "payload", originalDevice: original.identity.device, cancellation: cancellation,
                                     faults: hooks.copyFaults, completed: { try receipts.completed($0, $1) },
                                     securityReceipt: { try securityReceipts.append($0) },
                                     ordinarySource: .init(root: entry.source, access: cloud))
                        cancellation.progress?.begin(.verifying, source: entry.source, destination: entry.destination,
                            index: entryIndex + 1, count: entries.count, bytes: size.0 * 2, items: size.1 * 2)
                        // Revalidate the source independently before judging copy equivalence.
                        let sourceComparison = CopyComparison(), destinationComparison = CopyComparison()
                        guard original.matches(try verifiedTree(entry.source, cancellation: cancellation,
                            copyComparison: sourceComparison, ordinaryCloudAccess: cloud)) else { throw FileOperationFailure.sourceChanged }
                        let copy = try verifiedTree(parent: area.fd, name: "payload", cancellation: cancellation, copyComparison: destinationComparison)
                        payloadTree = copy
                        try securityReceipts.validate(source: sourceComparison, destination: destinationComparison, policy: plan.metadataPolicy)
                        if plan.isMove {
                            memberReceipts = Self.memberReceipts(referenceMembers[entry.id] ?? [], entry: entry,
                                source: sourceComparison, destination: destinationComparison)
                        }
                        cancellation.progress?.begin(.syncing, source: entry.source, destination: entry.destination, items: size.1)
                        try hooks.beforeSync?(payload)
                        try syncTree(payload, cancellation: cancellation)
                        try syncDirectory(area)
                        try hooks.beforeStagingProof?(record.id)
                        let persistentVolume = try PersistentVolumeBinding.qualified(in: area)
                        try record.bindPersistentVolume(persistentVolume)
                        let proof = try receipts.proof(parent: area.fd, payload: copy,
                            stepCount: record.steps.count,
                            persistentVolume: persistentVolume,
                            cancellation: cancellation)
                        guard copy.matches(try verifiedTree(parent: area.fd, name: "payload", cancellation: cancellation)),
                              let areaIndex = record.areaIndex(for: area.url) else {
                            throw FileOperationFailure.sourceChanged
                        }
                        try record.setStagingProof(proof, at: areaIndex)
                        let canVerifyThisCopy = record.snapshot.version == 3 && !plan.isMove && plan.continuation == nil && privateStorage != nil
                            && plan.entries.count == 1 && plan.entries.first?.source == entry.source
                            && entries.count == 1 && skippedEntries.isEmpty && mergedContainers.isEmpty
                            && entry.destinationIdentity == nil && original.identity.type == S_IFREG
                            && proof.version == 2 && proof.nodeCount == 1
                        record.setFailureStage(canVerifyThisCopy ? JournalRecord.singlePrivateCopyStage : "staging-proof")
                        try store.save(record)
                        if !canVerifyThisCopy { record.setFailureStage(nil) }
                        try hooks.afterStagingProof?()
                    }
                    hooks.beforeCommit?(); try cancellation.check(); try validate(entry, cloudAccess: cloud)
                    if sameVolumeMove { memberReceipts = Self.memberReceipts(referenceMembers[entry.id] ?? [], entry: entry) }
                    // Recheck the original unit immediately before publication,
                    // after earlier units and this unit's staging have finished.
                    guard unit.source.matches(try ContinuationGuard.observe(entry.source, cancellation: cancellation,
                        budget: TraversalBudget(), cloudAccess: cloud)) else {
                        throw FileOperationFailure.sourceChanged
                    }
                    if let destination = unit.destination,
                       !destination.matches(try ContinuationGuard.observe(entry.destination, cancellation: cancellation,
                           budget: TraversalBudget(), cloudAccess: cloud)) {
                        throw FileOperationFailure.destinationChanged
                    }
                    // Once the first publication rename starts, finish this item as one safe
                    // segment. Stop cannot strand Replace between displacement and publish.
                    let segment = cancellation.segment()
                    cancellation.progress?.begin(.publishing, source: entry.source, destination: entry.destination,
                        index: entryIndex + 1, count: entries.count)
                    if entry.destinationIdentity != nil {
                        guard let area else { throw FileOperationFailure.invalidRequest }
                        try renameStep(entry.destination, area.url.appendingPathComponent("displaced"), expectedIdentity: entry.destinationIdentity,
                            expectedGuard: unit.destination, guardFailure: .destinationChanged,
                            expectedSourceParent: entry.destinationParent, expectedDestinationParent: area.identity,
                            record: record, journal: store, cancellation: segment, protection: protection,
                            ordinaryCloudAccess: cloud, privateTransferRename: privateStorage.map { .init(storage: $0, entry: .displaced) })
                    }
                    try renameStep(payload, entry.destination, expectedTree: payloadTree,
                        expectedGuard: sameVolumeMove ? unit.source : nil,
                        expectedSourceParent: sameVolumeMove ? entry.sourceParent : area?.identity,
                        expectedDestinationParent: entry.destinationParent,
                        record: record, journal: store, cancellation: segment, protection: protection,
                        ordinaryCloudAccess: cloud,
                        privateTransferRename: sameVolumeMove ? nil : privateStorage.map { .init(storage: $0, entry: .payload) },
                        stagedTransferSource: sameVolumeMove ? nil : entry,
                        observeRenameSubmission: {
                            publicationSubmitted = $0
                            renameRefused = !$0
                        })
                    if plan.isMove && !sameVolumeMove {
                        // Native publication may add a root security mark. Its saved
                        // after-image, rather than the staged image, guards retention.
                        guard let publication = record.steps.last, publication.source == payload,
                              publication.destination == entry.destination, let published = publication.after else {
                            throw FileOperationFailure.recoveryUncertain
                        }
                        cancellation.progress?.begin(.retaining, source: entry.source, destination: entry.destination)
                        guard original.matches(try verifiedTree(entry.source, cancellation: segment, ordinaryCloudAccess: cloud))
                        else { throw FileOperationFailure.sourceChanged }
                        let sourceParent = try DirectoryAnchor(entry.source.deletingLastPathComponent(), resolve: false)
                        guard sourceParent.identity.sameObject(as: entry.sourceParent) else { throw FileOperationFailure.sourceChanged }
                        let sourceStorage = prefersPrivateTransferStorage
                            ? PrivateTransferStorage.prepare(for: sourceParent, journal: store, cloud: cloud) : nil
                        let backup = try recoveryArea(in: sourceStorage?.root ?? sourceParent, record: record,
                                                      journal: store, ordinaryCloudAccess: cloud)
                        guard published.matches(try verifiedTree(entry.destination, cancellation: segment, ordinaryCloudAccess: cloud))
                        else { throw FileOperationFailure.recoveryUncertain }
                        try renameStep(entry.source, backup.url.appendingPathComponent("source"), expectedTree: original,
                            expectedGuard: unit.source, expectedSourceParent: entry.sourceParent, expectedDestinationParent: backup.identity,
                            record: record, journal: store, cancellation: segment, protection: protection,
                            ordinaryCloudAccess: cloud, privateTransferRename: sourceStorage.map { .init(storage: $0, entry: .retainedSource) })
                        guard published.matches(try verifiedTree(entry.destination, cancellation: segment, ordinaryCloudAccess: cloud))
                        else { throw FileOperationFailure.recoveryUncertain }
                    }
                    outcomes.append(outcome(entry, .succeeded))
                    for receipt in memberReceipts {
                        if let size = try? receipt.encoded().count, referenceReceiptBytes + size <= 8_388_608 {
                            referenceReceipts.append(receipt); referenceReceiptBytes += size
                        }
                    }
                } catch {
                    let status = operationStatus(error)
                    // Outside the independent file case, a source change
                    // without staging could have been caused by an earlier item.
                    let sourceRefused = status == .failed(.sourceChanged)
                        && (independentFiles || !plan.isMove && record.areas.count > previousAreas)
                    let refusedPublication = [.failed(.destinationChanged), .failed(.conflict)].contains(status)
                        || sourceRefused
                    let stopped = status == .cancelled
                    let preparationRefused = [.failed(.accessDenied), .failed(.notFound), .failed(.outOfSpace),
                                              .failed(.quotaExceeded), .failed(.copyStorageUnavailable)].contains(status)
                    let knownBeforeIntent = record.steps.count == previousSteps && (
                        ((refusedPublication || stopped) && canSettleTransferWithoutIntent(record, previousAreas: previousAreas,
                            previousLocations: previousLocations, cloud: cloud, cancellation: cancellation))
                        || ((preparationRefused || stopped) && canSettleEmptyTransferPreparation(record, previousAreas: previousAreas,
                            previousLocations: previousLocations, area: privateStorage == nil ? nil : preparedArea, cloud: cloud)))
                    let lateRefusal = status == .failed(.conflict) && renameRefused
                        && settleUnappliedPublication(entry, record: record, storage: privateStorage, previousSteps: previousSteps,
                            previousAreas: previousAreas, occupied: true, cloud: cloud, cancellation: cancellation)
                    let unappliedStop = stopped && !publicationSubmitted && !knownBeforeIntent
                        && settleUnappliedPublication(entry, record: record, storage: privateStorage, previousSteps: previousSteps,
                            previousAreas: previousAreas, occupied: false, cloud: cloud, cancellation: cancellation)
                    let settled = knownBeforeIntent || lateRefusal || unappliedStop
                    outcomes.append(outcome(entry, status, recovery: settled ? [] : record.locations))
                    if settled {
                        if stopped {
                            appendRemaining()
                            try commit(record, in: store, stoppedBeforePublication: true)
                            return completed(record.snapshot, stoppedAt: entry.id)
                        }
                        refusedRoots.insert(roots[entry.id]?.id ?? entry.id)
                        continue
                    }
                    // Intent or unverified staging could still need attention.
                    record.setState("needsReview")
                    try? store.save(record)
                    current = record.snapshot
                    appendRemaining()
                    return RecoverableOperationResult(result: FileOperationResult(items: reportedOutcomes(), cancellationRequested: cancellation.isCancelled),
                        recordID: record.id, referenceReceipts: referenceReceipts)
                }
            }
            for container in mergedContainers {
                if cancellation.isCancelled {
                    appendRemaining()
                    try commit(record, in: store)
                    return completed(record.snapshot)
                }
                if refusedRoots.contains(roots[container.id]?.id ?? container.id) {
                    outcomes.append(outcome(container, .notStarted, role: .mergeContainer))
                    continue
                }
                activeContainer = container
                try cancellation.check()
                let parent = try DirectoryAnchor(container.source.deletingLastPathComponent(), resolve: false)
                guard parent.identity.sameObject(as: container.sourceParent) else { throw FileOperationFailure.sourceChanged }
                let anchor = try DirectoryAnchor(container.source, resolve: false)
                guard anchor.identity.sameObject(as: container.sourceIdentity) else { throw FileOperationFailure.sourceChanged }
                let fd = openat(anchor.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw posixFailure() }
                defer { close(fd) }
                let start = try EntrySnapshot(fd: fd)
                let names = try childNames(in: fd, cancellation: cancellation, limit: OperationLimits.maximumNodes)
                let knownAreas = record.areas.filter { $0.url.deletingLastPathComponent().path == container.source.path }
                let onlyRecoveryAreas = try names.allSatisfy { name in
                    guard let area = knownAreas.first(where: { $0.url.lastPathComponent == name }) else { return false }
                    return try EntrySnapshot(parent: fd, name: name).sameObject(as: area.identity)
                }
                guard try EntrySnapshot(fd: fd) == start else { throw FileOperationFailure.sourceChanged }
                if !onlyRecoveryAreas {
                    outcomes.append(outcome(container, .failed(.conflict), role: .mergeContainer))
                    activeContainer = nil
                    continue
                }
                let expected = try verifiedTree(container.source, cancellation: cancellation, ordinaryCloudAccess: cloud)
                guard expected.identity == start else { throw FileOperationFailure.sourceChanged }
                let sourceStorage = prefersPrivateTransferStorage
                    ? PrivateTransferStorage.prepare(for: parent, journal: store, cloud: cloud) : nil
                let area = try recoveryArea(in: sourceStorage?.root ?? parent, record: record, journal: store, ordinaryCloudAccess: cloud)
                try renameStep(container.source, area.url.appendingPathComponent("merged-source"), expectedTree: expected,
                               record: record, journal: store, cancellation: cancellation, protection: protection,
                               ordinaryCloudAccess: cloud, privateTransferRename: sourceStorage.map { .init(storage: $0, entry: .mergedSource) })
                outcomes.append(outcome(container, .succeeded, role: .mergeContainer))
                activeContainer = nil
            }
            try commit(record, in: store)
            appendRemaining()
            return completed(record.snapshot)
        } catch {
            if let id = current?.id, let journal, let latest = try? journal.openEdit(id) {
                latest.setState("needsReview"); try? journal.save(latest); current = latest.snapshot
            }
            if !resolved {
                // Resolution failed before any input mutation. Do not mix partially
                // resolved child choices with invented top-level transfer outcomes.
                entries = plan.entries; mergedContainers = []; outcomes = []
                for entry in plan.entries where roots[entry.id] == nil {
                    roots[entry.id] = (id: entry.id, source: entry.source)
                }
            }
            let status = operationStatus(error)
            if let activeContainer {
                outcomes.append(outcome(activeContainer, status, role: .mergeContainer,
                    recovery: current?.locations ?? []))
            } else {
                outcomes.append(FileOperationOutcome(source: nil, destination: nil, status: status,
                    recoveryURLs: current?.locations ?? [], role: .job))
            }
            // These are the exact resolved units/retirements, not original roots
            // whose contents may already have moved in a partially completed merge.
            appendRemaining()
            // A rechecked selection can fail after a conflict sheet. Independent
            // jobs may continue if this attempt never started a record or mutation.
            let refusedBeforeSubmission = switch status {
            case .failed(let failure): failure.isTransferInputRefusal
            case .cancelled: true
            default: false
            }
            let settled = refusedBeforeSubmission && !attemptedRecordSave && !failedCatalogCheck && plan.continuation == nil
            return RecoverableOperationResult(result: FileOperationResult(items: reportedOutcomes(), cancellationRequested: cancellation.isCancelled),
                recordID: current?.id, transferIsSettled: settled)
        }
    }

    private func canSettleTransferWithoutIntent(_ record: JournalEditSession, previousAreas: Int, previousLocations: Int,
                                                cloud: OrdinaryCloudAccess, cancellation: OperationCancellation) -> Bool {
        if record.areas.count == previousAreas { return record.locations.count == previousLocations }
        guard record.areas.count == previousAreas + 1, record.locations.count == previousLocations + 1,
              let area = record.areas.last else { return false }
        return (try? verifiedTransferStage(area, record: record, frontier: record.steps.count, cloud: cloud,
            cancellation: cancellation)) != nil
    }

    private func canSettleEmptyTransferPreparation(_ record: JournalEditSession, previousAreas: Int, previousLocations: Int,
        area: DirectoryAnchor?, cloud: OrdinaryCloudAccess) -> Bool {
        // A failed catalogue write, an adjacent holding folder, or any staged
        // payload remains reviewable. A private folder containing only its
        // exact, durably recorded owner marker holds no copies to recover.
        guard record.snapshot.version == 3, record.changed.allSatisfy(\.isEmpty) else { return false }
        if record.areas.count == previousAreas { return record.locations.count == previousLocations }
        guard let area, record.areas.count == previousAreas + 1, record.locations.count == previousLocations + 1,
              let saved = record.areas.last, saved.url == area.url, record.locations.last == saved.url,
              saved.stagingProof == nil, saved.identity.sameObject(as: area.identity) else { return false }
        do {
            let before = try EntrySnapshot(fd: area.fd)
            let marker = recoveryMarker(for: record.id)
            try cloud.requireDirectory(area)
            guard try OperationJournal.privateDirectoryEntries(in: area, limit: 1) == [recoveryMarkerName],
                  try OperationJournal.readPrivateRecord(name: recoveryMarkerName, anchor: area, maximumBytes: marker.count) == marker,
                  try EntrySnapshot(fd: area.fd) == before else { return false }
            try area.validate()
            return true
        } catch { return false }
    }

    private func settleUnappliedPublication(_ entry: TransferEntry, record: JournalEditSession,
        storage: PrivateTransferStorage?, previousSteps: Int, previousAreas: Int, occupied: Bool, cloud: OrdinaryCloudAccess,
        cancellation: OperationCancellation) -> Bool {
        // A replacement may already have displaced a destination. Accept only
        // the one unacknowledged publication intent for a formerly vacant name.
        guard record.snapshot.version == 3, entry.destinationIdentity == nil,
              record.steps.count == previousSteps + 1, let step = record.steps.last,
              !step.undone, step.after == nil, step.destination == entry.destination else { return false }
        do {
            let destination = try openTransferDestinationParent(entry)
            guard destination.identity.sameObject(as: step.destinationParent) else { return false }
            let destinationName = entry.destination.lastPathComponent
            try cloud.requireDirectory(destination)
            func checkDestination() throws {
                if occupied {
                    let occupant = try EntrySnapshot(parent: destination.fd, name: destinationName)
                    guard !occupant.sameObject(as: step.before.identity) else { throw FileOperationFailure.sourceChanged }
                } else { try requireAbsent(destinationName, in: destination.fd) }
                try destination.validate()
            }
            try checkDestination()
            if record.areas.count == previousAreas {
                // A same-volume Move has no staged copy. The old name still
                // binds the exact item that the exclusive rename refused.
                guard record.snapshot.operation == "Move", step.source == entry.source,
                      step.sourceParent.device == step.destinationParent.device else { return false }
                let source = try DirectoryAnchor(entry.source.deletingLastPathComponent(), resolve: false)
                guard source.identity.sameObject(as: step.sourceParent), source.identity.sameObject(as: entry.sourceParent)
                else { return false }
                let name = entry.source.lastPathComponent
                try cloud.requireItem(in: source, name: name, matching: step.before.identity)
                guard try EntrySnapshot(parent: source.fd, name: name) == step.before.identity else { return false }
                try source.validate()
            } else {
                guard record.areas.count == previousAreas + 1, let area = record.areas.last,
                      step.source == area.url.appendingPathComponent("payload"),
                      area.stagingProof?.payload.matches(step.before) == true else { return false }
                let staged = try verifiedTransferStage(area, record: record, frontier: previousSteps, cloud: cloud,
                    cancellation: cancellation)
                guard staged.identity.sameObject(as: step.sourceParent) else { return false }
                if let storage {
                    try PrivateTransferStorage.Rename(storage: storage, entry: .payload).requireEntry(from: staged, sourceName: "payload",
                        to: destination, destinationName: entry.destination.lastPathComponent, record: record)
                } else if !OperationJournal.sameURLRepresentation(area.url.deletingLastPathComponent(), destination.url) {
                    return false
                }
            }
            try checkDestination()
            // The unset after-image and inverse bit record a proved no-op.
            try record.markStepUndone(at: previousSteps)
            return true
        } catch { return false }
    }

    private func verifiedTransferStage(_ area: JournalArea, record: JournalEditSession, frontier: Int,
        cloud: OrdinaryCloudAccess, cancellation: OperationCancellation) throws -> DirectoryAnchor {
        let anchor = try DirectoryAnchor(area.url, resolve: false)
        let expected = recoveryMarker(for: record.id)
        try textRequirePrivateDirectory(anchor)
        try cloud.requireDirectory(anchor)
        let check = cancellation.draining()
        guard let proof = area.stagingProof, proof.stepCount == frontier, anchor.identity.sameObject(as: area.identity),
              try OperationJournal.readPrivateRecord(name: recoveryMarkerName, anchor: anchor, maximumBytes: expected.count) == expected,
              try Set(OperationJournal.privateDirectoryEntries(in: anchor, limit: 2)) == [recoveryMarkerName, "payload"],
              try proof.payload.matches(verifiedTree(parent: anchor.fd, name: "payload", cancellation: check, requiresMaterialized: true,
                  ordinarySource: .init(root: area.url.appendingPathComponent("payload"), access: cloud)))
        else { throw FileOperationFailure.recoveryUncertain }
        try proof.requireIdentities(in: anchor, name: "payload", cancellation: check)
        try anchor.validate()
        return anchor
    }

    private func validate(_ entry: TransferEntry, cloudAccess: OrdinaryCloudAccess) throws {
        try validateTransferSource(entry, cloudAccess: cloudAccess)
        let destination = try openTransferDestinationParent(entry)
        try cloudAccess.requireDirectory(destination)
        if let expected = entry.destinationIdentity {
            guard try EntrySnapshot(parent: destination.fd, name: entry.destination.lastPathComponent) == expected else { throw FileOperationFailure.destinationChanged }
            try cloudAccess.requireItem(in: destination, name: entry.destination.lastPathComponent, matching: expected)
        } else { try requireAbsent(entry.destination.lastPathComponent, in: destination.fd) }
    }

    private func validateTransferSource(_ entry: TransferEntry, cloudAccess: OrdinaryCloudAccess) throws {
        let source = try DirectoryAnchor(entry.source.deletingLastPathComponent(), resolve: false)
        guard source.identity.sameObject(as: entry.sourceParent) else { throw FileOperationFailure.sourceChanged }
        try cloudAccess.requireItem(in: source, name: entry.source.lastPathComponent, matching: entry.sourceIdentity)
    }

    private func openTransferDestinationParent(_ entry: TransferEntry) throws -> DirectoryAnchor {
        let parent = try DirectoryAnchor(entry.destination.deletingLastPathComponent(), resolve: false)
        guard parent.identity.sameObject(as: entry.destinationParent) else { throw FileOperationFailure.destinationChanged }
        return parent
    }

    internal func recoveryArea(in parent: DirectoryAnchor, record: JournalEditSession, journal: OperationJournal,
                               ordinaryCloudAccess: OrdinaryCloudAccess? = nil, privateProduction: Bool = false) throws -> DirectoryAnchor {
        let name = ".mac-explorer-recovery-" + UUID().uuidString
        let url = parent.url.appendingPathComponent(name, isDirectory: true)
        try record.appendLocation(url); try journal.save(record)
        try parent.validate()
        try ordinaryCloudAccess?.requireDirectory(parent)
        guard mkdirat(parent.fd, name, 0o700) == 0 else { throw posixFailure() }
        let anchor = try DirectoryAnchor(url, resolve: false)
        guard try EntrySnapshot(parent: parent.fd, name: name).sameObject(as: anchor.identity) else {
            throw FileOperationFailure.destinationChanged
        }
        try record.bindPersistentVolume(in: anchor)
        let fd = openat(anchor.fd, recoveryMarkerName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        let marker = recoveryMarker(for: record.id)
        guard marker.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == marker.count, fsync(fd) == 0 else { throw posixFailure() }
        try syncDirectory(anchor); try syncDirectory(parent)
        try record.appendArea(JournalArea(url: url, identity: anchor.identity,
            privateProductionRoot: privateProduction ? parent.identity : nil))
        try journal.save(record)
        return anchor
    }

    internal func renameStep(_ source: URL, _ destination: URL, expectedIdentity: EntrySnapshot? = nil, expectedTree: VerifiedTree? = nil,
                            expectedQuarantines: [String: Data]? = nil,
                            expectedGuard: ContinuationGuard? = nil, guardFailure: FileOperationFailure = .sourceChanged,
                            expectedSourceParent: EntrySnapshot? = nil,
                            expectedDestinationParent: EntrySnapshot? = nil,
                            record: JournalEditSession, journal: OperationJournal,
                            cancellation: OperationCancellation, protection: HistoryProtection? = nil,
                            ordinaryRename: Bool = false,
                            ordinaryCloudAccess: OrdinaryCloudAccess? = nil,
                            privateTransferRename: PrivateTransferStorage.Rename? = nil,
                            stagedTransferSource: TransferEntry? = nil,
                            osManagedSecurityV1: Bool = false,
                            publicZIPExtractionMarkRequired: Bool? = nil,
                            publicTARExtractionMarkRequired: Bool? = nil,
                            publicProducedTreeV16: PublicProducedTreePurposeV16? = nil,
                            revalidatePublication: (() throws -> Void)? = nil,
                            observeRenameSubmission: ((Bool) -> Void)? = nil) throws {
        try cancellation.check()
        guard (!osManagedSecurityV1 && publicZIPExtractionMarkRequired == nil
                && publicTARExtractionMarkRequired == nil && publicProducedTreeV16 == nil)
            || (osManagedSecurityV1 && [14, 15, 17].contains(record.snapshot.version)
                && (record.snapshot.version == 15) == (publicZIPExtractionMarkRequired != nil)
                && (record.snapshot.version == 17) == (publicTARExtractionMarkRequired != nil)
                && publicProducedTreeV16 == nil && expectedQuarantines == nil && expectedGuard == nil)
            || (osManagedSecurityV1 && record.snapshot.version == 16
                && record.snapshot.producedTreeV16 == publicProducedTreeV16
                && publicProducedTreeV16 != nil && expectedTree?.publicTreeQuarantineV16 != nil
                && publicZIPExtractionMarkRequired == nil && publicTARExtractionMarkRequired == nil
                && expectedQuarantines == nil && expectedGuard == nil) else {
            throw FileOperationFailure.invalidRequest
        }
        let publicMarkRequired = osManagedSecurityV1
            && (record.snapshot.version == 14 || publicZIPExtractionMarkRequired == true
                || publicTARExtractionMarkRequired == true)
        let from = try DirectoryAnchor(source.deletingLastPathComponent(), resolve: false)
        let to = try DirectoryAnchor(destination.deletingLastPathComponent(), resolve: false)
        if let privateTransferRename {
            guard privateTransferRename.entry.permits(record.snapshot, transferring: stagedTransferSource != nil,
                hasTree: expectedTree != nil) else { throw FileOperationFailure.invalidRequest }
            try privateTransferRename.requireEntry(from: from, sourceName: source.lastPathComponent, to: to,
                                                    destinationName: destination.lastPathComponent, record: record)
        }
        if let expectedSourceParent, !from.identity.sameObject(as: expectedSourceParent) { throw guardFailure }
        if let expectedDestinationParent, !to.identity.sameObject(as: expectedDestinationParent) {
            throw FileOperationFailure.destinationChanged
        }
        try ordinaryCloudAccess?.requireDirectory(from)
        try ordinaryCloudAccess?.requireDirectory(to)
        let ordinarySource = ordinaryCloudAccess.map {
            OrdinaryCloudSource(root: source, access: $0,
                allowsPrivateStage: privateTransferRename?.storage.externalRegistration != nil)
        }
        if ordinaryRename {
            guard let expectedIdentity else { throw FileOperationFailure.invalidRequest }
            try OrdinaryRenameAccess.requireLocalItem(in: from, name: source.lastPathComponent, matching: expectedIdentity)
        }
        let beforeSecurity = NativeRenameSecurityProjection()
        let origin = NativeProcessSecurityOrigin.current
        let before: VerifiedTree
        guard expectedQuarantines == nil || expectedGuard == nil else { throw FileOperationFailure.invalidRequest }
        if let expectedGuard {
            let observed = try ContinuationGuard.observe(parent: from.fd, name: source.lastPathComponent,
                cancellation: cancellation, nativeRename: beforeSecurity, ordinarySource: ordinarySource)
            guard expectedGuard.matches(observed) else { throw guardFailure }
            before = observed.tree
        } else { before = try verifiedTree(parent: from.fd, name: source.lastPathComponent, cancellation: cancellation,
            rootURL: source, expectedQuarantines: expectedQuarantines, nativeRename: beforeSecurity,
            osManagedSecurityV1: osManagedSecurityV1,
            publicTreeRequiresEveryNode: publicProducedTreeV16?.requiresMarkOnEveryNode, ordinarySource: ordinarySource) }
        if let expectedIdentity, before.identity != expectedIdentity { throw FileOperationFailure.sourceChanged }
        if let expectedTree, !expectedTree.matches(before) { throw FileOperationFailure.sourceChanged }
        let pinned = try pinEntry(parent: from.fd, name: source.lastPathComponent, matching: before.identity)
        defer { close(pinned) }
        if publicMarkRequired {
            try requireReceivedPublicQuarantine(parent: from, name: source.lastPathComponent,
                descriptor: pinned, identity: before.identity)
        }
        try requireAbsent(destination.lastPathComponent, in: to.fd)
        try record.bindPersistentVolume(in: from)
        try record.bindPersistentVolume(in: to)
        try record.appendNewLocations([source, destination])
        try record.appendStep(JournalStep(source: source, destination: destination, sourceParent: from.identity,
            destinationParent: to.identity, before: before,
            publicZIPExtractionMarkRequired: publicZIPExtractionMarkRequired,
            publicTARExtractionMarkRequired: publicTARExtractionMarkRequired))
        record.setState("mutating"); try journal.save(record)
        hooks.afterIntent?()
        try cancellation.check(); try from.validate(); try to.validate()
        if let expectedGuard {
            let observed = try ContinuationGuard.observe(parent: from.fd, name: source.lastPathComponent,
                cancellation: cancellation, ordinarySource: ordinarySource)
            guard expectedGuard.matches(observed) else { throw guardFailure }
        } else {
            guard before.matches(try verifiedTree(parent: from.fd, name: source.lastPathComponent, cancellation: cancellation,
                rootURL: source, expectedQuarantines: expectedQuarantines,
                osManagedSecurityV1: osManagedSecurityV1,
                publicTreeRequiresEveryNode: publicProducedTreeV16?.requiresMarkOnEveryNode, ordinarySource: ordinarySource))
            else { throw FileOperationFailure.sourceChanged }
        }
        if publicMarkRequired {
            try requireReceivedPublicQuarantine(parent: from, name: source.lastPathComponent,
                descriptor: pinned, identity: before.identity)
        }
        do {
            try cancellation.beginMutation()
            try hooks.beforeExclusiveRename?(source, destination)
            try privateTransferRename?.requireEntry(from: from, sourceName: source.lastPathComponent, to: to,
                                                    destinationName: destination.lastPathComponent, record: record)
            if privateTransferRename?.entry.leavesStorage != true {
                try protection?.requireEntry(parent: from, name: source.lastPathComponent)
            }
            if privateTransferRename?.entry.leavesStorage != false {
                try protection?.requireEntry(parent: to, name: destination.lastPathComponent)
            }
            if ordinaryRename {
                try OrdinaryRenameAccess.requireLocalItem(in: from, name: source.lastPathComponent, matching: before.identity)
            }
            if let ordinaryCloudAccess {
                try ordinaryCloudAccess.requireTree(in: from, name: source.lastPathComponent, matching: before.identity,
                    cancellation: cancellation)
                if let stagedTransferSource { try validateTransferSource(stagedTransferSource, cloudAccess: ordinaryCloudAccess) }
                try ordinaryCloudAccess.requireDirectory(to)
            }
            if let revalidatePublication {
                try revalidatePublication()
                try from.validate(); try to.validate()
            }
            hooks.beforeRename?()
            observeRenameSubmission?(true)
            do { try exclusiveRename(from: from.fd, name: source.lastPathComponent, to: to.fd, name: destination.lastPathComponent) }
            catch FileOperationFailure.conflict {
                observeRenameSubmission?(false)
                throw FileOperationFailure.conflict
            }
            hooks.afterRename?()
            try ordinaryCloudAccess?.requireDirectory(to)
            let relocatedOrdinarySource = ordinaryCloudAccess.map { OrdinaryCloudSource(root: destination, access: $0) }
            let afterSecurity = NativeRenameSecurityProjection()
            let after: VerifiedTree
            if let expectedGuard {
                let observed = try ContinuationGuard.observe(parent: to.fd, name: destination.lastPathComponent,
                    cancellation: cancellation.draining(), nativeRename: afterSecurity, ordinarySource: relocatedOrdinarySource)
                guard expectedGuard.matchesRelocatedIdentities(observed),
                      expectedGuard.tree.matches(observed.tree) || beforeSecurity.permitsNativeTransition(to: afterSecurity, before: before, after: observed.tree, origin: origin)
                else { throw FileOperationFailure.recoveryUncertain }
                after = observed.tree
            } else { after = try verifiedTree(parent: to.fd, name: destination.lastPathComponent, cancellation: cancellation.draining(),
                rootURL: destination, expectedQuarantines: expectedQuarantines, nativeRename: afterSecurity,
                osManagedSecurityV1: osManagedSecurityV1,
                publicTreeRequiresEveryNode: publicProducedTreeV16?.requiresMarkOnEveryNode, ordinarySource: relocatedOrdinarySource) }
            if publicMarkRequired {
                try requireReceivedPublicQuarantine(parent: to, name: destination.lastPathComponent,
                    descriptor: pinned, identity: after.identity)
            }
            guard before.matches(after) || !osManagedSecurityV1
                && beforeSecurity.permitsNativeTransition(to: afterSecurity, before: before, after: after, origin: origin)
            else { throw FileOperationFailure.recoveryUncertain }
            cancellation.progress?.transition(.syncing)
            try from.validate(); try to.validate(); try hooks.beforeSync?(destination); try syncDirectory(from); try syncDirectory(to)
            try record.setStepOutcome(after, at: record.steps.count - 1)
            try journal.save(record)
        } catch {
            let known = [from.currentURL?.appendingPathComponent(source.lastPathComponent),
                         to.currentURL?.appendingPathComponent(destination.lastPathComponent), entryURL(for: pinned, matching: before.identity)].compactMap { $0 }
            try record.appendNewLocations(known)
            record.setState("needsReview"); try? journal.save(record)
            throw error
        }
    }

    /// macOS may finish adding native access metadata while the first post-Trash
    /// observation runs. Retry only unstable observations, with bounded off-main delay.
    /// Every attempt binds the same object and the final stable content/metadata guard.
    internal func verifyNativeTrashResult(_ target: URL, before: VerifiedTree, cancellation: OperationCancellation,
                                          requiresMaterialized: Bool = false, recordID: UUID? = nil,
                                          beforeFamilies: NativeTrashFamilySnapshot? = nil,
                                          ordinaryMode: NativeTrashVerificationMode = .strict,
                                          ordinaryDirectoryAdmission: NativeTrashDirectoryAdmission = .strict,
                                          verifiedRootMetadata: ((NativeTrashRootMetadataProofV4?) -> Void)? = nil,
                                          verifiedQuarantineChange: ((Bool) -> Void)? = nil) throws -> VerifiedTree {
        for attempt in 0..<3 {
            try cancellation.check()
            var checkpoint = OperationDiagnosticCheckpoint.nativeTrashReturnedParent
            var familyFinding: NativeTrashFamilyFinding?
            var rootMetadataProof: NativeTrashRootMetadataProofV4?
            do {
                let parent = try DirectoryAnchor(target.deletingLastPathComponent(), resolve: false)
                checkpoint = .nativeTrashReturnedIdentity
                guard try EntrySnapshot(parent: parent.fd, name: target.lastPathComponent).sameObject(as: before.identity) else {
                    throw FileOperationFailure.recoveryUncertain
                }
                checkpoint = .nativeTrashTreeRead
                let families = beforeFamilies.map { _ in NativeTrashFamilyCollector() }
                #if DEBUG
                let syntheticRootMetadata = hooks.nativeTrashSyntheticRootMetadata
                #else
                let syntheticRootMetadata: NativeTrashSyntheticRootMetadata? = nil
                #endif
                let candidate = try verifiedTree(parent: parent.fd, name: target.lastPathComponent,
                                                 cancellation: cancellation, beforeRootValidation: hooks.duringNativeTrashVerification,
                                                 requiresMaterialized: requiresMaterialized,
                                                 nativeTrashFamilyCollector: families,
                                                 nativeTrashSyntheticRootMetadata: syntheticRootMetadata)
                checkpoint = .nativeTrashParentValidation
                try parent.validate()
                checkpoint = .nativeTrashFingerprint
                if !before.matchesNativeTrashTransition(candidate) {
                    let afterFamilies = families?.snapshot()
                    if let beforeFamilies {
                        if let afterFamilies {
                            familyFinding = beforeFamilies.finding(comparedWith: afterFamilies,
                                before: before, returned: candidate)
                        } else {
                            familyFinding = .unavailable
                        }
                    }
                    let admittedPair = (ordinaryMode == .ordinaryRegularFilePairCandidate
                        || ordinaryMode == .ordinaryRegularFileNativeMetadata)
                        && before.identity.type == S_IFREG && candidate.identity.type == S_IFREG
                        && before.identity.sameObject(as: candidate.identity)
                        && familyFinding == .complete(nativeChanged: [.provenance],
                            osAccessAttributeChanged: true)
                    let admittedOrdinaryMetadata = ordinaryMode == .ordinaryRegularFileNativeMetadata
                        && before.identity.type == S_IFREG && candidate.identity.type == S_IFREG
                        && before.identity.sameObject(as: candidate.identity)
                        && (familyFinding == .complete(nativeChanged: [.quarantine],
                                osAccessAttributeChanged: true)
                            || familyFinding == .complete(nativeChanged: [.quarantine],
                                osAccessAttributeChanged: false))
                        && beforeFamilies.flatMap { prior in
                            afterFamilies.map { later in
                                prior.permitsBoundedRootQuarantineChange(comparedWith: later,
                                    before: before, returned: candidate)
                            }
                        } == true
                    if ordinaryMode == .retainedTextDirectoryRootNativeMetadata,
                       let beforeFamilies, let afterFamilies {
                        rootMetadataProof = beforeFamilies.rootMetadataProof(comparedWith: afterFamilies,
                            before: before, returned: candidate)
                    } else if ordinaryDirectoryAdmission == .nativeRootMetadata,
                              before.identity.isDirectory, candidate.identity.isDirectory,
                              let beforeFamilies, let afterFamilies {
                        rootMetadataProof = beforeFamilies.rootMetadataProof(comparedWith: afterFamilies,
                            before: before, returned: candidate, nativeDirectoryV12: true)
                    } else if ordinaryDirectoryAdmission == .additiveRootOnlyCandidate,
                              before.identity.isDirectory, candidate.identity.isDirectory,
                              let beforeFamilies, let afterFamilies,
                              let proof = beforeFamilies.rootMetadataProof(comparedWith: afterFamilies,
                                  before: before, returned: candidate),
                              proof.validatesAdditiveRoot(before: before, after: candidate) {
                        rootMetadataProof = proof
                    }
                    guard admittedPair || admittedOrdinaryMetadata || rootMetadataProof != nil else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                } else if ordinaryDirectoryAdmission == .nativeRootMetadata,
                          before.identity.isDirectory {
                    guard let beforeFamilies, let afterFamilies = families?.snapshot(),
                          beforeFamilies.permitsExactNativeDirectoryTransition(comparedWith: afterFamilies,
                              before: before, returned: candidate) else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                }
                if let verifiedQuarantineChange {
                    guard let beforeFamilies, let afterFamilies = families?.snapshot(),
                          let changed = beforeFamilies.rootQuarantineChanged(comparedWith: afterFamilies,
                              before: before, returned: candidate) else {
                        throw FileOperationFailure.recoveryUncertain
                    }
                    verifiedQuarantineChange(changed)
                }
                verifiedRootMetadata?(rootMetadataProof)
                return candidate
            } catch {
                if error as? FileOperationFailure == .sourceChanged, checkpoint != .nativeTrashReturnedParent,
                   checkpoint != .nativeTrashReturnedIdentity, attempt < 2 {
                    try cancellation.check()
                    Thread.sleep(forTimeInterval: 0.01 * Double(attempt + 1))
                    continue
                }
                // Report only the final caught boundary. Retried unstable reads
                // are not terminal failures; diagnostics never settle a move.
                cancellation.progress?.observeCaughtFailure(checkpoint, error: error, recordID: recordID,
                    nativeTrashFinding: checkpoint == .nativeTrashFingerprint ? familyFinding : nil)
                throw error
            }
        }
        throw FileOperationFailure.sourceChanged
    }

    internal func trash(_ sources: [URL], observing selection: FileOperationSelection?, cancellation: OperationCancellation,
                        guarded: GuardedTrashPolicy? = nil, ordinaryCloudAccess: OrdinaryCloudAccess? = nil) -> RecoverableOperationResult {
        #if DEBUG
        let requestedMode = hooks.nativeTrashQualificationMode ?? NativeTrashVerificationMode.ordinaryRegularFileNativeMetadata
        // The retained-text directory mode is never an ordinary Trash policy,
        // including when a DEBUG diagnostic sink collects directory families.
        let ordinaryMode: NativeTrashVerificationMode = requestedMode == .retainedTextDirectoryRootNativeMetadata
            ? .strict : requestedMode
        #else
        let ordinaryMode = NativeTrashVerificationMode.ordinaryRegularFileNativeMetadata
        #endif
        let nativeDirectoryContract = nativeTrashPolicy == .regularFilesAndDirectories
            && nativeTrashDirectoryAdmission == .strict
            && ordinaryMode == .ordinaryRegularFileNativeMetadata
        let directoryAdmission: NativeTrashDirectoryAdmission = nativeDirectoryContract
            ? .nativeRootMetadata : nativeTrashDirectoryAdmission
        var active: JournalRecord?
        var activeSession: JournalEditSession?
        var activeCheckpoint: JournalEditSession.Checkpoint?
        func remember(_ session: JournalEditSession) {
            active = session.snapshot; activeCheckpoint = session.checkpoint()
        }
        var store: OperationJournal?
        var outcomes: [FileOperationOutcome] = []
        var unconfirmedItem: Int?
        var failureStage = "source-observation"
        do {
            guard !sources.isEmpty, sources.count <= OperationJournal.maximumInputs else { throw FileOperationFailure.invalidRequest }
            try sources.forEach { try ordinaryCloudAccess?.requirePath($0.deletingLastPathComponent()) }
            let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
            for source in sources { try protection.requireEntry(source) }
            // Reuse the legacy batch preflight for overlap/type/access rules, but perform each
            // native Trash call through the same serial executor after its durable intent.
            cancellation.progress?.begin(.verifying, count: sources.count)
            let budget = TraversalBudget()
            let observations = try sources.map { source -> (URL, EntrySnapshot, EntrySnapshot, VerifiedTree, NativeTrashFamilySnapshot?) in
                let parent = try DirectoryAnchor(source.deletingLastPathComponent())
                let url = parent.url.appendingPathComponent(source.lastPathComponent)
                let needsBoundedProof: Bool
                if ordinaryMode.requiresRegularFilePreflight || directoryAdmission != .strict {
                    let observedIdentity = try EntrySnapshot(parent: parent.fd, name: url.lastPathComponent)
                    needsBoundedProof = ordinaryMode.requiresRegularFilePreflight && observedIdentity.type == S_IFREG
                        || directoryAdmission != .strict && observedIdentity.isDirectory
                } else { needsBoundedProof = false }
                let families: NativeTrashFamilyCollector? = needsBoundedProof || cancellation.progress != nil && FileOperationDiagnostics.hasSink
                    ? NativeTrashFamilyCollector() : nil
                let tree = try verifiedTree(url, cancellation: cancellation, budget: budget, guarded: guarded,
                                            nativeTrashFamilyCollector: families, ordinaryCloudAccess: ordinaryCloudAccess)
                return (url, tree.identity, parent.identity, tree, families?.snapshot())
            }
            for a in observations { for b in observations where a.0 != b.0 {
                guard !b.0.path.hasPrefix(a.0.path + "/"), !a.1.sameObject(as: b.1) else { throw FileOperationFailure.invalidRequest }
            } }
            guard Set(observations.map { $0.0.path }).count == observations.count else { throw FileOperationFailure.invalidRequest }
            if let selection {
                for (url, identity) in zip(selection.urls, selection.identities) {
                    guard let observation = observations.first(where: { $0.0.path == url.path }), observation.1 == identity else { throw FileOperationFailure.sourceChanged }
                }
            }
            let nativeRegularFiles = nativeTrashDirectoryAdmission == .strict
                && ordinaryMode == .ordinaryRegularFileNativeMetadata
                && observations.allSatisfy { $0.1.type == S_IFREG && $0.4 != nil }
            let nativeDirectoryJob = nativeDirectoryContract
                && observations.contains { $0.1.isDirectory }
                && observations.allSatisfy { [S_IFREG, S_IFDIR].contains($0.1.type) && $0.4 != nil }
            switch nativeTrashPolicy {
            case .regularFilesOnly:
                guard nativeRegularFiles else { throw FileOperationFailure.unsupported }
            case .regularFilesAndDirectories:
                guard nativeRegularFiles || nativeDirectoryJob else { throw FileOperationFailure.unsupported }
            case .held, .existingVerifiedPaths: break
            }
            failureStage = "journal-open"
            let journal = try OperationJournal(directory, hooks: hooks.journalHooks, cancellation: cancellation); store = journal
            try protection.historyOpened(journal.anchor)
            try journal.reserveCapacity(steps: sources.count, areas: 0, locations: sources.count * 3, trashIntents: sources.count,
                estimatedBytes: 16_384 + sources.count * 8192 + sources.reduce(0) { $0 + $1.path.utf8.count * 16 })
            let record = try directoryAdmission == .additiveRootOnlyCandidate
                ? journal.beginAdditiveRootTrashEdit()
                : nativeDirectoryJob ? journal.beginNativeDirectoryTrashEdit()
                    : nativeRegularFiles ? journal.beginNativeTrashEdit()
                    : journal.beginEdit(operation: "Move to Trash")
            activeSession = record
            for observation in observations {
                let parent = try DirectoryAnchor(observation.0.deletingLastPathComponent(), resolve: false)
                guard parent.identity.sameObject(as: observation.2) else { throw FileOperationFailure.sourceChanged }
                try record.bindPersistentVolume(in: parent)
            }
            try record.appendLocations(observations.map { $0.0 }); record.setState("mutating")
            try journal.save(record); remember(record)
            for (index, observation) in observations.enumerated() {
                let (url, identity, parentIdentity, before, beforeFamilies) = observation
                if cancellation.isCancelled {
                    outcomes += observations.dropFirst(index).map { FileOperationOutcome(source: $0.0, destination: nil, status: .notStarted, recoveryURLs: []) }
                    break
                }
                try cancellation.check()
                try record.appendTrashIntent(JournalTrashIntent(source: url, sourceParent: parentIdentity, before: before))
                try journal.save(record); remember(record)
                cancellation.progress?.begin(.retaining, source: url)
                failureStage = "native-trash-call"
                let result = legacy.execute(.trash(sources: [url]), observing: FileOperationSelection(urls: [url], identities: [identity]),
                    cancellation: cancellation.draining(), beforeMutation: {
                        try protection.requireEntry(url)
                        try guarded?.validateRoot(index)
                        if ordinaryMode.requiresRegularFilePreflight && before.identity.type == S_IFREG
                            || directoryAdmission != .strict && before.identity.isDirectory {
                            #if DEBUG
                            try self.hooks.nativeTrashBeforeSourceRecheck?()
                            let measured = self.hooks.nativeTrashPreflightMeasured
                            let meter = measured == nil ? nil : NativeTrashWalkMeter()
                            let started = DispatchTime.now().uptimeNanoseconds
                            #else
                            let meter: NativeTrashWalkMeter? = nil
                            #endif
                            let candidateDirectory = directoryAdmission != .strict && before.identity.isDirectory
                            let rewalkFamilies = candidateDirectory ? NativeTrashFamilyCollector() : nil
                            let current = try verifiedTree(url, cancellation: cancellation, guarded: guarded,
                                                           requiresMaterialized: candidateDirectory,
                                                           nativeTrashFamilyCollector: rewalkFamilies,
                                                           nativeTrashWalkMeter: meter, ordinaryCloudAccess: ordinaryCloudAccess)
                            #if DEBUG
                            if let meter, let measured {
                                let proof = meter.snapshot
                                guard proof.valid else { throw FileOperationFailure.unsupported }
                                measured(proof.entries, proof.bodyBytes,
                                         DispatchTime.now().uptimeNanoseconds - started)
                            }
                            #endif
                            guard before.matches(current) else { throw FileOperationFailure.sourceChanged }
                            if candidateDirectory {
                                guard let beforeFamilies, let rewalk = rewalkFamilies?.snapshot(),
                                      beforeFamilies.matchesPreMutationRewalk(rewalk,
                                          before: before, current: current) else {
                                    throw FileOperationFailure.sourceChanged
                                }
                            }
                        }
                        if let ordinaryCloudAccess {
                            let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
                            guard parent.identity.sameObject(as: parentIdentity) else { throw FileOperationFailure.sourceChanged }
                            try ordinaryCloudAccess.requireTree(in: parent, name: url.lastPathComponent,
                                matching: identity, cancellation: cancellation)
                        }
                    })
                guard let item = result.items.first else { throw FileOperationFailure.recoveryUncertain }
                outcomes.append(item)
                if item.status == .succeeded { unconfirmedItem = outcomes.count - 1 }
                let known = ([item.destination].compactMap { $0 } + item.recoveryURLs)
                failureStage = "record-native-result"
                try record.appendNewLocations(known)
                remember(record) // Keep the native returned location even when its durable save fails.
                try journal.save(record); remember(record)
                guard item.status == .succeeded, let destination = item.destination else { throw FileOperationFailure.recoveryUncertain }
                failureStage = "target-parent-anchor"
                let targetParent = try DirectoryAnchor(destination.deletingLastPathComponent())
                try record.bindPersistentVolume(in: targetParent)
                let target = targetParent.url.appendingPathComponent(destination.lastPathComponent)
                failureStage = "target-content-verification"
                var firstRootAddition: NativeTrashRootMetadataProofV4?
                var nativeMarkChanged: Bool?
                let after = try verifyNativeTrashResult(target, before: before, cancellation: cancellation.draining(),
                                                       requiresMaterialized: guarded != nil ||
                                                           directoryAdmission != .strict && before.identity.isDirectory,
                                                       recordID: record.id, beforeFamilies: beforeFamilies,
                                                       ordinaryMode: ordinaryMode,
                                                       ordinaryDirectoryAdmission: directoryAdmission,
                                                       verifiedRootMetadata: { firstRootAddition = $0 },
                                                       verifiedQuarantineChange: (nativeRegularFiles || nativeDirectoryJob)
                                                           && before.identity.type == S_IFREG
                                                           ? { nativeMarkChanged = $0 } : nil)
                failureStage = "source-parent-revalidation"
                let originalParent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
                guard originalParent.identity.sameObject(as: parentIdentity) else { throw FileOperationFailure.recoveryUncertain }
                try requireAbsent(url.lastPathComponent, in: originalParent.fd)
                let directoryPostSync = nativeDirectoryJob && before.identity.isDirectory
                if firstRootAddition == nil && !directoryPostSync {
                    try record.appendStep(JournalStep(source: url, destination: target, sourceParent: parentIdentity,
                                                    destinationParent: targetParent.identity, before: before, after: after,
                                                    nativeTrashMarkChanged: nativeMarkChanged))
                    try record.appendLocation(target)
                    remember(record)
                }
                failureStage = "source-parent-sync"
                if firstRootAddition != nil || directoryPostSync { try hooks.beforeSync?(target) }
                try syncDirectory(originalParent)
                failureStage = "target-parent-sync"
                try syncDirectory(targetParent)
                if firstRootAddition != nil || directoryPostSync {
                    failureStage = "target-post-sync-verification"
                    var finalRootAddition: NativeTrashRootMetadataProofV4?
                    let final = try verifyNativeTrashResult(target, before: before, cancellation: cancellation.draining(),
                        requiresMaterialized: true, recordID: record.id, beforeFamilies: beforeFamilies,
                        ordinaryMode: ordinaryMode, ordinaryDirectoryAdmission: directoryAdmission,
                        verifiedRootMetadata: { finalRootAddition = $0 })
                    guard after.matches(final), firstRootAddition == finalRootAddition else {
                        throw FileOperationFailure.sourceChanged
                    }
                    try record.appendStep(JournalStep(source: url, destination: target, sourceParent: parentIdentity,
                        destinationParent: targetParent.identity, before: before, after: final,
                        nativeTrashRootAddition: firstRootAddition,
                        nativeTrashDirectoryDescendantIdentity: nativeDirectoryJob
                            ? beforeFamilies?.directoryDescendantIdentityWitness : nil))
                    try record.appendLocation(target)
                    remember(record)
                }
                failureStage = "record-validated-result"
                try journal.save(record); remember(record)
                unconfirmedItem = nil
            }
            failureStage = "record-completion"
            record.setState("committed"); try journal.save(record); remember(record)
        } catch {
            if let unconfirmedItem {
                let item = outcomes[unconfirmedItem]
                var locations = item.recoveryURLs
                if let returned = item.destination, !locations.contains(returned) { locations.append(returned) }
                outcomes[unconfirmedItem] = FileOperationOutcome(source: item.source, destination: item.destination,
                    status: .failed(.recoveryUncertain), recoveryURLs: locations)
            }
            if let record = activeSession, let checkpoint = activeCheckpoint, let store {
                do {
                    try record.restore(checkpoint)
                    record.setState("needsReview"); record.setFailureStage(failureStage)
                    try? store.save(record); remember(record)
                } catch { /* A stale checkpoint grants no new persistence authority. */ }
            }
            outcomes.append(FileOperationOutcome(source: nil, destination: nil, status: operationStatus(error),
                recoveryURLs: active?.locations ?? [], role: .job))
            let attempted = Set(outcomes.compactMap(\.source))
            outcomes += sources.filter { !attempted.contains($0) }.map { FileOperationOutcome(source: $0, destination: nil, status: .notStarted, recoveryURLs: []) }
        }
        return RecoverableOperationResult(result: FileOperationResult(items: outcomes, cancellationRequested: cancellation.isCancelled), recordID: active?.id)
    }

    private func simple(source: URL?, parent: URL, name: String, observing: FileOperationSelection?, cancellation: OperationCancellation,
                        ordinaryCloudAccess: OrdinaryCloudAccess? = nil) -> RecoverableOperationResult {
        var record: JournalRecord?
        var journal: OperationJournal?
        var edit: JournalEditSession?
        var verifiedPrivateStage: (area: DirectoryAnchor, tree: VerifiedTree, target: URL)?
        var mayHavePublished = false
        do {
            try validateName(name)
            if source != nil { try OrdinaryRenameAccess.requireLocalParentPath(parent) }
            try ordinaryCloudAccess?.requirePath(parent)
            let destination = try DirectoryAnchor(parent)
            try ordinaryCloudAccess?.requireDirectory(destination)
            let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
            if let source { try protection.requireEntry(source) }
            try protection.requireEntry(parent: destination, name: name)
            if let observing {
                for (url, snapshot) in zip(observing.urls, observing.identities) {
                    if url.path == destination.url.path {
                        guard snapshot.sameObject(as: destination.identity) else { throw FileOperationFailure.destinationChanged }
                    } else if let source, url.path == source.path {
                        let anchor = try DirectoryAnchor(source.deletingLastPathComponent(), resolve: false)
                        guard try EntrySnapshot(parent: anchor.fd, name: source.lastPathComponent) == snapshot else { throw FileOperationFailure.sourceChanged }
                    } else { throw FileOperationFailure.invalidRequest }
                }
            }
            try requireAbsent(name, in: destination.fd)
            let originalSource = try source.map { try EntrySnapshot(parent: destination.fd, name: $0.lastPathComponent) }
            if let source, let originalSource {
                try OrdinaryRenameAccess.requireLocalItem(in: destination, name: source.lastPathComponent, matching: originalSource)
            }
            if let source, let observing, let originalSource {
                for (url, identity) in zip(observing.urls, observing.identities) where url.path == source.path {
                    guard identity == originalSource else { throw FileOperationFailure.sourceChanged }
                }
            }
            let store = try OperationJournal(directory, hooks: hooks.journalHooks, cancellation: cancellation); journal = store
            try protection.historyOpened(store.anchor)
            try store.validateWritableCatalog()
            cancellation.progress?.begin(.planning, source: source, destination: parent.appendingPathComponent(name))
            if let source { _ = try verifiedTree(source, cancellation: cancellation) }
            try store.reserveCapacity(steps: 1, areas: source == nil ? 1 : 0, locations: 3, trashIntents: 0,
                estimatedBytes: 16_384 + parent.path.utf8.count * 16 + name.utf8.count * 8)
            try cancellation.check()
            let value = try store.beginEdit(operation: source == nil ? "New Folder" : "Rename")
            edit = value
            try store.save(value); record = value.snapshot
            let input: URL, inputParent: EntrySnapshot
            var storage: PrivateTransferStorage?
            if let source {
                input = destination.url.appendingPathComponent(source.lastPathComponent)
                inputParent = destination.identity
            }
            else {
                if prefersPrivateTransferStorage, let ordinaryCloudAccess {
                    storage = PrivateTransferStorage.prepare(for: destination, journal: store, cloud: ordinaryCloudAccess)
                }
                let area = try recoveryArea(in: storage?.root ?? destination, record: value, journal: store,
                                            ordinaryCloudAccess: ordinaryCloudAccess)
                try ordinaryCloudAccess?.requireDirectory(area)
                guard mkdirat(area.fd, "payload", 0o755) == 0 else { throw posixFailure() }
                input = area.url.appendingPathComponent("payload", isDirectory: true)
                inputParent = area.identity
                if storage != nil {
                    let tree = try verifiedTree(parent: area.fd, name: "payload", cancellation: cancellation)
                    let empty = try area.openDescendant(input, requiringResident: true)
                    guard tree.identity == empty.identity,
                          try GroupedCopyFilesystemEvidence.children(in: empty, cancellation: cancellation, limit: 1).isEmpty
                    else { throw FileOperationFailure.sourceChanged }
                    verifiedPrivateStage = (area, tree, destination.url.appendingPathComponent(name))
                }
            }
            try destination.validate()
            try renameStep(input, destination.url.appendingPathComponent(name), expectedIdentity: originalSource,
                expectedTree: verifiedPrivateStage?.tree,
                expectedSourceParent: inputParent, expectedDestinationParent: destination.identity,
                record: value, journal: store, cancellation: cancellation, protection: protection, ordinaryRename: source != nil,
                ordinaryCloudAccess: ordinaryCloudAccess, privateTransferRename: storage.map { .init(storage: $0, entry: .newFolder) },
                observeRenameSubmission: { mayHavePublished = $0 })
            value.setState("committed"); try store.save(value); record = value.snapshot
            return RecoverableOperationResult(result: FileOperationResult(items: [FileOperationOutcome(source: source, destination: destination.url.appendingPathComponent(name), status: .succeeded, recoveryURLs: [])], cancellationRequested: cancellation.isCancelled), recordID: value.id)
        } catch {
            let status = operationStatus(error)
            if !mayHavePublished, let verifiedPrivateStage, let journal, let edit,
               settlePrivateCreationWithoutPublication(status, at: verifiedPrivateStage.target,
                    area: verifiedPrivateStage.area, tree: verifiedPrivateStage.tree,
                    record: edit, journal: journal, cancellation: cancellation.draining()) {
                return RecoverableOperationResult(result: FileOperationResult(items: [
                    FileOperationOutcome(source: nil, destination: verifiedPrivateStage.target, status: status, recoveryURLs: [])
                ], cancellationRequested: cancellation.isCancelled), recordID: edit.id, transferIsSettled: true)
            }
            // The newest durable revision remains authoritative even if an inout operation threw.
            if let journal, let id = record?.id, let latest = try? journal.openEdit(id) {
                latest.setState("needsReview"); try? journal.save(latest); record = latest.snapshot
            }
            let outcome: FileOperationStatus = verifiedPrivateStage != nil && mayHavePublished
                && (status == .failed(.conflict) || status == .cancelled)
                ? .failed(.recoveryUncertain) : status
            return RecoverableOperationResult(result: FileOperationResult(items: [FileOperationOutcome(source: source, destination: parent.appendingPathComponent(name), status: outcome, recoveryURLs: record?.locations ?? [])], cancellationRequested: cancellation.isCancelled), recordID: record?.id)
        }
    }

    private func failure(_ error: Error, sources: [URL] = []) -> RecoverableOperationResult {
        RecoverableOperationResult(result: FileOperationResult(items: [FileOperationOutcome(source: nil, destination: nil, status: operationStatus(error), recoveryURLs: [], role: .job)] + sources.map { FileOperationOutcome(source: $0, destination: nil, status: .notStarted, recoveryURLs: []) }, cancellationRequested: error is CancellationError), recordID: nil)
    }
}

internal struct RecoveryHooks: Sendable {
    /// Generated tests may force a refusal on APFS to exercise both boundaries;
    /// production still checks the native filesystem before this hook.
    var forceFATCopyDestinationRefusal: (@Sendable () -> Bool)?
    /// Test-only extra crossing signal; never makes a real crossing look local.
    var forceCrossVolumeMoveFATRefusal: (@Sendable () -> Bool)?
    var fat32DataExportBoundary: (@Sendable (FAT32DataExportBoundary) throws -> Void)?
    var afterTransferDestinationObservation: (@Sendable () -> Void)?
    var selectionGroup = SelectionGroupHooks()
    var textEditor = TextEditorHooksV2()
    var archiveProduction = ArchiveProductionHooks()
    var beforeTransferStaging: (@Sendable (URL) throws -> Void)?
    var beforeStagingProof: (@Sendable (UUID) throws -> Void)?
    var afterStagingProof: (@Sendable () throws -> Void)?
    var beforeSync: (@Sendable (URL) throws -> Void)?
    var beforeExclusiveRename: (@Sendable (URL, URL) throws -> Void)?
    var journalHooks = JournalStorageHooks()
    var copyFaults = CopyFaultHooks()
    var groupedCopy = GroupedCopyHooks()
    var groupedRecovery = GroupedCopyRecoveryHooks()
    var groupedRetention = GroupedCopyRetentionHooks()
    var afterAdmission: (@Sendable () -> Void)?
    var retentionTrash: (@Sendable (URL) throws -> URL)?
    var duringNativeTrashVerification: (@Sendable () -> Void)?
    #if DEBUG
    var nativeTrashQualificationMode: NativeTrashVerificationMode?
    var nativeTrashSyntheticRootMetadata: NativeTrashSyntheticRootMetadata?
    /// Generated inverse-only postwalk metadata, never written to the filesystem.
    var nativeTrashInverseRestoredSyntheticRootMetadata: NativeTrashSyntheticRootMetadata?
    /// Generated Delete-stage postwalk metadata, never written to the filesystem.
    var nativeTrashDeleteStagedSyntheticRootMetadata: NativeTrashSyntheticRootMetadata?
    /// Generated-only stage boundary for descendant and journal fault controls.
    var nativeTrashDeleteAfterStageRename: (@Sendable (URL) throws -> Void)?
    var nativeTrashBeforeSourceRecheck: (@Sendable () throws -> Void)?
    /// entries, body bytes and elapsed monotonic nanoseconds of the extra walk.
    var nativeTrashPreflightMeasured: (@Sendable (Int, Int64, UInt64) -> Void)?
    #endif
    var beforeCommit: (@Sendable () -> Void)?
    var afterIntent: (@Sendable () -> Void)?
    var beforeRename: (@Sendable () -> Void)?
    var afterRename: (@Sendable () -> Void)?
    var afterAdoptionMove: (@Sendable (@escaping @Sendable () -> Bool) throws -> Void)?
    /// Generated owned-Trash fixtures only; production leaves these nil.
    var afterOwnedTrashUnlink: (@Sendable (Int) throws -> Void)?
    var afterOwnedTrashDeleteBeforeConfirm: (@Sendable () throws -> Void)?
    #if DEBUG || TRAVERSE_SFTP_EDITOR_QA
    var privateDownloadMarkProbe: (@Sendable (DownloadPrivateMarkProbeResult) -> Void)?
    #endif
}

internal func syncDirectory(_ anchor: DirectoryAnchor) throws {
    // Darwin supports fsync on O_SEARCH directory descriptors. Sync the pinned
    // directory without requesting read/list access to its children (notably Trash).
    guard fsync(anchor.fd) == 0 else { throw posixFailure() }
}

internal func syncTree(_ url: URL, cancellation: OperationCancellation) throws {
    let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
    try syncTree(parent: parent.fd, name: url.lastPathComponent, cancellation: cancellation)
}

internal func syncTree(parent: Int32, name: String, expectedRoot: EntrySnapshot? = nil,
                       cancellation: OperationCancellation) throws {
    let budget = TraversalBudget()
    func visit(_ parent: Int32, _ name: String, _ depth: Int) throws {
        try cancellation.check()
        let value = try EntrySnapshot(parent: parent, name: name)
        if depth == 0, let expectedRoot, value != expectedRoot { throw FileOperationFailure.sourceChanged }
        try budget.consume(value, depth: depth)
        if value.type == S_IFLNK { cancellation.progress?.advance(items: 1); return }
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (value.isDirectory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        guard try EntrySnapshot(fd: fd) == value else { throw FileOperationFailure.sourceChanged }
        if value.isDirectory {
            for child in try childNames(in: fd, cancellation: cancellation, limit: budget.remaining) { try visit(fd, child, depth + 1) }
        }
        guard fsync(fd) == 0 else { throw posixFailure() }
        cancellation.progress?.advance(items: 1)
    }
    try visit(parent, name, 0)
}

internal func pinEntry(parent: Int32, name: String, matching identity: EntrySnapshot) throws -> Int32 {
    let fd = openat(parent, name, O_EVTONLY | O_SYMLINK | O_NONBLOCK | O_CLOEXEC)
    guard fd >= 0 else { throw posixFailure() }
    do {
        guard try EntrySnapshot(fd: fd).sameObject(as: identity) else { throw FileOperationFailure.sourceChanged }
        return fd
    } catch { close(fd); throw error }
}

package func entryURL(for fd: Int32, matching identity: EntrySnapshot) -> URL? {
    var bytes = [CChar](repeating: 0, count: Int(PATH_MAX))
    guard bytes.withUnsafeMutableBufferPointer({ fcntl(fd, F_GETPATH, UnsafeMutableRawPointer($0.baseAddress!)) }) == 0,
          let terminator = bytes.firstIndex(of: 0),
          let path = String(bytes: bytes[..<terminator].map { UInt8(bitPattern: $0) }, encoding: .utf8) else { return nil }
    let url = URL(fileURLWithPath: path)
    guard let parent = try? DirectoryAnchor(url.deletingLastPathComponent(), resolve: false),
          let entry = try? EntrySnapshot(parent: parent.fd, name: url.lastPathComponent), entry.sameObject(as: identity) else { return nil }
    return url
}
