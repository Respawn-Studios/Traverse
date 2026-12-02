import CryptoKit
import Darwin
@_spi(ApplicationOwnership) import ExplorerCore
import Foundation

/// A checked resident file in the explicitly chosen iCloud folder.
@_spi(ApplicationOwnership)
public struct ICloudResidentCopySelection: Sendable {
    internal enum Contents: Sendable {
        case text, document

        var maximumBytes: Int { self == .text ? 64 << 10 : ICloudResidentCopySelection.maximumDocumentBytes }

        func admitsSize(_ bytes: Int64) -> Bool {
            ((self == .text ? 0 : 1)...Int64(maximumBytes)).contains(bytes)
        }

        init?(row: FileEntry) {
            guard row.kind == .file, row.hasListedFileIdentity, !row.isDataless, let bytes = row.byteCount else { return nil }
            if ICloudDocumentData.isVisualDocument(row.url) { self = .document }
            else if ["txt", "md", "markdown", "csv", "tsv", "json", "jsonc", "yaml", "yml", "toml", "log"]
                .contains(row.url.pathExtension.lowercased()) { self = .text }
            else { return nil }
            guard admitsSize(bytes) else { return nil }
        }
    }

    public static let maximumDocumentBytes = 4 << 20
    internal let folder: ICloudTextCopyFolder
    internal let file: ICloudResidentFile
    internal let contents: Contents
    public var name: String { file.entry.name }
    public var url: URL { folder.url.appendingPathComponent(name) }

    public static func supports(_ row: FileEntry) -> Bool {
        Contents(row: row) != nil
    }

    fileprivate static func observe(_ row: FileEntry, in folder: ICloudTextCopyFolder, contents: Contents,
                                     admitting admission: ICloudResidentAdmission, check: () throws -> Void)
        throws -> (selection: Self, parent: DirectoryAnchor) {
        guard row.kind == .file, row.hasListedFileIdentity, !row.isDataless,
              row.url.lastPathComponent == row.name,
              OperationJournal.sameURLRepresentation(row.url.deletingLastPathComponent(), folder.url) else {
            throw FileOperationFailure.invalidRequest
        }
        try check()
        let parent = try folder.openCurrent(admittedBy: admission.folder)
        let file = try ICloudResidentFile.observe(row, in: parent)
        guard contents.admitsSize(file.entry.identity.size) else { throw FileOperationFailure.unsupported }
        try file.requireCurrent(in: parent, admitting: admission.currentFile)
        try folder.validate(parent, admittedBy: admission.folder)
        try check()
        return (.init(folder: folder, file: file, contents: contents), parent)
    }

    fileprivate func checkedParent(in admission: ICloudResidentAdmission) throws -> DirectoryAnchor {
        let parent = try folder.openCurrent(admittedBy: admission.folder)
        try file.requireCurrent(in: parent, admitting: admission.currentFile)
        try folder.validate(parent, admittedBy: admission.folder)
        return parent
    }
}

extension RecoverableFileOperations {
    @_spi(ApplicationOwnership)
    public func observeICloudResidentCopy(_ row: FileEntry, in folder: ICloudTextCopyFolder,
        retaining access: (any Sendable)? = nil) async throws -> ICloudResidentCopySelection {
        try await observeICloudResidentCopy(row, in: folder, retaining: access, admission: .native)
    }

