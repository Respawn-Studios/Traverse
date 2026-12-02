import CryptoKit
import Darwin
import ExplorerCore
import Foundation

// The one-file core retains the committed object until an editor can pin it.
// The descriptor is immutable and validation uses positioned reads or fstat.
internal final class OneFileMaterializationReceipt: Sendable {
    let fd: Int32, destination: URL, parent: EntrySnapshot, after: EntrySnapshot
    let contentSHA256: Data
    let archiveSecurity: AuthoredZIPSecurityWitness?
    init(descriptor: Int32, record: JournalRecord, contentSHA256: Data,
         archiveSecurity: AuthoredZIPSecurityWitness?) throws {
        guard record.state == "committed", record.steps.count == 1,
              let step = record.steps.first, let after = step.after, !step.undone,
              try EntrySnapshot(fd: descriptor) == after.identity,
              after.identity.sameObject(as: step.before.identity) else { throw FileOperationFailure.recoveryUncertain }
        let pin = fcntl(descriptor, F_DUPFD_CLOEXEC, 3)
        guard pin >= 0 else { throw posixFailure() }
        fd = pin; destination = step.destination; parent = step.destinationParent; self.after = after.identity
        self.contentSHA256 = contentSHA256; self.archiveSecurity = archiveSecurity
    }
    deinit { close(fd) }
    func validate(_ file: TextPinnedFileV2, bytes: Data, cancellation: OperationCancellation) throws {
        guard file.url == destination, file.parent.identity.sameObject(as: parent), file.bytes == bytes,
              try EntrySnapshot(fd: fd) == after, try EntrySnapshot(fd: file.fd) == after,
              try textProjection(fd, volume: file.volume, cancellation: cancellation) == file.witness else {
            throw FileOperationFailure.sourceChanged
        }
        try file.validate(cancellation: cancellation)
    }
}
internal struct OneFileProductionExecution {
    let result: RecoverableOperationResult
    let materialization: OneFileMaterializationReceipt?
    let publicationMayHaveOccurred: Bool
}

/// The inline reader admits this exact path, parent and regular file. A text
/// copy may reread it, but acquires no permission to save into that source.
public struct LocalTextPreviewCopySource: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    package static let maximumBytes = 64 << 10

    public let url: URL
    private let parent: EntrySnapshot
    private let file: EntrySnapshot
    private let chosenRoot: (url: URL, identity: EntrySnapshot)?
    private let binaryPropertyList: BinaryPropertyListText?

    package init(url: URL, parent: EntrySnapshot, file: EntrySnapshot,
                 chosenRoot: (url: URL, identity: EntrySnapshot)? = nil) {
        self.url = url
        self.parent = parent
        self.file = file
        self.chosenRoot = chosenRoot
        binaryPropertyList = nil
    }

    package init(url: URL, parent: EntrySnapshot, file: EntrySnapshot, binaryPropertyList: BinaryPropertyListText) {
        self.url = url
        self.parent = parent
        self.file = file
        self.binaryPropertyList = binaryPropertyList
        chosenRoot = nil
    }

    public var description: String { "<selected preview text for a local copy>" }
    public var debugDescription: String { description }
    var chosenRootURL: URL? { chosenRoot?.url }
    public var convertedPropertyList: TextDocumentValue? { binaryPropertyList?.document }
    var outputLimit: Int { binaryPropertyList == nil ? Self.maximumBytes : BinaryPropertyListText.maximumBytes }

    func identifiesOriginal(at candidate: URL, in directory: DirectoryAnchor, matching facts: EntrySnapshot) -> Bool {
        OperationJournal.sameURLRepresentation(url, candidate)
            && directory.identity.sameObject(as: parent) && facts.sameObject(as: file)
    }

    package func reread(excluding chosenCloudRoots: [URL] = [], check: () throws -> Void) throws -> TextDocumentValue {
        try withoutMaterialization {
            try check()
            let ordinary = OrdinaryCloudAccess(chosenCloudRoots: chosenCloudRoots, refusal: .cloudTextSourceUnsupported)
            if binaryPropertyList != nil { try ordinary.requirePath(url) }
            let root = try chosenRoot.map { witness in
                let anchor = try DirectoryAnchor(witness.url, resolve: false)
                guard anchor.identity.sameObject(as: witness.identity) else { throw FileOperationFailure.sourceChanged }
                try validateResidentRoot(anchor)
                return anchor
            }
            let directoryURL = url.deletingLastPathComponent()
            let directory = try root?.openDescendant(directoryURL, requiringResident: true) ?? DirectoryAnchor(directoryURL, resolve: false)
            guard directory.identity.sameObject(as: parent) else { throw FileOperationFailure.sourceChanged }
            do {
                if let binaryPropertyList {
                    return try binaryPropertyList.readCopy(in: directory, source: url, matching: file, access: ordinary, check: check)
                }
                let bytes = try LocalTextComparisonRead.fileBytes(at: url, within: directory, maximumBytes: Self.maximumBytes,
                    expecting: file, requiresUnquarantinedSource: true, checkCancellation: check)
                if let root { try validateResidentRoot(root) }
                return try TextDocumentValue.original(bytes)
            } catch is TextComparisonReadFailure {
                throw FileOperationFailure.sourceChanged
            }
        }
    }

    private func validateResidentRoot(_ root: DirectoryAnchor) throws {
        var native = stat()
        guard root.isOnLocalVolume, fstat(root.fd, &native) == 0,
              native.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw FileOperationFailure.sourceChanged }
        try root.validate()
    }
}

