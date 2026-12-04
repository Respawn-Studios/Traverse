import CryptoKit
import Darwin
@_spi(ApplicationOwnership) import ExplorerCore
import Foundation

/// A checked resident file in the explicitly chosen iCloud folder.
@_spi(ApplicationOwnership)
public struct ICloudResidentCopySelection: Sendable {
    internal enum Contents: Sendable {
        case text, document
        static let textExtensions: Set<String> = ["txt", "md", "markdown", "csv", "tsv", "json", "jsonc", "yaml", "yml", "toml", "log"]

        var maximumBytes: Int { self == .text ? 64 << 10 : ICloudResidentCopySelection.maximumDocumentBytes }

        func admitsSize(_ bytes: Int64) -> Bool {
            ((self == .text ? 0 : 1)...Int64(maximumBytes)).contains(bytes)
        }

        init?(row: FileEntry) {
            guard row.kind == .file, row.hasListedFileIdentity, !row.isDataless, let bytes = row.byteCount else { return nil }
            if ICloudDocumentData.isVisualDocument(row.url) { self = .document }
            else if Self.textExtensions.contains(row.url.pathExtension.lowercased()) { self = .text }
            else { return nil }
            guard admitsSize(bytes) else { return nil }
        }
    }

    public static let maximumDocumentBytes = 16 << 20
    internal let folder: ICloudTextCopyFolder
    internal let file: ICloudResidentFile
    internal let contents: Contents
    public var name: String { file.entry.name }
    public var url: URL { folder.url.appendingPathComponent(name) }

    public static func supports(_ row: FileEntry) -> Bool {
        Contents(row: row) != nil
    }

    public static func supportsDuplicate(_ row: FileEntry) -> Bool { Contents(row: row) == .text }

    public func duplicateNameIssue(_ newName: String) -> String? {
        guard (try? validateName(newName)) != nil, !newName.hasPrefix(".") else { return "Enter a valid file name." }
        guard newName.caseInsensitiveCompare(name) != .orderedSame else { return "Choose a distinct new name." }
        guard (name as NSString).pathExtension.utf8.elementsEqual((newName as NSString).pathExtension.utf8) else {
            return "Keep the existing file extension."
        }
        return nil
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

    internal func checkedParent(in admission: ICloudResidentAdmission) throws -> DirectoryAnchor {
        let parent = try folder.openCurrent(admittedBy: admission.folder)
        try file.requireCurrent(in: parent, admitting: admission.currentFile)
        try folder.validate(parent, admittedBy: admission.folder)
        return parent
    }
}

/// Foundation's opaque data generation stays within the synchronous worker that captured it.
internal struct ICloudResidentCopyRevision {
    let protection: CopySecurity
    let generation: any NSObjectProtocol

    init(at url: URL, descriptor: Int32) throws {
        generation = try Self.localDataGeneration(at: url)
        protection = try ICloudDocumentData.checkSource(descriptor)
    }

    func requireMatch(at url: URL, descriptor: Int32) throws {
        guard try generation.isEqual(Self.localDataGeneration(at: url)),
              try ICloudDocumentData.checkSource(descriptor) == protection,
              try generation.isEqual(Self.localDataGeneration(at: url)) else { throw FileOperationFailure.sourceChanged }
    }

    private static func localDataGeneration(at url: URL) throws -> any NSObjectProtocol {
        let fresh = URL(fileURLWithPath: url.path)
        guard let generation = try fresh.resourceValues(forKeys: [.generationIdentifierKey]).generationIdentifier else {
            throw FileOperationFailure.unsupported
        }
        return generation
    }
}

internal struct ICloudResidentCopySnapshot {
    let data: Data
    let revision: ICloudResidentCopyRevision
    var protection: CopySecurity { revision.protection }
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
        if selected.contents == .document {
            return try await prepareLocalICloudSnapshot(target, name: selected.name) { check in
                try check()
                return ICloudResidentCopyProducer(input: .document, selected: selected, admission: admission, access: access)
            }
        }
        let coordination = ICloudFileCoordination()
        return try await withTaskCancellationHandler {
            try await prepareLocalICloudSnapshot(target, name: selected.name) { check in
                // The received-file worker checks the target and vacant name
                // before the selected text is coordinated.
                let captured = try Self.coordinateResidentCopy(selected, admitting: admission,
                    using: coordination.native, check: check)
                _ = try TextDocumentValue.original(captured.data)
                return ICloudResidentCopyProducer(input: .text(captured.data, requiresProvenance: captured.protection.provenance != nil),
                    selected: selected, admission: admission, access: access)
            }
        } onCancel: {
            coordination.cancel()
        }
    }

