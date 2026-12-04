import Darwin
import Dispatch
import ExplorerCore
import Foundation
import Synchronization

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
    /// Generated experiment only. Reports the flag request before the native copy submission.
    var sparseDataExperiment: (@Sendable (Bool, OperationCancellation) -> Void)?
    /// Generated measurement of completed nested clone receipts.
    var didClonePrivateDirectoryFile: (@Sendable () -> Void)?
    var groupedCopy = GroupedCopyHooks()
    var groupedRecovery = GroupedCopyRecoveryHooks()
    var groupedRetention = GroupedCopyRetentionHooks()
    var afterAdmission: (@Sendable () -> Void)?
    var retentionTrash: (@Sendable (URL) throws -> URL)?
    var duringNativeTrashVerification: (@Sendable () -> Void)?
    #if DEBUG
    var beforePrivateEmptyCleanupIntent: (@Sendable () throws -> Void)?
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
    var beforeMoveSourceVerificationLane: (@Sendable (Int, OperationCancellation) -> Void)?
    var beforeMoveUndoVerificationLane: (@Sendable (Int, OperationCancellation) -> Void)?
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
                       expectedEntries: [String: EntrySnapshot]? = nil,
                       cancellation: OperationCancellation) throws {
    let budget = TraversalBudget()
    func visit(_ parent: Int32, _ name: String, _ relative: String, _ depth: Int) throws {
        try cancellation.check()
        let value = try EntrySnapshot(parent: parent, name: name)
        if depth == 0, let expectedRoot, value != expectedRoot { throw FileOperationFailure.sourceChanged }
        if let expectedEntries, expectedEntries[relative] != value { throw FileOperationFailure.sourceChanged }
        try budget.consume(value, depth: depth)
        if value.type == S_IFLNK { cancellation.progress?.advance(items: 1); return }
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (value.isDirectory ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw posixFailure() }
        defer { close(fd) }
        guard try EntrySnapshot(fd: fd) == value else { throw FileOperationFailure.sourceChanged }
        if value.isDirectory {
            for child in try childNames(in: fd, cancellation: cancellation, limit: budget.remaining) {
                let childPath = expectedEntries == nil ? "" : (relative.isEmpty ? child : relative + "/" + child)
                try visit(fd, child, childPath, depth + 1)
            }
        }
        if expectedEntries != nil {
            guard try EntrySnapshot(fd: fd) == value, try EntrySnapshot(parent: parent, name: name) == value
            else { throw FileOperationFailure.sourceChanged }
        }
        guard fsync(fd) == 0 else { throw posixFailure() }
        cancellation.progress?.advance(items: 1)
    }
    try visit(parent, name, "", 0)
    if let expectedEntries, budget.nodes != expectedEntries.count { throw FileOperationFailure.sourceChanged }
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