package struct LocalFilePublicationDirectory: Sendable {
    package let url: URL
    let identity: EntrySnapshot
    let chosenCloudRoots: [URL]

    init(_ target: DirectoryAnchor, chosenCloudRoots: [URL] = []) {
        url = target.url
        identity = target.identity
        self.chosenCloudRoots = chosenCloudRoots
    }

    package var selection: FileOperationSelection { .init(urls: [url], identities: [identity]) }

    @discardableResult
    package func validate() throws -> DirectoryAnchor {
        let target = try DirectoryAnchor(url, resolve: false)
        guard target.identity.sameObject(as: identity) else { throw FileOperationFailure.destinationChanged }
        try requireEligible(target)
        return target
    }

    func requireEligible(_ target: DirectoryAnchor) throws {
        try Self.requireEligible(target, chosenCloudRoots: chosenCloudRoots)
    }

    static func open(_ directory: URL, resolve: Bool = false, chosenCloudRoots: [URL] = []) throws -> DirectoryAnchor {
        if KnownCloudLocation.contains(directory, including: chosenCloudRoots) {
            throw FileOperationFailure.cloudTextDestinationUnsupported
        }
        let target = try DirectoryAnchor(directory, resolve: resolve)
        try requireEligible(target, chosenCloudRoots: chosenCloudRoots)
        return target
    }

    private static func requireEligible(_ target: DirectoryAnchor, chosenCloudRoots: [URL]) throws {
        try target.validate()
        if KnownCloudLocation.contains(target.url, including: chosenCloudRoots) {
            throw FileOperationFailure.cloudTextDestinationUnsupported
        }
        var volume = statfs(), directory = stat()
        guard fstatfs(target.fd, &volume) == 0,
              volume.f_flags & UInt32(MNT_LOCAL) != 0, volume.f_flags & UInt32(MNT_RDONLY) == 0,
              fstat(target.fd, &directory) == 0, directory.st_flags & UInt32(SF_DATALESS) == 0 else {
            throw FileOperationFailure.unsupported
        }
        guard try URL(fileURLWithPath: target.url.path, isDirectory: true)
            .resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem != true else {
            throw FileOperationFailure.cloudTextDestinationUnsupported
        }
        try target.validate()
    }
}

internal struct BoundedLocalFileProducer: ArchiveFileProducer {
    enum Input: Sendable {
        case text(TextDocumentValue, previewCopy: LocalTextPreviewCopySource?)
        case syncedMedia(SyncedMediaCopySource)
    }