    internal func observeICloudResidentCopy(_ row: FileEntry, in folder: ICloudTextCopyFolder,
        retaining access: (any Sendable)? = nil, admission: ICloudResidentAdmission) async throws -> ICloudResidentCopySelection {
        guard folder.engine == continuationSession, let contents = ICloudResidentCopySelection.Contents(row: row) else {
            throw FileOperationFailure.invalidRequest
        }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            return try ICloudResidentCopySelection.observe(row, in: folder, contents: contents, admitting: admission,
                                                            check: cancellation.check).selection
        }
    }

    /// Recheck the exact original of a local Preview draft. The user requests
    /// a coordinated read explicitly because macOS may fetch an evicted file.
    @_spi(ApplicationOwnership)
    public func readICloudDraftOriginal(_ original: LocalTextPreviewCopySource, row: FileEntry, in folder: ICloudTextCopyFolder,
                                       retaining access: (any Sendable)? = nil) async throws -> TextDocumentValue {
        try await readICloudDraftOriginal(original, row: row, in: folder, retaining: access, admission: .native)
    }

    internal func readICloudDraftOriginal(_ original: LocalTextPreviewCopySource, row: FileEntry, in folder: ICloudTextCopyFolder,
                                         retaining access: (any Sendable)? = nil, admission: ICloudResidentAdmission) async throws -> TextDocumentValue {
        guard folder.engine == continuationSession, OperationJournal.sameURLRepresentation(original.url, row.url) else {
            throw FileOperationFailure.sourceChanged
        }
        let coordination = ICloudFileCoordination()
        return try await withTaskCancellationHandler {
            try await worker(preventingMaterialization: true) { cancellation in
                defer { withExtendedLifetime(access) {} }
                let (selected, parent) = try ICloudResidentCopySelection.observe(row, in: folder, contents: .text,
                    admitting: admission, check: cancellation.check)
                guard original.identifiesOriginal(at: selected.url, in: parent, matching: selected.file.entry.identity) else {
                    throw FileOperationFailure.sourceChanged
                }
                let captured = try Self.coordinateResidentCopy(selected, admitting: admission,
                    using: coordination.native, check: cancellation.check)
                _ = try selected.checkedParent(in: admission)
                try cancellation.check()
                return try TextDocumentValue.original(captured.data)
            }
        } onCancel: { coordination.cancel() }
    }

    /// The caller explicitly approved a coordinated read of this one file.
    /// macOS can attempt to fetch a file if it was evicted during coordination.
    @_spi(ApplicationOwnership)
    public func prepareICloudResidentCopy(_ selected: ICloudResidentCopySelection,
        into directory: URL, observing expectedParent: FileOperationSelection,
        excluding chosenCloudRoots: [URL], retaining access: any Sendable) async throws -> ReceivedFilePlan {
        try await prepareICloudResidentCopy(selected, into: directory, observing: expectedParent,
            excluding: chosenCloudRoots, retaining: access, admission: .native)
    }

    internal func prepareICloudResidentCopy(_ selected: ICloudResidentCopySelection,
        into directory: URL, observing expectedParent: FileOperationSelection,
        excluding chosenCloudRoots: [URL], retaining access: any Sendable,
        admission: ICloudResidentAdmission) async throws -> ReceivedFilePlan {
        guard selected.folder.engine == continuationSession,
              receivedDownloadPublicQuarantinePolicy == .sourceQualification else {
            throw FileOperationFailure.unsupported
        }
        defer { withExtendedLifetime(access) {} }
        let cloudRoots = chosenCloudRoots + [selected.folder.rootURL]
        let target = try await observeLocalPublicationDirectory(directory, chosenCloudRoots: cloudRoots)
        guard expectedParent.urls == [target.url], expectedParent.identities.count == 1,
              expectedParent.identities[0].sameObject(as: target.identity) else {
            throw FileOperationFailure.destinationChanged
        }
        let coordination = ICloudFileCoordination()
        return try await withTaskCancellationHandler {
            try await prepareLocalICloudSnapshot(target, name: selected.name) { check in
                // The received-file worker checks the actual target and vacant
                // name before requesting the selected provider document.
                let captured = try Self.coordinateResidentCopy(selected, admitting: admission,
                    using: coordination.native, check: check)
                if selected.contents == .text { _ = try TextDocumentValue.original(captured.data) }
                return ICloudResidentCopyProducer(data: captured.data, requiresFreshProvenance: captured.hasProvenance,
                    selected: selected, admission: admission, access: access)
            }
        } onCancel: {
            coordination.cancel()
        }
    }

    private static func coordinateResidentCopy(_ selected: ICloudResidentCopySelection, admitting admission: ICloudResidentAdmission,
        using coordinator: NSFileCoordinator, check: @Sendable () throws -> Void) throws -> (data: Data, hasProvenance: Bool) {
        try check()
        let parent = try selected.checkedParent(in: admission)
        var coordinationError: NSError?
        var read: Result<(Data, Bool), Error>?
        coordinator.coordinate(readingItemAt: selected.url, options: .withoutChanges, error: &coordinationError) { actual in
            read = Result {
                try withoutMaterialization {
                    guard OperationJournal.sameURLRepresentation(actual, selected.url) else { throw FileOperationFailure.sourceChanged }
                    try check()
                    try selected.folder.validate(parent, admittedBy: admission.folder)
                    try selected.file.requireCurrent(in: parent, admitting: admission.currentFile)
                    let generation = try localDataGeneration(at: actual)
                    let captured = try LocalTextComparisonRead.withRegularFile(at: actual, within: parent,
                        expecting: selected.file.entry.identity, requiresUnquarantinedSource: true, checkCancellation: check) { fd in
                        let protection = try ICloudDocumentData.checkSource(fd)
                        let bytes = try boundedRegularFileBytes(fd, maximumBytes: selected.contents.maximumBytes,
                            checkCancellation: check)
                        guard try ICloudDocumentData.checkSource(fd) == protection else { throw FileOperationFailure.sourceChanged }
                        return (bytes, protection.provenance != nil)
                    }
                    guard try generation.isEqual(localDataGeneration(at: actual)) else { throw FileOperationFailure.sourceChanged }
                    try selected.file.requireCurrent(in: parent, admitting: admission.currentFile)
                    try selected.folder.validate(parent, admittedBy: admission.folder)
                    return captured
                }
            }
        }
        try check()
        if let coordinationError { throw coordinationError }
        guard let read else { throw FileOperationFailure.unavailable }
        return try read.get()
    }

    private static func localDataGeneration(at url: URL) throws -> any NSObjectProtocol {
        let fresh = URL(fileURLWithPath: url.path)
        guard let generation = try fresh.resourceValues(forKeys: [.generationIdentifierKey]).generationIdentifier else {
            throw FileOperationFailure.unsupported
        }
        return generation
    }

}