    internal static func coordinateResidentCopy(_ selected: ICloudResidentCopySelection, admitting admission: ICloudResidentAdmission,
        using coordinator: NSFileCoordinator, check: @Sendable () throws -> Void) throws -> ICloudResidentCopySnapshot {
        guard selected.contents == .text else { throw FileOperationFailure.invalidRequest }
        let (data, revision) = try withCoordinatedICloudResidentFile(selected, admitting: admission, using: coordinator, check: check) { fd, _ in
            let data = try boundedRegularFileBytes(fd, maximumBytes: selected.contents.maximumBytes, checkCancellation: check)
            guard Int64(data.count) == selected.file.entry.identity.size else { throw FileOperationFailure.sourceChanged }
            return data
        }
        return .init(data: data, revision: revision)
    }

    fileprivate static func withCoordinatedICloudResidentFile<Value>(_ selected: ICloudResidentCopySelection,
        admitting admission: ICloudResidentAdmission, using coordinator: NSFileCoordinator, check: @Sendable () throws -> Void,
        readFile: (Int32, ICloudResidentCopyRevision) throws -> Value) throws -> (Value, ICloudResidentCopyRevision) {
        try check()
        let parent = try selected.checkedParent(in: admission)
        var coordinationError: NSError?
        var read: Result<(Value, ICloudResidentCopyRevision), Error>?
        try check()
        coordinator.coordinate(readingItemAt: selected.url, options: .withoutChanges, error: &coordinationError) { actual in
            read = Result {
                try withoutMaterialization {
                    guard OperationJournal.sameURLRepresentation(actual, selected.url) else { throw FileOperationFailure.sourceChanged }
                    try check()
                    try selected.folder.validate(parent, admittedBy: admission.folder)
                    try selected.file.requireCurrent(in: parent, admitting: admission.currentFile)
                    let captured = try LocalTextComparisonRead.withRegularFile(at: actual, within: parent,
                        expecting: selected.file.entry.identity, requiresUnquarantinedSource: true, checkCancellation: check) { fd in
                        let revision = try ICloudResidentCopyRevision(at: actual, descriptor: fd)
                        let value = try readFile(fd, revision)
                        try revision.requireMatch(at: actual, descriptor: fd)
                        return (value, revision)
                    }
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

    internal static func requireICloudCopyRevision(_ captured: ICloudResidentCopySnapshot,
        of selected: ICloudResidentCopySelection, in parent: DirectoryAnchor, admitting admission: ICloudResidentAdmission,
        check: @Sendable () throws -> Void) throws {
        try selected.folder.validate(parent, admittedBy: admission.folder)
        try selected.file.requireCurrent(in: parent, admitting: admission.currentFile)
        do {
            try LocalTextComparisonRead.withRegularFile(at: selected.url, within: parent,
                expecting: selected.file.entry.identity, requiresUnquarantinedSource: true, checkCancellation: check) { fd in
                    try captured.revision.requireMatch(at: selected.url, descriptor: fd)
                    guard try boundedRegularFileBytes(fd, maximumBytes: selected.contents.maximumBytes,
                                                      checkCancellation: check) == captured.data else {
                        throw FileOperationFailure.sourceChanged
                    }
                    try captured.revision.requireMatch(at: selected.url, descriptor: fd)
            }
        } catch is TextComparisonReadFailure {
            throw FileOperationFailure.sourceChanged
        } catch FileOperationFailure.unsupported {
            throw FileOperationFailure.sourceChanged
        } catch FileOperationFailure.copyMetadataMismatch {
            throw FileOperationFailure.sourceChanged
        }
        try selected.file.requireCurrent(in: parent, admitting: admission.currentFile)
        try selected.folder.validate(parent, admittedBy: admission.folder)
    }

}

internal struct ICloudResidentCopyProducer: ArchiveFileProducer {
    fileprivate enum Input: Sendable {
        case text(Data, requiresProvenance: Bool)
        case document
    }

    fileprivate let input: Input
    let selected: ICloudResidentCopySelection
    let admission: ICloudResidentAdmission
    let access: any Sendable

    var streamsDocument: Bool { if case .document = input { return true }; return false }

    var preview: ArchiveProductionPreview {
        .init(files: 1, folders: 0, logicalBytes: UInt64(selected.file.entry.identity.size), longestPathBytes: 0)
    }

    func validate(check: @Sendable () throws -> Void) throws {
        defer { withExtendedLifetime(access) {} }
        try check()
        guard selected.contents.admitsSize(selected.file.entry.identity.size), (selected.contents == .document) == streamsDocument else {
            throw FileOperationFailure.unsupported
        }
        if case .text(let data, _) = input, data.count != selected.file.entry.identity.size { throw FileOperationFailure.sourceChanged }
        _ = try withoutMaterialization { try selected.checkedParent(in: admission) }
        try check()
    }

    func produce(into descriptor: Int32, check: @Sendable () throws -> Void,
        progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        throw FileOperationFailure.unsupported
    }

    func produceMarkedSnapshot(into descriptor: Int32, in stage: DirectoryAnchor, coordinating coordinator: NSFileCoordinator?,
        check: @Sendable () throws -> Void, afterFirstDocumentChunk: () throws -> Void,
        progress: @Sendable (UInt64, Int) -> Void) throws -> (AuthoredZIPProducedFile, ICloudResidentCopyRevision?) {
        try validate(check: check)
        try requireNoExtendedACL(descriptor, failure: .copyMetadataMismatch)
        let stageURL = stage.url.appendingPathComponent("payload")
        let mark: OSManagedQuarantineCandidate.Witness
        do { mark = try OSManagedQuarantineCandidate.prepareReceivedEmptyStage(descriptor, at: stageURL) }
        catch { throw FileOperationFailure.copyMetadataMismatch }
        let security = try AuthoredZIPSecurityWitness.observe(descriptor)
        guard let quarantine = security.quarantine else { throw FileOperationFailure.copyMetadataMismatch }
        let digest: Data
        let revision: ICloudResidentCopyRevision?
        switch input {
        case .text(let data, let requiresProvenance):
            guard !requiresProvenance || security.provenance != nil else { throw FileOperationFailure.copyMetadataMismatch }
            try writeAllFileBytes(data, to: descriptor, check: check)
            digest = Data(SHA256.hash(data: data))
            revision = nil
        case .document:
            guard let coordinator else { throw FileOperationFailure.invalidRequest }
            let empty = try EntrySnapshot(fd: descriptor)
            let transferred = try RecoverableFileOperations.withCoordinatedICloudResidentFile(
                selected, admitting: admission, using: coordinator, check: check) { source, observed in
                guard observed.protection.provenance == nil || security.provenance != nil else {
                    throw FileOperationFailure.copyMetadataMismatch
                }
                // The coordinator can wait on the provider. Recheck the
                // original private and marked stage before the first byte.
                try stage.validate()
                try textRequirePrivateDirectory(stage)
                guard empty.size == 0, empty.mode & 0o7777 == 0o600, try EntrySnapshot(fd: descriptor) == empty,
                      try EntrySnapshot(parent: stage.fd, name: "payload") == empty else { throw FileOperationFailure.destinationChanged }
                try requireNoExtendedACL(descriptor, failure: .copyMetadataMismatch)
                do { try mark.require(descriptor, at: stageURL) }
                catch { throw FileOperationFailure.copyMetadataMismatch }
                try security.requireMatch(descriptor)
                var previous = 0
                return try ICloudDocumentData.digest(source, copyingTo: descriptor, maximumBytes: selected.contents.maximumBytes, check: check) { offset, _ in
                    if previous == 0 { try afterFirstDocumentChunk() }
                    try check()
                    progress(UInt64(offset - previous), 0)
                    previous = offset
                }
            }
            digest = transferred.0
            revision = transferred.1
        }
        do { try mark.require(descriptor, at: stageURL) }
        catch { throw FileOperationFailure.copyMetadataMismatch }
        try requireNoExtendedACL(descriptor, failure: .copyMetadataMismatch)
        try security.requireMatch(descriptor)
        let result = try EntrySnapshot(fd: descriptor)
        guard result.type == S_IFREG, result.size == selected.file.entry.identity.size else { throw FileOperationFailure.destinationChanged }
        try check()
        progress(streamsDocument ? 0 : UInt64(result.size), 1)
        let node = ArchiveProducedNode(relative: "", device: result.device, inode: result.inode, kind: result.type,
            birthSeconds: result.birthSeconds, birthNanoseconds: result.birthNanos,
            changedSeconds: result.changedSeconds, changedNanoseconds: result.changedNanos,
            size: result.size, contentSHA256: digest,
            expectedQuarantineSHA256: Data(SHA256.hash(data: quarantine)))
        return (.init(node: node, security: security), revision)
    }

    func requireDocumentRevision(_ revision: ICloudResidentCopyRevision, check: @Sendable () throws -> Void) throws {
        defer { withExtendedLifetime(access) {} }
        try withoutMaterialization {
            let parent = try selected.checkedParent(in: admission)
            do {
                try LocalTextComparisonRead.withRegularFile(at: selected.url, within: parent,
                    expecting: selected.file.entry.identity, requiresUnquarantinedSource: true, checkCancellation: check) { fd in
                    try revision.requireMatch(at: selected.url, descriptor: fd)
                }
            } catch is TextComparisonReadFailure { throw FileOperationFailure.sourceChanged }
            catch FileOperationFailure.unsupported { throw FileOperationFailure.sourceChanged }
            catch FileOperationFailure.copyMetadataMismatch { throw FileOperationFailure.sourceChanged }
            try selected.file.requireCurrent(in: parent, admitting: admission.currentFile)
            try selected.folder.validate(parent, admittedBy: admission.folder)
            try check()
        }
    }
}