    let input: Input
    let destination: LocalFilePublicationDirectory
    var isSyncedMediaCopy: Bool { if case .syncedMedia = input { true } else { false } }
    var ownerOnlyMode: Bool {
        switch input {
        case .text(_, let source): source != nil
        case .syncedMedia: true
        }
    }
    var preview: ArchiveProductionPreview {
        let bytes = switch input {
        case .text(let contents, _): UInt64(contents.encoded.count)
        case .syncedMedia(let source): source.byteCount
        }
        return .init(files: 1, folders: 0, logicalBytes: bytes, longestPathBytes: 0)
    }
    func validate(check: @Sendable () throws -> Void) throws {
        try check()
        try withoutMaterialization {
            switch input {
            case .text(let contents, let previewCopy):
                let readback = try TextDocumentValue.originalLocal(contents.encoded)
                guard readback.format.encoding == contents.format.encoding, readback.format.bom == contents.format.bom,
                      readback.text.utf8.elementsEqual(contents.text.utf8), readback.lines == contents.lines,
                      contents.lines == 1 || readback.format.lineEnding == contents.format.lineEnding else {
                    throw FileOperationFailure.invalidRequest
                }
                if let previewCopy, try previewCopy.reread(excluding: destination.chosenCloudRoots, check: check).encoded != contents.encoded {
                    throw FileOperationFailure.sourceChanged
                }
            case .syncedMedia(let source):
                try source.validate(check: check)
            }
            try destination.validate()
        }
    }
    func produce(into descriptor: Int32, check: @Sendable () throws -> Void,
                 progress: @Sendable (UInt64, Int) -> Void) throws -> ArchiveProducedNode {
        let data: Data
        switch input {
        case .text(let contents, _):
            try validate(check: check)
            data = contents.encoded
        case .syncedMedia(let source):
            data = try withoutMaterialization {
                try destination.validate()
                return try source.read(check: check)
            }
        }
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard path.withUnsafeMutableBufferPointer({ fcntl(descriptor, F_GETPATH, UnsafeMutableRawPointer($0.baseAddress!)) }) == 0 else { throw posixFailure() }
        let string = path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let url = URL(fileURLWithPath: string)
        let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
        try textRequirePrivateDirectory(parent)
        var facts = stat()
        guard url.lastPathComponent == "payload", parent.url.lastPathComponent.hasPrefix(".mac-explorer-recovery-"),
              fstat(descriptor, &facts) == 0, facts.st_uid == geteuid(), facts.st_nlink == 1,
              facts.st_size == 0, facts.st_mode & S_IFMT == S_IFREG,
              try EntrySnapshot(fd: descriptor) == EntrySnapshot(parent: parent.fd, name: url.lastPathComponent) else {
            throw FileOperationFailure.recoveryUncertain
        }
        if ownerOnlyMode { try requireNoExtendedACL(descriptor, failure: .copyMetadataMismatch) }
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try check(); try textRequirePrivateDirectory(parent)
                let count = write(descriptor, bytes.baseAddress!.advanced(by: offset), min(16_384, bytes.count - offset))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw posixFailure() }; offset += count; progress(UInt64(count), 0)
            }
        }
        guard fchmod(descriptor, ownerOnlyMode ? 0o600 : 0o644) == 0 else { throw posixFailure() }
        try textSync(descriptor); try check(); try textRequirePrivateDirectory(parent)
        let observed = try EntrySnapshot(fd: descriptor)
        guard observed.size == Int64(data.count),
              observed == (try EntrySnapshot(parent: parent.fd, name: url.lastPathComponent)) else { throw FileOperationFailure.sourceChanged }
        progress(0, 1)
        return ArchiveProducedNode(relative: "", device: observed.device, inode: observed.inode, kind: observed.type,
            birthSeconds: observed.birthSeconds, birthNanoseconds: observed.birthNanos,
            changedSeconds: observed.changedSeconds, changedNanoseconds: observed.changedNanos,
            size: observed.size, contentSHA256: Data(SHA256.hash(data: data)))
    }
}