internal struct ICloudResidentCopyProducer: ArchiveFileProducer {
    let data: Data
    let requiresFreshProvenance: Bool
    let selected: ICloudResidentCopySelection
    let admission: ICloudResidentAdmission
    let access: any Sendable

    var preview: ArchiveProductionPreview {
        .init(files: 1, folders: 0, logicalBytes: UInt64(data.count), longestPathBytes: 0)
    }

    func validate(check: @Sendable () throws -> Void) throws {
        defer { withExtendedLifetime(access) {} }
        try check()
        guard selected.contents.admitsSize(Int64(data.count)), data.count == selected.file.entry.identity.size else {
            throw FileOperationFailure.unsupported
        }
        _ = try withoutMaterialization { try selected.checkedParent(in: admission) }
        try check()
    }

    func produce(into descriptor: Int32, check: @Sendable () throws -> Void,
        progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        throw FileOperationFailure.unsupported
    }

    func produceMarkedSnapshot(into descriptor: Int32, at stageURL: URL, check: @Sendable () throws -> Void,
        progress: @Sendable (UInt64, Int) -> Void) throws -> AuthoredZIPProducedFile {
        try validate(check: check)
        try requireNoExtendedACL(descriptor, failure: .copyMetadataMismatch)
        let mark: OSManagedQuarantineCandidate.Witness
        do { mark = try OSManagedQuarantineCandidate.prepareReceivedEmptyStage(descriptor, at: stageURL) }
        catch { throw FileOperationFailure.copyMetadataMismatch }
        let security = try AuthoredZIPSecurityWitness.observe(descriptor)
        guard let quarantine = security.quarantine,
              !requiresFreshProvenance || security.provenance != nil else { throw FileOperationFailure.copyMetadataMismatch }
        try writeAllFileBytes(data, to: descriptor, check: check)
        do { try mark.require(descriptor, at: stageURL) }
        catch { throw FileOperationFailure.copyMetadataMismatch }
        try requireNoExtendedACL(descriptor, failure: .copyMetadataMismatch)
        try security.requireMatch(descriptor)
        let result = try EntrySnapshot(fd: descriptor)
        guard result.type == S_IFREG, result.size == data.count else { throw FileOperationFailure.destinationChanged }
        try check()
        progress(UInt64(data.count), 1)
        let node = ArchiveProducedNode(relative: "", device: result.device, inode: result.inode, kind: result.type,
            birthSeconds: result.birthSeconds, birthNanoseconds: result.birthNanos,
            changedSeconds: result.changedSeconds, changedNanoseconds: result.changedNanos,
            size: result.size, contentSHA256: Data(SHA256.hash(data: data)),
            expectedQuarantineSHA256: Data(SHA256.hash(data: quarantine)))
        return .init(node: node, security: security)
    }
}