public struct LocalTextSaveAsPlan: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let generation: UUID, destination: URL
    internal let production: ArchiveCreationPlan, contents: TextDocumentValue
    public var description: String { "Local text Save As plan (private snapshot omitted)" }
    public var debugDescription: String { description }
}
public struct LocalTextSaveAsReceipt: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let generation: UUID, recordID: UUID
    public let document: LocalTextDocumentRead
    public let openingSelection: LocalTextOpenSelection
    public var token: LocalTextReadToken { document.token }
    public var description: String { "Local text Save As receipt (private observations omitted)" }
    public var debugDescription: String { description }
}
public struct LocalTextSaveAsPublication: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let generation: UUID, recordID: UUID?, intendedURL: URL
    public let status: FileOperationStatus
    public var description: String { "Local text publication (private destination omitted)" }
    public var debugDescription: String { description }
}
public enum LocalTextSaveAsResult: Sendable {
    case saved(LocalTextSaveAsReceipt)
    case publishedNeedsReload(LocalTextSaveAsPublication)
    case refused(LocalTextSaveAsPublication)
    case uncertain(LocalTextSaveAsPublication)
}

extension RecoverableFileOperations {
    public func observeLocalTextCopyDestination(_ directory: URL, chosenCloudRoots: [URL] = []) async throws -> FileOperationSelection {
        try await observeLocalPublicationDirectory(directory, chosenCloudRoots: chosenCloudRoots).selection
    }

    @_spi(ApplicationOwnership) public func observeSyncedFileCopyDestination(_ directory: URL, name: String,
        chosenCloudRoots: [URL]) async throws -> FileOperationSelection {
        let target = try await observeLocalPublicationDirectory(directory, chosenCloudRoots: chosenCloudRoots)
        return try await checkReceivedFileDestinations(parent: directory, names: [name], observing: target.selection,
            archiveAction: nil, archiveSource: nil, localDownload: target)
    }

    package func observeLocalPublicationDirectory(_ directory: URL, chosenCloudRoots: [URL]) async throws -> LocalFilePublicationDirectory {
        try await worker { cancellation in
            try withoutMaterialization {
                try cancellation.check()
                let target = try LocalFilePublicationDirectory.open(directory, chosenCloudRoots: chosenCloudRoots)
                return LocalFilePublicationDirectory(target, chosenCloudRoots: chosenCloudRoots)
            }
        }
    }

    public func prepareLocalTextSaveAs(contents: TextDocumentValue, generation: UUID,
        destinationDirectory: URL, name: String, observing destination: FileOperationSelection? = nil,
        previewCopy source: LocalTextPreviewCopySource? = nil, chosenCloudRoots: [URL] = []) async throws -> LocalTextSaveAsPlan {
        let received = try await prepareLocalTextPublication(contents, directory: destinationDirectory, name: name,
            observing: destination, previewCopy: source, chosenCloudRoots: chosenCloudRoots, origin: .textSaveAs)
        return LocalTextSaveAsPlan(generation: generation, destination: received.destination,
            production: received.production, contents: contents)
    }

    /// Publish only the reviewed resident text at its exact listed name, using
    /// the same private mode and source reread as a local draft copy.
    @_spi(ApplicationOwnership) public func prepareSyncedTextFileCopy(_ source: LocalTextPreviewCopySource,
        contents: TextDocumentValue, into directory: URL, observing destination: FileOperationSelection,
        chosenCloudRoots: [URL]) async throws -> ReceivedFilePlan {
        guard source.chosenRootURL != nil, source.convertedPropertyList == nil else { throw FileOperationFailure.invalidRequest }
        // This produces an ordinary undoable file, without opening an editor
        // or requiring an existing editor revision catalog on first use.
        return try await prepareLocalTextPublication(contents, directory: directory, name: source.url.lastPathComponent,
            observing: destination, previewCopy: source, chosenCloudRoots: chosenCloudRoots, origin: .syncedTextCopy)
    }

    private func prepareLocalTextPublication(_ contents: TextDocumentValue, directory: URL, name: String,
        observing destination: FileOperationSelection?, previewCopy source: LocalTextPreviewCopySource?,
        chosenCloudRoots: [URL], origin: ReceivedItemOrigin) async throws -> ReceivedFilePlan {
        if let source {
            guard let destination, destination.urls == [directory], destination.identities.count == 1,
                  destination.identities.first?.isDirectory == true,
                  contents.encoded.count <= source.outputLimit else { throw FileOperationFailure.invalidRequest }
            if source.convertedPropertyList != nil {
                guard (name as NSString).pathExtension.lowercased() == "plist" else { throw FileOperationFailure.invalidRequest }
            }
        }
        let excludedRoots = chosenCloudRoots + (source?.chosenRootURL.map { [$0] } ?? [])
        let target = try await worker { cancellation in
            try withoutMaterialization {
                try cancellation.check()
                let target = try LocalFilePublicationDirectory.open(directory, resolve: destination == nil,
                                                                     chosenCloudRoots: excludedRoots)
                if let destination {
                    guard destination.urls == [target.url], destination.identities.count == 1,
                          let expected = destination.identities.first, expected.isDirectory else { throw FileOperationFailure.invalidRequest }
                    guard target.identity.sameObject(as: expected) else { throw FileOperationFailure.destinationChanged }
                }
                if origin == .textSaveAs { try self.textRequireHistory10(cancellation: cancellation) }
                return LocalFilePublicationDirectory(target, chosenCloudRoots: excludedRoots)
            }
        }
        return try await prepareReceivedFile(parent: target.url, name: name, observing: target.selection, origin: origin,
            makeProducer: { _ in BoundedLocalFileProducer(input: .text(contents, previewCopy: source), destination: target) })
    }
    public func performLocalTextSaveAs(_ plan: LocalTextSaveAsPlan,
        progress: (@Sendable (OperationProgress) -> Void)? = nil) async -> LocalTextSaveAsResult {
        let reporter = OperationProgressReporter(callback: progress)
        let result: LocalTextSaveAsResult
        do {
            result = try await worker(progress: reporter) { cancellation in
                try withoutMaterialization {
                    try self.textRequireHistory10(cancellation:cancellation)
                    guard plan.production.consume(by: self.continuationSession) else { throw FileOperationFailure.invalidRequest }
                    defer { plan.production.producer.finished() }
                    try self.validateCopyExecutionSession(locations: [plan.destination], directories: [plan.production.parent])
                    try self.validateArchiveCreation(plan.production, cancellation: cancellation)
                    let execution = self.createArchive(plan.production, cancellation: cancellation)
                    let generic = execution.result
                    let publication = LocalTextSaveAsPublication(generation: plan.generation, recordID: generic.recordID,
                        intendedURL: plan.destination, status: generic.result.items.first?.status ?? .failed(.recoveryUncertain))
                    guard generic.result.disposition == .succeeded, let id = generic.recordID else {
                        if execution.publicationMayHaveOccurred {
                            return .uncertain(LocalTextSaveAsPublication(generation: plan.generation, recordID: generic.recordID,
                                intendedURL: plan.destination, status: .failed(.recoveryUncertain)))
                        }
                        return .refused(publication)
                    }
                    do {
                        guard let receipt = execution.materialization else { throw FileOperationFailure.sourceChanged }
                        let file = try TextPinnedFileV2(plan.destination, cancellation: cancellation.draining(), forEditing: true)
                        try receipt.validate(file, bytes: plan.contents.encoded, cancellation: cancellation.draining())
                        let selection = LocalTextOpenSelection(url: receipt.destination, parent: receipt.parent, file: receipt.after)
                        return .saved(LocalTextSaveAsReceipt(generation: plan.generation, recordID: id,
                            document: LocalTextDocumentRead(contents: plan.contents, token: self.textToken(file)),
                            openingSelection: selection))
                    } catch { return .publishedNeedsReload(publication) }
                }
            }
        } catch {
            result = .refused(LocalTextSaveAsPublication(generation: plan.generation, recordID: nil,
                intendedURL: plan.destination, status: operationStatus(error)))
        }
        let succeeded: Bool
        switch result { case .saved, .publishedNeedsReload: succeeded = true; default: succeeded = false }
        reporter.finish(success: succeeded); return result
    }
}
