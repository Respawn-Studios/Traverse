import CryptoKit
import Darwin
import ExplorerCore
import Foundation

/// Prepare one new item in an explicitly selected native iCloud folder.
/// Local publication and provider sync are distinct outcomes.
@_spi(ApplicationOwnership)
public struct ICloudTextCopyPlan: Sendable {
    public let destination: URL
    fileprivate let payload: ICloudCopyPayload
    fileprivate let folder: ICloudTextCopyFolder
    fileprivate let engine: UUID
    fileprivate let claim = TextPlanClaimV2()
}

private enum ICloudCopyPayload: Sendable {
    case file(Data, localSource: ICloudLocalCopySource? = nil, cloudRoots: [URL] = [])
    case document(ICloudLocalCopySource, protection: ICloudDocumentData.Source, cloudRoots: [URL])
    case residentDuplicate(ICloudResidentCopySelection)
    case emptyFolder

    var isFolder: Bool {
        if case .emptyFolder = self { return true }
        return false
    }
    var localSource: (ICloudLocalCopySource, [URL])? {
        switch self {
        case .file(_, let source?, let roots), .document(let source, _, let roots): (source, roots)
        default: nil
        }
    }
    var stageName: String { isFolder ? "payload-folder" : "payload" }
}

/// One explicitly chosen local file. The original bytes are represented by a
/// digest until a guarded new-file plan needs them.
@_spi(ApplicationOwnership)
public struct ICloudLocalCopySource: Sendable {
    public enum InputPolicy: Sendable { case standard, previewFiles }
    public static let maximumGroupCount = 4
    public static let maximumDocumentBytes = 64 << 20
    public static let maximumPreviewDocumentBytes = 16 << 20
    public var name: String { source.url.lastPathComponent }
    public var byteCount: Int { source.byteCount }
    fileprivate let source: ResidentLocalFileSource
    fileprivate let digest: Data
    fileprivate let document: ICloudDocumentData.Source?
    fileprivate let engine: UUID

    public func permitsFileExtension(in name: String) -> Bool {
        guard let document else { return true }
        return (name as NSString).pathExtension.lowercased() == document.fileExtension
    }
}

/// Read-only inventory of one flat local folder reviewed for a new iCloud copy.
@_spi(ApplicationOwnership)
public struct ICloudLocalFolderCopySource: Sendable {
    public let url: URL
    public let files: [ICloudLocalCopySource]
    public var name: String { url.lastPathComponent }
    public var byteCount: UInt64 { files.reduce(0) { $0 + UInt64($1.byteCount) } }
    fileprivate let directory: EntrySnapshot
    fileprivate let engine: UUID
    fileprivate let cloudRoots: [URL]

    fileprivate static func open(_ url: URL, excluding cloudRoots: [URL]) throws -> DirectoryAnchor {
        guard url.isFileURL, url.path != "/", url.query == nil, url.fragment == nil,
              !KnownCloudLocation.contains(url, including: cloudRoots) else { throw FileOperationFailure.unsupported }
        let folder = try DirectoryAnchor(url, resolve: false)
        var facts = stat()
        guard folder.isOnLocalVolume, fstat(folder.fd, &facts) == 0, facts.st_mode & S_IFMT == S_IFDIR,
              facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw FileOperationFailure.unsupported }
        let values = try url.resourceValues(forKeys: [.isUbiquitousItemKey, .isPackageKey, .isAliasFileKey])
        guard values.isUbiquitousItem != true, values.isPackage != true, values.isAliasFile != true else {
            throw FileOperationFailure.unsupported
        }
        try folder.validate()
        guard try EntrySnapshot(fd: folder.fd) == folder.identity else { throw FileOperationFailure.sourceChanged }
        return folder
    }

    fileprivate func requireCurrent(in folder: DirectoryAnchor, cancellation: OperationCancellation) throws {
        guard folder.identity == directory, try EntrySnapshot(fd: folder.fd) == directory else {
            throw FileOperationFailure.sourceChanged
        }
        let names = try checkedDirectoryNames(in: folder, limit: ICloudLocalCopySource.maximumGroupCount,
                                              checking: cancellation.check)
        guard names.map({ Data($0.utf8) }) == files.map({ Data($0.name.utf8) }),
              try EntrySnapshot(fd: folder.fd) == directory else { throw FileOperationFailure.sourceChanged }
        try cancellation.check()
    }
}

internal enum ICloudDocumentData {
    struct Source: Sendable {
        let fileExtension: String
        let protection: CopySecurity

        func validate(_ fd: Int32) throws {
            guard try ICloudDocumentData.checkSource(fd) == protection else { throw FileOperationFailure.sourceChanged }
        }
    }

    struct Output: Codable, Equatable, Sendable {
        let provenanceDigest: Data?
        let provenanceLength: Int?

        func validate(_ fd: Int32) throws {
            let protection = try ICloudDocumentData.checkPrivateOutput(fd)
            guard protection.provenance?.digest == provenanceDigest, protection.provenance?.length == provenanceLength else {
                throw FileOperationFailure.copyMetadataMismatch
            }
        }
    }

    private static let visualExtensions: Set<String> = ["pdf", "png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif"]
    private static let uploadExtensions = visualExtensions.union(["docx", "xlsx", "pptx", "odt", "ods", "odp", "zip"])

    static func isVisualDocument(_ url: URL) -> Bool { visualExtensions.contains(url.pathExtension.lowercased()) }

    static func uploadExtension(_ url: URL) -> String? {
        let value = url.pathExtension.lowercased()
        return uploadExtensions.contains(value) ? value : nil
    }

    static func checkSource(_ fd: Int32) throws -> CopySecurity {
        try ResidentLocalFileSource.plainDataProtection(fd)
    }

    static func observe(_ source: ResidentLocalFileSource, fileExtension: String,
                        cancellation: OperationCancellation) throws -> (digest: Data, protection: Source) {
        try source.withRegularFile(check: cancellation.check) { fd in
            let witness = Source(fileExtension: fileExtension, protection: try checkSource(fd))
            let digest = try Self.digest(fd, cancellation: cancellation)
            try witness.validate(fd)
            return (digest, witness)
        }
    }

    /// Read or transfer the observed file using one fixed-size buffer. The
    /// borrower owns the checked path and validates the descriptor's claims.
    static func digest(_ fd: Int32, copyingTo stage: Int32? = nil, reportingStagedBytes: (@Sendable (Int, Int) -> Void)? = nil,
                       cancellation: OperationCancellation) throws -> Data {
        var previous = 0
        return try digest(fd, copyingTo: stage, maximumBytes: ICloudLocalCopySource.maximumDocumentBytes, check: cancellation.check) { offset, size in
            if stage != nil, offset == size || offset >> 20 != previous >> 20 {
                reportingStagedBytes?(offset, size)
            }
            previous = offset
        }
    }

    static func digest(_ fd: Int32, copyingTo stage: Int32?, maximumBytes: Int, check: () throws -> Void,
                       advanced: (Int, Int) throws -> Void) throws -> Data {
        try check()
        let before = try EntrySnapshot(fd: fd)
        guard before.type == S_IFREG, (0...off_t(maximumBytes)).contains(before.size) else {
            throw FileOperationFailure.unsupported
        }
        var hash = SHA256(), offset: off_t = 0
        var buffer = Data(count: 64 << 10)
        while offset < before.size {
            try check()
            let amount = buffer.withUnsafeMutableBytes {
                pread(fd, $0.baseAddress, min($0.count, Int(before.size - offset)), offset)
            }
            if amount < 0 && errno == EINTR { continue }
            guard amount > 0 else { throw FileOperationFailure.sourceChanged }
            let chunk = buffer.prefix(amount)
            if let stage { try writeAllFileBytes(chunk, to: stage, check: check) }
            hash.update(data: chunk)
            offset += off_t(amount)
            try advanced(Int(offset), Int(before.size))
        }
        guard try EntrySnapshot(fd: fd) == before else { throw FileOperationFailure.sourceChanged }
        try check()
        return Data(hash.finalize())
    }

    static func checkPrivateOutput(_ fd: Int32) throws -> CopySecurity {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_nlink == 1, info.st_mode & 0o7777 == 0o600,
              info.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else {
            throw FileOperationFailure.copyMetadataMismatch
        }
        try requireNoExtendedACL(fd, failure: .copyMetadataMismatch)
        let marks = try CopySecurity.read(fd, maximumAttributeBytes: 4_096)
        guard marks.quarantine == nil, marks.provenance?.length != 0 else { throw FileOperationFailure.copyMetadataMismatch }
        return marks
    }

    static func createStage(in receipt: DirectoryAnchor, name: String, source: CopySecurity,
                            cancellation: OperationCancellation, write: (Int32) throws -> Void) throws -> (fd: Int32, output: Output) {
        try receipt.validate()
        try cancellation.check()
        let fd = openat(receipt.fd, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixFailure() }
        do {
            let empty = try EntrySnapshot(fd: fd)
            guard empty.size == 0, try EntrySnapshot(parent: receipt.fd, name: name) == empty else {
                throw FileOperationFailure.destinationChanged
            }
            let marks = try checkPrivateOutput(fd)
            try marks.requireOnlyProvenanceAttributes(on: fd, allowProvenance: true)
            // A new native origin can stand in for the source's origin.
            // The stage never borrows the source's mark.
            guard source.provenance == nil || marks.provenance != nil else {
                throw FileOperationFailure.copyMetadataMismatch
            }
            let output = Output(provenanceDigest: marks.provenance?.digest, provenanceLength: marks.provenance?.length)
            try write(fd)
            guard fsync(fd) == 0 else { throw posixFailure() }
            try output.validate(fd)
            try receipt.validate()
            guard try EntrySnapshot(parent: receipt.fd, name: name) == EntrySnapshot(fd: fd) else {
                throw FileOperationFailure.destinationChanged
            }
            try syncDirectory(receipt)
            return (fd, output)
        } catch {
            close(fd)
            throw error
        }
    }
}

@_spi(ApplicationOwnership)
public enum ICloudTextCopyOutcome: Sendable {
    case createdLocally(ICloudTextCopyPublication, privateReviewPending: Bool)
    case notCreatedNeedsReview(intendedDestination: URL)
    case needsReview(intendedDestination: URL)
}

/// A receipt for one verified local iCloud publication.
/// It carries no permission to read the body, request sync, or modify the copy.
@_spi(ApplicationOwnership)
public struct ICloudTextCopyPublication: Equatable, Sendable {
    public let destination: URL
    public var isFolder: Bool { installed.isDirectory }
    let parent: EntrySnapshot
    let installed: EntrySnapshot
    let contents: ICloudPublishedCopyContents?

    /// Identifies the receipt's object in a fresh listing without reopening it.
    public func matchesListedItem(_ item: FileEntry) -> Bool {
        guard item.kind == (isFolder ? .directory : .file),
              item.url.path.utf8.elementsEqual(destination.path.utf8), let identity = item.listedIdentity else { return false }
        return identity.matches(device: installed.device, inode: installed.inode, birthSeconds: installed.birthSeconds,
            birthNanoseconds: installed.birthNanos)
    }

    package func matches(parent observedParent: EntrySnapshot, file observedFile: stat) -> Bool {
        let file = EntrySnapshot(observedFile)
        return parent.sameObject(as: observedParent) && installed.sameObject(as: file)
            && installed.size == file.size && installed.modifiedSeconds == file.modifiedSeconds
            && installed.modifiedNanos == file.modifiedNanos
    }
}

@_spi(ApplicationOwnership)
public struct ICloudTextCopyReview: Sendable {
    public enum State: Sendable {
        case interruptedPreparation, notCreated, needsVerification, locallyVerified, retired
    }

    public let id: UUID
    public let intendedDestination: URL?
    public let state: State
    public var locallyVerified: Bool { state == .locallyVerified }
    public var canClearPrivateRecord: Bool { state != .needsVerification }
}

@_spi(ApplicationOwnership)
public struct ICloudTextCopyFolder: Sendable {
    typealias NativeAdmission = @Sendable (URL) throws -> Bool

    public let url: URL
    public let rootURL: URL
    fileprivate let identity: EntrySnapshot
    let rootIdentity: EntrySnapshot
    let engine: UUID
    private let publicationParent: PublicationParent?

    private struct PublicationParent: Sendable {
        let url: URL
        let identity: EntrySnapshot
    }

    private init(url: URL, rootURL: URL, identity: EntrySnapshot, rootIdentity: EntrySnapshot,
                 engine: UUID, publicationParent: PublicationParent? = nil) {
        self.url = url; self.rootURL = rootURL; self.identity = identity; self.rootIdentity = rootIdentity
        self.engine = engine; self.publicationParent = publicationParent
    }

    static func nativeAdmission(_ url: URL) throws -> Bool {
        let values = try url.resourceValues(forKeys: [
            .isUbiquitousItemKey, .ubiquitousItemIsExcludedFromSyncKey, .isWritableKey,
        ])
        return values.isUbiquitousItem == true && values.ubiquitousItemIsExcludedFromSync == false
            && values.isWritable == true
    }

    public func isAdjacent(_ candidate: URL) -> Bool {
        guard candidate.isFileURL, candidate.query == nil, candidate.fragment == nil,
              candidate.host == nil || candidate.host == "" || candidate.host == "localhost",
              candidate.path != "/", !candidate.path.utf8.elementsEqual(url.path.utf8) else { return false }
        return candidate.deletingLastPathComponent().path.utf8.elementsEqual(url.path.utf8)
            || (!rootURL.path.utf8.elementsEqual(url.path.utf8)
                && url.deletingLastPathComponent().path.utf8.elementsEqual(candidate.path.utf8))
    }

    public func supportsPaneMove(to other: Self) -> Bool {
        func isDirectlyWithinRoot(_ candidate: URL) -> Bool {
            candidate.path.utf8.elementsEqual(rootURL.path.utf8)
                || candidate.deletingLastPathComponent().path.utf8.elementsEqual(rootURL.path.utf8)
        }
        return engine == other.engine && OperationJournal.sameURLRepresentation(rootURL, other.rootURL)
            && rootIdentity.sameObject(as: other.rootIdentity) && !identity.sameObject(as: other.identity)
            && isDirectlyWithinRoot(url) && isDirectlyWithinRoot(other.url)
    }

    private static func open(_ url: URL, matching expected: EntrySnapshot? = nil, within root: DirectoryAnchor? = nil,
                             admittedBy admission: NativeAdmission) throws -> DirectoryAnchor {
        let folder = if let root { try root.openDescendant(url) } else { try DirectoryAnchor(url, resolve: false) }
        if let expected, !folder.identity.sameObject(as: expected) { throw FileOperationFailure.destinationChanged }
        guard try allowsPublication(folder, at: url, admittedBy: admission) else { throw FileOperationFailure.unsupported }
        return folder
    }

    private static func allowsPublication(_ folder: DirectoryAnchor, at url: URL, admittedBy admission: NativeAdmission) throws -> Bool {
        var facts = stat()
        var filesystem = statfs()
        guard url.query == nil, url.fragment == nil, url.path != "/",
              fstat(folder.fd, &facts) == 0,
              facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0,
              fstatfs(folder.fd, &filesystem) == 0,
              filesystem.f_flags & UInt32(MNT_LOCAL) != 0,
              filesystem.f_flags & UInt32(MNT_RDONLY) == 0,
              withUnsafeBytes(of: filesystem.f_fstypename, { bytes in
                  bytes.prefix(while: { $0 != 0 }).elementsEqual("apfs".utf8)
              }) else { throw FileOperationFailure.unsupported }
        try folder.validate()
        let allowed = try admission(URL(fileURLWithPath: url.path, isDirectory: true))
        try folder.validate()
        return allowed
    }

    fileprivate static func initial(_ url: URL, engine: UUID, admittedBy admission: NativeAdmission) throws -> Self {
        let folder = try open(url, admittedBy: admission)
        return Self(url: folder.url, rootURL: folder.url, identity: folder.identity, rootIdentity: folder.identity, engine: engine)
    }

    func openCurrent(admittedBy admission: NativeAdmission) throws -> DirectoryAnchor {
        let root = try Self.open(rootURL, matching: rootIdentity, admittedBy: admission)
        if url.path.utf8.elementsEqual(rootURL.path.utf8) { return root }
        let enclosing: DirectoryAnchor
        if let publicationParent {
            enclosing = try Self.open(publicationParent.url, matching: publicationParent.identity, within: root, admittedBy: admission)
        } else {
            enclosing = root
        }
        let folder = try Self.open(url, matching: identity, within: enclosing, admittedBy: admission)
        try enclosing.validate()
        try root.validate()
        return folder
    }

    fileprivate func bindPublishedChild(_ receipt: ICloudTextCopyPublication, admittedBy admission: NativeAdmission,
                                        checking check: () throws -> Void) throws -> Self {
        guard receipt.isFolder, receipt.destination.deletingLastPathComponent().path.utf8.elementsEqual(url.path.utf8) else {
            throw FileOperationFailure.invalidRequest
        }
        let parent = try openCurrent(admittedBy: admission)
        guard receipt.parent.sameObject(as: parent.identity) else { throw FileOperationFailure.destinationChanged }
        let child = try Self.open(receipt.destination, matching: receipt.installed, within: parent, admittedBy: admission)
        guard try checkedDirectoryNames(in: child, limit: 1, checking: check).isEmpty else {
            throw FileOperationFailure.destinationChanged
        }
        try parent.validate()
        try validateRoot()
        return Self(url: child.url, rootURL: rootURL, identity: child.identity, rootIdentity: rootIdentity, engine: engine,
                    publicationParent: url.path.utf8.elementsEqual(rootURL.path.utf8) ? nil : .init(url: url, identity: parent.identity))
    }

    fileprivate func neighboring(_ candidate: URL, matching row: FileEntry?, admittedBy admission: NativeAdmission) throws -> Self? {
        guard isAdjacent(candidate) else { throw FileOperationFailure.invalidRequest }
        let root = try Self.open(rootURL, matching: rootIdentity, admittedBy: admission)
        let current = url.path.utf8.elementsEqual(rootURL.path.utf8) ? root
            : try openCurrent(admittedBy: admission)
        let folder = try root.openCloudNeighbor(candidate, from: current, matching: row)
        let allowed = try Self.allowsPublication(folder, at: candidate, admittedBy: admission)
        try current.validate()
        try root.validate()
        try validateRoot()
        let parent = row != nil && !current.identity.sameObject(as: root.identity)
            ? PublicationParent(url: current.url, identity: current.identity) : nil
        return allowed ? Self(url: folder.url, rootURL: rootURL, identity: folder.identity, rootIdentity: rootIdentity,
            engine: engine, publicationParent: parent) : nil
    }

    fileprivate func ancestor(_ candidate: URL, admittedBy admission: NativeAdmission) throws -> Self? {
        guard DirectoryAnchor.isCloudAncestor(candidate, of: url, within: rootURL) else { throw FileOperationFailure.invalidRequest }
        let current = try openCurrent(admittedBy: admission)
        let root = try Self.open(rootURL, matching: rootIdentity, admittedBy: admission)
        let target = try root.openDescendant(candidate, requiringResident: true)
        let allowed = try Self.allowsPublication(target, at: target.url, admittedBy: admission)
        try current.validate()
        try target.validate()
        try root.validate()
        return allowed ? Self(url: target.url, rootURL: rootURL, identity: target.identity, rootIdentity: rootIdentity, engine: engine) : nil
    }

    func validate(_ folder: DirectoryAnchor, admittedBy admission: NativeAdmission) throws {
        guard folder.identity.sameObject(as: identity) else { throw FileOperationFailure.destinationChanged }
        _ = try openCurrent(admittedBy: admission)
        try folder.validate()
    }

    fileprivate func validateRoot() throws {
        guard !url.path.utf8.elementsEqual(rootURL.path.utf8) else { return }
        let root = try DirectoryAnchor(rootURL, resolve: false)
        guard root.identity.sameObject(as: rootIdentity) else { throw FileOperationFailure.destinationChanged }
        if let publicationParent {
            let parent = try root.openDescendant(publicationParent.url, requiringResident: true)
            guard parent.identity.sameObject(as: publicationParent.identity) else { throw FileOperationFailure.destinationChanged }
            try parent.validate()
        }
    }

    fileprivate func containsCopyReviewParent(_ parent: URL, includingSubfolders: Bool) -> Bool {
        if OperationJournal.sameURLRepresentation(parent, url) { return true }
        guard includingSubfolders, parent.isFileURL, parent.baseURL == nil, parent.query == nil, parent.fragment == nil,
              parent.host == nil || parent.host == "" || parent.host == "localhost" else { return false }
        let scope = url.pathComponents.map { Data($0.utf8) }
        let parts = parent.pathComponents
        let relative = parts.dropFirst(scope.count)
        return (1...32).contains(relative.count) && parts.map({ Data($0.utf8) }).starts(with: scope)
            && relative.allSatisfy { (try? validateName($0)) != nil }
    }

    func openCopyReviewParent(_ parent: URL, within scope: DirectoryAnchor, includingSubfolders: Bool,
                              admittedBy admission: NativeAdmission) throws -> DirectoryAnchor {
        guard containsCopyReviewParent(parent, includingSubfolders: includingSubfolders) else {
            throw FileOperationFailure.recoveryUncertain
        }
        if OperationJournal.sameURLRepresentation(parent, url) { return scope }
        let descendant = try scope.openDescendant(parent, requiringResident: true)
        guard parent.path.utf8.elementsEqual(descendant.url.path.utf8),
              try Self.allowsPublication(descendant, at: parent, admittedBy: admission) else {
            throw FileOperationFailure.unsupported
        }
        try scope.validate()
        return descendant
    }
}

extension RecoverableFileOperations {
    @_spi(ApplicationOwnership)
    public func observeICloudTextCopyFolder(_ url: URL, retaining access: (any Sendable)? = nil) async throws -> ICloudTextCopyFolder {
        try await observeICloudTextCopyFolder(url, retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    @_spi(ApplicationOwnership)
    public func revalidateICloudTextCopyFolder(_ folder: ICloudTextCopyFolder, retaining access: (any Sendable)? = nil) async throws {
        try await revalidateICloudTextCopyFolder(folder, retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func revalidateICloudTextCopyFolder(_ folder: ICloudTextCopyFolder, retaining access: (any Sendable)? = nil,
                                                admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            try cancellation.check()
            let directory = try folder.openCurrent(admittedBy: admitting)
            try directory.validate()
            try cancellation.check()
        }
    }

    internal func observeICloudTextCopyFolder(_ url: URL, retaining access: (any Sendable)? = nil,
                                             admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws -> ICloudTextCopyFolder {
        try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            try cancellation.check()
            let folder = try ICloudTextCopyFolder.initial(url, engine: self.continuationSession, admittedBy: admitting)
            try cancellation.check()
            return folder
        }
    }

    @_spi(ApplicationOwnership)
    public func observeNeighboringICloudTextCopyFolder(_ url: URL, from folder: ICloudTextCopyFolder,
                                                        matching child: FileEntry? = nil,
                                                        retaining access: (any Sendable)? = nil) async throws -> ICloudTextCopyFolder? {
        try await observeNeighboringICloudTextCopyFolder(url, from: folder, matching: child, retaining: access,
                                                        admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func observeNeighboringICloudTextCopyFolder(_ url: URL, from folder: ICloudTextCopyFolder,
                                                         matching child: FileEntry? = nil,
                                                         retaining access: (any Sendable)? = nil,
                                                         admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws -> ICloudTextCopyFolder? {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            try cancellation.check()
            let related = try folder.neighboring(url, matching: child, admittedBy: admitting)
            try cancellation.check()
            return related
        }
    }

    @_spi(ApplicationOwnership)
    public func observeAncestorICloudTextCopyFolder(_ url: URL, from folder: ICloudTextCopyFolder,
                                                    retaining access: (any Sendable)? = nil) async throws -> ICloudTextCopyFolder? {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            try cancellation.check()
            let related = try folder.ancestor(url, admittedBy: ICloudTextCopyFolder.nativeAdmission)
            try cancellation.check()
            return related
        }
    }

    @_spi(ApplicationOwnership)
    public func prepareICloudTextCopy(_ contents: TextDocumentValue, in folder: ICloudTextCopyFolder, name: String,
                                     retaining access: (any Sendable)? = nil) async throws -> ICloudTextCopyPlan {
        try await prepareICloudTextCopy(contents, in: folder, name: name, retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func prepareICloudTextCopy(_ contents: TextDocumentValue, in folder: ICloudTextCopyFolder, name: String,
                                       retaining access: (any Sendable)? = nil,
                                       admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws -> ICloudTextCopyPlan {
        guard contents.format.encoding == .utf8 else { throw FileOperationFailure.unsupported }
        return try await prepareICloudItem(in: folder, name: name, retaining: access, admitting: admitting) { _ in .file(contents.encoded) }
    }

    @_spi(ApplicationOwnership)
    public func observeICloudLocalCopySource(_ url: URL, excluding cloudRoots: [URL],
                                             matching expected: FileOperationSelection? = nil,
                                             listedRow: FileEntry? = nil,
                                             asGroupMember: Bool = false,
                                             input: ICloudLocalCopySource.InputPolicy = .standard,
                                             retaining access: (any Sendable)? = nil) async throws -> ICloudLocalCopySource {
        try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            return try self.inspectICloudLocalCopySource(url, excluding: cloudRoots, matching: expected, listedRow: listedRow,
                asGroupMember: asGroupMember, input: input, cancellation: cancellation)
        }
    }

    private func inspectICloudLocalCopySource(_ url: URL, excluding cloudRoots: [URL],
        matching expected: FileOperationSelection? = nil, listedRow: FileEntry? = nil,
        matchingParent: EntrySnapshot? = nil, asGroupMember: Bool, input: ICloudLocalCopySource.InputPolicy = .standard,
        cancellation: OperationCancellation) throws -> ICloudLocalCopySource {
        do {
            let fileExtension = ICloudDocumentData.uploadExtension(url)
            let limit: Int
            switch input {
            case .previewFiles:
                guard fileExtension == nil || ICloudDocumentData.isVisualDocument(url) else {
                    throw FileOperationFailure.unsupported
                }
                limit = fileExtension == nil || asGroupMember ? TextDocumentValue.maximumBytes : ICloudLocalCopySource.maximumPreviewDocumentBytes
            case .standard:
                limit = fileExtension == nil || asGroupMember ? TextDocumentValue.maximumBytes : ICloudLocalCopySource.maximumDocumentBytes
            }
            let source = try ResidentLocalFileSource.observe(url, maximumBytes: limit, excluding: cloudRoots,
                matching: expected, listedRow: listedRow, matchingParent: matchingParent, check: cancellation.check)
            try requireICloudCopySource(source, cancellation: cancellation)
            if let fileExtension {
                let observed = try ICloudDocumentData.observe(source, fileExtension: fileExtension, cancellation: cancellation)
                return .init(source: source, digest: observed.digest, document: observed.protection, engine: continuationSession)
            }
            let bytes = try source.read(check: cancellation.check)
            _ = try TextDocumentValue.original(bytes)
            return .init(source: source, digest: Data(SHA256.hash(data: bytes)), document: nil, engine: continuationSession)
        } catch is TextDocumentFailure { throw FileOperationFailure.unsupported }
        catch ResidentLocalFileSource.Failure.unavailable { throw FileOperationFailure.unsupported }
        catch ResidentLocalFileSource.Failure.tooLarge { throw FileOperationFailure.unsupported }
        catch ResidentLocalFileSource.Failure.changed { throw FileOperationFailure.sourceChanged }
        catch TextComparisonReadFailure.changed { throw FileOperationFailure.sourceChanged }
    }

    @_spi(ApplicationOwnership)
    public func observeICloudLocalFolderCopySource(_ url: URL, excluding cloudRoots: [URL],
        matching selection: FileOperationSelection? = nil, retaining access: (any Sendable)? = nil) async throws -> ICloudLocalFolderCopySource {
        try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            try cancellation.check()
            try validateName(url.lastPathComponent)
            guard !url.lastPathComponent.hasPrefix(".") else { throw FileOperationFailure.invalidRequest }
            let folder = try ICloudLocalFolderCopySource.open(url, excluding: cloudRoots)
            if let selection {
                guard selection.urls.count == 1, selection.matchesSnapshot(folder.identity, at: folder.url) else {
                    throw FileOperationFailure.sourceChanged
                }
            }
            let protection = try HistoryProtection(self.directory, cancellation: cancellation, protecting: self.protectedLocations)
            try protection.requireDirectory(folder)
            let names = try checkedDirectoryNames(in: folder, limit: ICloudLocalCopySource.maximumGroupCount,
                                                  checking: cancellation.check)
            let locale = Locale(identifier: "en_US_POSIX")
            let distinct = Set(names.map { $0.folding(options: .caseInsensitive, locale: locale) })
            guard !names.isEmpty, names.count == distinct.count else { throw FileOperationFailure.unsupported }
            let files = try names.map { name in
                try validateName(name)
                guard !name.hasPrefix(".") else { throw FileOperationFailure.unsupported }
                return try self.inspectICloudLocalCopySource(folder.url.appendingPathComponent(name), excluding: cloudRoots,
                    matchingParent: folder.identity, asGroupMember: true, cancellation: cancellation)
            }
            let selection = ICloudLocalFolderCopySource(url: folder.url, files: files, directory: folder.identity,
                engine: self.continuationSession, cloudRoots: cloudRoots)
            try selection.requireCurrent(in: folder, cancellation: cancellation)
            return selection
        }
    }

    @_spi(ApplicationOwnership)
    public func validateICloudLocalFolderCopySource(_ selection: ICloudLocalFolderCopySource, excluding cloudRoots: [URL],
        checkingContents: Bool, retaining access: (any Sendable)? = nil) async throws {
        guard selection.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            try cancellation.check()
            let roots = selection.cloudRoots + cloudRoots
            let folder = try ICloudLocalFolderCopySource.open(selection.url, excluding: roots)
            try selection.requireCurrent(in: folder, cancellation: cancellation)
            if checkingContents {
                for file in selection.files { _ = try self.iCloudLocalCopyPayload(file, excluding: roots, cancellation: cancellation) }
                try selection.requireCurrent(in: folder, cancellation: cancellation)
            }
        }
    }

    @_spi(ApplicationOwnership)
    public func bindPublishedICloudFolder(_ receipt: ICloudTextCopyPublication, in folder: ICloudTextCopyFolder,
        retaining access: (any Sendable)? = nil) async throws -> ICloudTextCopyFolder {
        try await bindPublishedICloudFolder(receipt, in: folder, retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func bindPublishedICloudFolder(_ receipt: ICloudTextCopyPublication, in folder: ICloudTextCopyFolder,
        retaining access: (any Sendable)? = nil, admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws -> ICloudTextCopyFolder {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            try cancellation.check()
            let child = try folder.bindPublishedChild(receipt, admittedBy: admitting, checking: cancellation.check)
            try cancellation.check()
            return child
        }
    }

    @_spi(ApplicationOwnership)
    public func validateICloudFolderCopyProgress(_ copies: [ICloudTextCopyPublication], in folder: ICloudTextCopyFolder,
        retaining access: (any Sendable)? = nil) async throws {
        try await validateICloudFolderCopyProgress(copies, in: folder, retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func validateICloudFolderCopyProgress(_ copies: [ICloudTextCopyPublication], in folder: ICloudTextCopyFolder,
        retaining access: (any Sendable)? = nil, admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws {
        guard folder.engine == continuationSession, copies.count <= ICloudLocalCopySource.maximumGroupCount else {
            throw FileOperationFailure.invalidRequest
        }
        try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            let target = try folder.openCurrent(admittedBy: admitting)
            let observed = try EntrySnapshot(fd: target.fd)
            let names = try checkedDirectoryNames(in: target, limit: ICloudLocalCopySource.maximumGroupCount,
                                                  checking: cancellation.check)
            let expected = Set(copies.map { Data($0.destination.lastPathComponent.utf8) })
            guard names.count == copies.count, Set(names.map { Data($0.utf8) }) == expected else {
                throw FileOperationFailure.destinationChanged
            }
            for copy in copies {
                try cancellation.check()
                var facts = stat()
                guard !copy.isFolder, copy.destination.deletingLastPathComponent().path.utf8.elementsEqual(target.url.path.utf8),
                      fstatat(target.fd, copy.destination.lastPathComponent, &facts, AT_SYMLINK_NOFOLLOW) == 0,
                      facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0,
                      copy.matches(parent: target.identity, file: facts) else { throw FileOperationFailure.destinationChanged }
            }
            try target.validate()
            try folder.validateRoot()
            guard try EntrySnapshot(fd: target.fd) == observed else { throw FileOperationFailure.destinationChanged }
            try cancellation.check()
        }
    }

    @_spi(ApplicationOwnership)
    public func prepareICloudLocalCopy(_ selection: ICloudLocalCopySource, in folder: ICloudTextCopyFolder,
                                            name: String, excluding cloudRoots: [URL],
                                            retaining access: (any Sendable)? = nil) async throws -> ICloudTextCopyPlan {
        try await prepareICloudLocalCopy(selection, in: folder, name: name, excluding: cloudRoots,
            retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func prepareICloudLocalCopy(_ selection: ICloudLocalCopySource, in folder: ICloudTextCopyFolder,
                                              name: String, excluding cloudRoots: [URL], retaining access: (any Sendable)? = nil,
                                              admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws -> ICloudTextCopyPlan {
        guard selection.engine == continuationSession, selection.permitsFileExtension(in: name) else {
            throw FileOperationFailure.invalidRequest
        }
        return try await prepareICloudItem(in: folder, name: name, retaining: access, admitting: admitting) { cancellation in
            try self.iCloudLocalCopyPayload(selection, excluding: cloudRoots, cancellation: cancellation)
        }
    }

    private func iCloudLocalCopyPayload(_ selection: ICloudLocalCopySource, excluding cloudRoots: [URL],
        cancellation: OperationCancellation) throws -> ICloudCopyPayload {
        if let protection = selection.document {
            try requireICloudDocumentBytes(selection, excluding: cloudRoots, cancellation: cancellation)
            return .document(selection, protection: protection, cloudRoots: cloudRoots)
        }
        let bytes = try readICloudTextSource(selection, excluding: cloudRoots, cancellation: cancellation)
        guard Data(SHA256.hash(data: bytes)) == selection.digest else { throw FileOperationFailure.sourceChanged }
        return .file(bytes, localSource: selection, cloudRoots: cloudRoots)
    }

    /// Every member is checked before the first plan can be performed. The
    /// returned plans still check the same folder and an unused name at use.
    @_spi(ApplicationOwnership)
    public func prepareICloudLocalCopyGroup(_ selections: [ICloudLocalCopySource], in folder: ICloudTextCopyFolder,
                                            excluding cloudRoots: [URL], retaining access: (any Sendable)? = nil)
        async throws -> [ICloudTextCopyPlan] {
        try await prepareICloudLocalCopyGroup(selections, in: folder, excluding: cloudRoots,
            retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func prepareICloudLocalCopyGroup(_ selections: [ICloudLocalCopySource], in folder: ICloudTextCopyFolder,
                                              excluding cloudRoots: [URL], retaining access: (any Sendable)? = nil,
                                              admitting: @escaping ICloudTextCopyFolder.NativeAdmission)
        async throws -> [ICloudTextCopyPlan] {
        guard (2...ICloudLocalCopySource.maximumGroupCount).contains(selections.count) else { throw FileOperationFailure.invalidRequest }
        guard selections.allSatisfy({ $0.byteCount <= TextDocumentValue.maximumBytes }) else { throw FileOperationFailure.unsupported }
        let names = Set(selections.map { $0.name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) })
        guard names.count == selections.count else { throw FileOperationFailure.conflict }
        var plans: [ICloudTextCopyPlan] = []
        for source in selections {
            try Task.checkCancellation()
            plans.append(try await prepareICloudLocalCopy(source, in: folder, name: source.name, excluding: cloudRoots,
                retaining: access, admitting: admitting))
        }
        return plans
    }

    /// Publish this one new sibling only after the user approves a coordinated read.
    /// macOS can fetch the selected file if it was evicted before coordination completes.
    @_spi(ApplicationOwnership)
    public func prepareICloudResidentDuplicate(_ selected: ICloudResidentCopySelection, named name: String,
        retaining access: (any Sendable)? = nil) async throws -> ICloudTextCopyPlan {
        try await prepareICloudResidentDuplicate(selected, named: name, retaining: access, admission: .native)
    }

    internal func prepareICloudResidentDuplicate(_ selected: ICloudResidentCopySelection, named name: String,
        retaining access: (any Sendable)? = nil, admission: ICloudResidentAdmission) async throws -> ICloudTextCopyPlan {
        guard selected.contents == .text, selected.duplicateNameIssue(name) == nil else {
            throw FileOperationFailure.invalidRequest
        }
        return try await prepareICloudItem(in: selected.folder, name: name, retaining: access, admitting: admission.folder) { cancellation in
            _ = try selected.checkedParent(in: admission)
            try cancellation.check()
            return .residentDuplicate(selected)
        }
    }

    @_spi(ApplicationOwnership)
    public func prepareICloudFolder(in folder: ICloudTextCopyFolder, name: String,
                                    retaining access: (any Sendable)? = nil) async throws -> ICloudTextCopyPlan {
        try await prepareICloudFolder(in: folder, name: name, retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func prepareICloudFolder(in folder: ICloudTextCopyFolder, name: String,
                                     retaining access: (any Sendable)? = nil,
                                     admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws -> ICloudTextCopyPlan {
        try await prepareICloudItem(in: folder, name: name, retaining: access, admitting: admitting) { _ in .emptyFolder }
    }

    private func prepareICloudItem(in folder: ICloudTextCopyFolder, name: String, retaining access: (any Sendable)?,
                                   admitting: @escaping ICloudTextCopyFolder.NativeAdmission,
                                   payload makePayload: @escaping @Sendable (OperationCancellation) throws -> ICloudCopyPayload)
        async throws -> ICloudTextCopyPlan {
        try validateName(name)
        guard !name.hasPrefix("."), folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            try cancellation.check()
            let parent = try folder.openCurrent(admittedBy: admitting)
            try requireAbsent(name, in: parent.fd)
            let payload = try makePayload(cancellation)
            try cancellation.check()
            return ICloudTextCopyPlan(destination: parent.url.appendingPathComponent(name, isDirectory: payload.isFolder), payload: payload,
                folder: folder, engine: self.continuationSession)
        }
    }

    private func requireICloudCopySource(_ source: ResidentLocalFileSource, cancellation: OperationCancellation) throws {
        let protection = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
        try protection.requireEntry(source.url)
    }

    private func withICloudCopySource<Value>(_ selection: ICloudLocalCopySource, excluding cloudRoots: [URL],
        cancellation: OperationCancellation, read: (Int32) throws -> Value) throws -> Value {
        let source = selection.source
        try requireICloudCopySource(source, cancellation: cancellation)
        do {
            return try source.withRegularFile(excluding: cloudRoots, check: cancellation.check) { fd in
                try selection.document?.validate(fd)
                let value = try read(fd)
                try selection.document?.validate(fd)
                return value
            }
        }
        catch FileOperationFailure.unsupported { throw FileOperationFailure.sourceChanged }
        catch is ResidentLocalFileSource.Failure { throw FileOperationFailure.sourceChanged }
        catch TextComparisonReadFailure.changed { throw FileOperationFailure.sourceChanged }
    }

    private func readICloudTextSource(_ selection: ICloudLocalCopySource, excluding cloudRoots: [URL],
                                     cancellation: OperationCancellation) throws -> Data {
        try withICloudCopySource(selection, excluding: cloudRoots, cancellation: cancellation) { fd in
            try textReadBytes(fd, cancellation: cancellation)
        }
    }

    @_spi(ApplicationOwnership)
    public func publishICloudTextCopy(_ plan: ICloudTextCopyPlan,
                                     retaining access: (any Sendable)? = nil,
                                     reportingStagedBytes: (@Sendable (Int, Int) -> Void)? = nil) async throws -> ICloudTextCopyOutcome {
        try await publishICloudTextCopy(plan, retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission,
            reportingStagedBytes: reportingStagedBytes)
    }

    internal func publishICloudTextCopy(_ plan: ICloudTextCopyPlan, retaining access: (any Sendable)? = nil,
                                       admitting: @escaping ICloudTextCopyFolder.NativeAdmission,
                                       admittingResidentFile: @escaping @Sendable (URL) throws -> Bool = ICloudResidentFile.nativeCurrent,
                                       reportingStagedBytes: (@Sendable (Int, Int) -> Void)? = nil) async throws -> ICloudTextCopyOutcome {
        let coordination = ICloudFileCoordination()
        return try await withTaskCancellationHandler {
            try await worker(preventingMaterialization: true) { cancellation in
                defer { withExtendedLifetime(access) {} }
                guard plan.engine == self.continuationSession, plan.claim.claim() else {
                    throw FileOperationFailure.invalidRequest
                }
                let admission = ICloudResidentAdmission(folder: admitting, currentFile: admittingResidentFile)
                return try self.performICloudTextCopy(plan, admitting: admission, coordinator: coordination.native,
                    reportingStagedBytes: reportingStagedBytes, cancellation: cancellation)
            }
        } onCancel: {
            coordination.cancel()
        }
    }

    private func performICloudTextCopy(_ plan: ICloudTextCopyPlan, admitting admission: ICloudResidentAdmission,
        coordinator: NSFileCoordinator, reportingStagedBytes: (@Sendable (Int, Int) -> Void)?,
        cancellation: OperationCancellation) throws -> ICloudTextCopyOutcome {
        try cancellation.check()
        let target = try plan.folder.openCurrent(admittedBy: admission.folder)
        let name = plan.destination.lastPathComponent
        try requireAbsent(name, in: target.fd)
        if let (source, roots) = plan.payload.localSource {
            try withICloudCopySource(source, excluding: roots, cancellation: cancellation) { _ in }
        }
        // Staged bytes and the retained intent live in the local app profile.
        // A volume mismatch must refuse before creating any provider item.
        let profile = try DirectoryAnchor(directory.deletingLastPathComponent(), resolve: false)
        try textRequirePrivateDirectory(profile)
        guard profile.isOnLocalVolume, target.device == profile.device, !target.contains(profile), !profile.contains(target),
              !KnownCloudLocation.contains(profile.url),
              try profile.url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem != true else {
            throw FileOperationFailure.unsupported
        }
        try profile.validate()
        guard let volume = try PersistentVolumeBinding.qualified(in: target) else { throw FileOperationFailure.unsupported }
        try cancellation.check()
        let local = try Self.openICloudCopyStorage(in: profile)
        let entries = try GroupedCopyFilesystemEvidence.children(in: local, cancellation: cancellation, limit: Self.cloudCopyStorageLimit)
        let receipts = entries.filter { $0.hasPrefix(".icloud-copy-") }
        var remainingCount = entries.count
        for name in entries where name.hasPrefix(".retired-icloud-copy-") {
            try cancellation.check()
            if (try? Self.copyReceiptDirectory.removeRetired(name, in: local)) != nil { remainingCount -= 1 }
        }
        // Never write the entry that would make the bounded cold inspection
        // fail, even if the old retired directories could not be removed.
        guard receipts.count < 32, remainingCount < Self.cloudCopyStorageLimit else { throw FileOperationFailure.outOfSpace }
        for entry in receipts {
            try cancellation.check()
            guard let (_, receipt, savedIntent) = try Self.readICloudCopyReceipt(entry, in: local),
                  let intent = savedIntent,
                  try Self.copyReviewState(intent, in: receipt) != .notCreated else { continue }
            let sameLocation = intent.destination.path.compare(plan.destination.path, options: .caseInsensitive) == .orderedSame
            let sameFolderAndName = intent.folder.sameObject(as: plan.folder.identity)
                && intent.destination.lastPathComponent.compare(name, options: .caseInsensitive) == .orderedSame
            if sameLocation || sameFolderAndName {
                throw FileOperationFailure.recoveryUncertain
            }
        }
        let receiptID = UUID()
        let receipt = try textCreatePrivateDirectory(parent: local, name: ".icloud-copy-" + receiptID.uuidString, owner: receiptID)
        var submitted = false
        do {
            let result = try writeICloudTextCopy(plan, to: target, from: receipt, id: receiptID, volume: volume,
                admitting: admission, coordinator: coordinator, reportingStagedBytes: reportingStagedBytes,
                cancellation: cancellation, submitted: &submitted)
            if case .createdLocally(let publication, _) = result {
                let retired = (try? retireICloudCopyReceipt(receipt, in: local, owner: receiptID)) != nil
                return .createdLocally(publication, privateReviewPending: !retired)
            }
            return result
        } catch {
            if submitted { return .needsReview(intendedDestination: plan.destination) }
            do {
                try OperationJournal.writeExclusive(Self.copyNotCreatedData, name: Self.copyNotCreatedName, anchor: receipt)
                try retireICloudCopyReceipt(receipt, in: local, owner: receiptID)
            } catch { return .notCreatedNeedsReview(intendedDestination: plan.destination) }
            throw error
        }
    }

    private func writeICloudTextCopy(_ plan: ICloudTextCopyPlan, to target: DirectoryAnchor, from receipt: DirectoryAnchor,
                                    id: UUID, volume: PersistentVolumeBinding, admitting admission: ICloudResidentAdmission,
                                    coordinator: NSFileCoordinator, reportingStagedBytes: (@Sendable (Int, Int) -> Void)?,
                                    cancellation: OperationCancellation,
                                    submitted: inout Bool) throws -> ICloudTextCopyOutcome {
        let payload = plan.payload.stageName
        let name = plan.destination.lastPathComponent
        let payloadFD: Int32, documentOutput: ICloudDocumentData.Output?
        let contents: Data?, byteCount: Int, digest: Data
        let duplicate: (ICloudResidentCopySelection, ICloudResidentCopySnapshot)?
        switch plan.payload {
        case .residentDuplicate(let source):
            let history = try HistoryProtection(directory, cancellation: cancellation, protecting: protectedLocations)
            try history.requireEntry(parent: target, name: source.name, snapshot: source.file.entry.identity)
            try history.requireEntry(parent: target, name: name)
            try plan.folder.validate(target, admittedBy: admission.folder)
            try requireAbsent(name, in: target.fd)
            // The user approved this read. Finish it before coordinating publication.
            let captured = try Self.coordinateResidentCopy(source, admitting: admission, using: coordinator, check: cancellation.check)
            _ = try TextDocumentValue.original(captured.data)
            try plan.folder.validate(target, admittedBy: admission.folder)
            try requireAbsent(name, in: target.fd)
            duplicate = (source, captured)
            contents = nil
            byteCount = captured.data.count
            digest = Data(SHA256.hash(data: captured.data))
            (payloadFD, documentOutput) = try ICloudDocumentData.createStage(in: receipt, name: payload,
                source: captured.protection, cancellation: cancellation) { stage in
                    try writeAllFileBytes(captured.data, to: stage, check: cancellation.check)
                }
        case .document(let source, let protection, let roots):
            duplicate = nil
            contents = nil
            byteCount = source.byteCount
            digest = source.digest
            (payloadFD, documentOutput) = try ICloudDocumentData.createStage(in: receipt, name: payload,
                source: protection.protection, cancellation: cancellation) { stage in
                    try self.requireICloudDocumentBytes(source, excluding: roots, copyingTo: stage,
                        reportingStagedBytes: reportingStagedBytes, cancellation: cancellation)
            }
        case .file(let data, _, _):
            duplicate = nil
            contents = data
            byteCount = data.count
            digest = Data(SHA256.hash(data: data))
            try OperationJournal.writeExclusive(data, name: payload, anchor: receipt)
            payloadFD = openat(receipt.fd, payload, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            documentOutput = nil
        case .emptyFolder:
            duplicate = nil
            contents = nil
            byteCount = 0
            digest = Data(SHA256.hash(data: Data()))
            guard mkdirat(receipt.fd, payload, 0o700) == 0 else { throw posixFailure() }
            payloadFD = openat(receipt.fd, payload, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC | O_DIRECTORY)
            documentOutput = nil
        }
        guard payloadFD >= 0 else { throw posixFailure() }
        defer { close(payloadFD) }
        let staged = try EntrySnapshot(fd: payloadFD)
        func validatePayload(named name: String, in parent: DirectoryAnchor, matching expected: EntrySnapshot,
                             beforePublication: Bool) throws {
            let check = beforePublication ? cancellation : OperationCancellation()
            if plan.payload.isFolder {
                let child = try parent.openDescendant(parent.url.appendingPathComponent(name, isDirectory: true))
                try textRequirePrivateDirectory(child)
                try check.check()
                guard child.identity == expected,
                      try GroupedCopyFilesystemEvidence.children(in: child, cancellation: check, limit: 1).isEmpty else {
                    throw FileOperationFailure.copyContentMismatch
                }
                try syncDirectory(child)
                try child.validate()
                guard try EntrySnapshot(fd: child.fd) == expected else { throw FileOperationFailure.destinationChanged }
            } else if let documentOutput {
                let current = try Self.iCloudDocumentDigest(at: parent.url.appendingPathComponent(name), in: parent,
                    expecting: expected, protection: documentOutput, cancellation: check)
                guard expected.size == byteCount, current == digest else { throw FileOperationFailure.copyContentMismatch }
            } else {
                let input = try LocalTextComparisonRead.fileBytes(at: parent.url.appendingPathComponent(name),
                    within: parent, maximumBytes: TextDocumentValue.maximumBytes, expecting: expected,
                    requiresUnquarantinedSource: beforePublication, checkCancellation: check.check)
                guard input == contents else { throw FileOperationFailure.copyContentMismatch }
            }
        }
        func validateStage() throws {
            try textRequirePrivateDirectory(receipt)
            try validatePayload(named: payload, in: receipt, matching: staged, beforePublication: true)
            guard try EntrySnapshot(fd: payloadFD) == staged else {
                throw FileOperationFailure.sourceChanged
            }
        }
        try validateStage()
        let kind: ICloudTextCopyIntent.Kind? = if plan.payload.isFolder { .folder }
            else if duplicate != nil { .residentText } else { nil }
        let intent = ICloudTextCopyIntent(version: kind == .residentText ? 2 : 1, destination: plan.destination,
            folder: plan.folder.identity, volume: volume, staged: staged, bytes: byteCount, sha256: digest,
            kind: kind, document: documentOutput)
        try OperationJournal.writeExclusive(try JSONEncoder().encode(intent), name: "intent.json", anchor: receipt)
        try cancellation.check()

        var coordinationError: NSError?
        var result: Result<ICloudTextCopyOutcome, Error>?
        let stagedURL = receipt.url.appendingPathComponent(payload, isDirectory: plan.payload.isFolder)
        coordinator.coordinate(writingItemAt: stagedURL, options: .forMoving,
                               writingItemAt: plan.destination, options: [], error: &coordinationError) { source, destination in
            result = Result {
                try withoutMaterialization {
                    guard OperationJournal.sameURLRepresentation(source, stagedURL),
                          OperationJournal.sameURLRepresentation(destination, plan.destination) else {
                        throw FileOperationFailure.destinationChanged
                    }
                    try cancellation.check()
                    try plan.folder.validate(target, admittedBy: admission.folder)
                    try requireAbsent(name, in: target.fd)
                    try cancellation.check()
                    try target.validate()
                    try receipt.validate()
                    try self.hooks.beforeExclusiveRename?(source, destination)
                    try plan.folder.validate(target, admittedBy: admission.folder)
                    if let (selection, roots) = plan.payload.localSource {
                        if selection.document != nil {
                            try self.requireICloudDocumentBytes(selection, excluding: roots, cancellation: cancellation)
                        } else {
                            let current = try self.readICloudTextSource(selection, excluding: roots, cancellation: cancellation)
                            guard current == contents else { throw FileOperationFailure.sourceChanged }
                        }
                    }
                    try validateStage()
                    if let (source, captured) = duplicate {
                        let history = try HistoryProtection(self.directory, cancellation: cancellation, protecting: self.protectedLocations)
                        try history.requireEntry(parent: target, name: source.name, snapshot: source.file.entry.identity)
                        try history.requireEntry(parent: target, name: name)
                        try Self.requireICloudCopyRevision(captured, of: source, in: target, admitting: admission, check: cancellation.check)
                    }
                    try target.validate()
                    try plan.folder.validateRoot()
                    try cancellation.check()
                    do {
                        submitted = true
                        try exclusiveRename(from: receipt.fd, name: payload, to: target.fd, name: name)
                        // This route is unsandboxed, so willMoveTo transfers
                        // no security scope. Pair the notifications only for
                        // an actual move, within the coordinated write.
                        coordinator.item(at: source, willMoveTo: destination)
                        coordinator.item(at: source, didMoveTo: destination)
                    } catch let failure as FileOperationFailure where failure == .conflict {
                        submitted = false
                        throw failure
                    } catch {
                        return .needsReview(intendedDestination: plan.destination)
                    }
                    do {
                        try self.hooks.textEditor.boundary?("afterICloudCopyRename", id)
                        let installed = try EntrySnapshot(parent: target.fd, name: name)
                        guard installed.sameObject(as: staged), try EntrySnapshot(fd: payloadFD) == installed else {
                            throw FileOperationFailure.destinationChanged
                        }
                        try validatePayload(named: name, in: target, matching: installed, beforePublication: false)
                        try syncDirectory(target)
                        try syncDirectory(receipt)
                        try plan.folder.validate(target, admittedBy: admission.folder)
                        guard try EntrySnapshot(parent: target.fd, name: name) == installed else {
                            throw FileOperationFailure.destinationChanged
                        }
                        try OperationJournal.writeExclusive(try JSONEncoder().encode(installed),
                                                            name: "created-locally.json", anchor: receipt)
                        try documentOutput?.validate(payloadFD)
                        try target.validate()
                        guard try EntrySnapshot(parent: target.fd, name: name) == installed else {
                            throw FileOperationFailure.destinationChanged
                        }
                        let contents = plan.payload.isFolder ? nil
                            : ICloudPublishedCopyContents(bytes: byteCount, sha256: digest, document: documentOutput)
                        return .createdLocally(.init(destination: plan.destination, parent: target.identity, installed: installed,
                            contents: contents),
                                               privateReviewPending: false)
                    } catch {
                        return .needsReview(intendedDestination: plan.destination)
                    }
                }
            }
        }
        if let result { return try result.get() }
        if let coordinationError {
            if coordinationError.domain == NSCocoaErrorDomain && coordinationError.code == NSUserCancelledError {
                throw CancellationError()
            }
            throw coordinationError
        }
        throw FileOperationFailure.unavailable
    }

    private static let cloudCopyStorageLimit = 64
    private static let copyNotCreatedName = "not-created.txt"
    private static let copyNotCreatedData = Data("No iCloud file was created\n".utf8)
    private static let copyReceiptDirectory = PrivateReceiptDirectory(activePrefix: ".icloud-copy-",
        retiredPrefix: ".retired-icloud-copy-", payloadNames: ["payload", "intent.json", "created-locally.json", copyNotCreatedName],
        maximumPayloadBytes: TextDocumentValue.maximumBytes, emptyDirectoryNames: ["payload-folder"],
        largerPayload: (name: "payload", maximumBytes: ICloudLocalCopySource.maximumDocumentBytes))

    private func requireICloudDocumentBytes(_ selection: ICloudLocalCopySource, excluding cloudRoots: [URL],
        copyingTo stage: Int32? = nil, reportingStagedBytes: (@Sendable (Int, Int) -> Void)? = nil,
        cancellation: OperationCancellation) throws {
        let current = try withICloudCopySource(selection, excluding: cloudRoots, cancellation: cancellation) { fd in
            try ICloudDocumentData.digest(fd, copyingTo: stage, reportingStagedBytes: reportingStagedBytes, cancellation: cancellation)
        }
        guard current == selection.digest else { throw FileOperationFailure.sourceChanged }
    }

    private static func iCloudDocumentDigest(at url: URL, in parent: DirectoryAnchor, expecting expected: EntrySnapshot,
                                            protection: ICloudDocumentData.Output, cancellation: OperationCancellation) throws -> Data {
        try LocalTextComparisonRead.withRegularFile(at: url, within: parent, expecting: expected,
            requiresUnquarantinedSource: true, checkCancellation: cancellation.check) { fd in
                try protection.validate(fd)
                let digest = try ICloudDocumentData.digest(fd, cancellation: cancellation)
                try protection.validate(fd)
                return digest
            }
    }

    private static func copyReviewState(_ intent: ICloudTextCopyIntent?, in receipt: DirectoryAnchor) throws -> ICloudTextCopyReview.State {
        func optionalRead(_ name: String) throws -> Data? {
            do { return try OperationJournal.read(name: name, anchor: receipt) }
            catch let failure as FileOperationFailure where failure == .notFound { return nil }
        }
        let notCreated = try optionalRead(copyNotCreatedName)
        let local = try optionalRead("created-locally.json")
        if let notCreated {
            guard local == nil, notCreated == copyNotCreatedData else { throw FileOperationFailure.recoveryUncertain }
            return .notCreated
        }
        guard let intent else {
            guard local == nil else { throw FileOperationFailure.recoveryUncertain }
            return .interruptedPreparation
        }
        if let local {
            let proof = try JSONDecoder().decode(EntrySnapshot.self, from: local)
            guard proof.sameObject(as: intent.staged), intent.matchesSize(proof) else {
                throw FileOperationFailure.recoveryUncertain
            }
            return .locallyVerified
        }
        return .needsVerification
    }

    private static func openICloudCopyStorage(in profile: DirectoryAnchor) throws -> DirectoryAnchor {
        let name = "icloud-copies"
        if mkdirat(profile.fd, name, 0o700) != 0, errno != EEXIST { throw posixFailure() }
        let storage = try profile.openDescendant(profile.url.appendingPathComponent(name, isDirectory: true))
        try textRequirePrivateDirectory(storage)
        try profile.validate()
        return storage
    }

    /// Read only the application's private custody. A historical local
    /// confirmation does not attest the current destination or provider sync.
    @_spi(ApplicationOwnership)
    public func pendingICloudTextCopies() async throws -> [ICloudTextCopyReview] {
        try await worker(preventingMaterialization: true) { cancellation in
            let profile: DirectoryAnchor, local: DirectoryAnchor
            do {
                profile = try DirectoryAnchor(self.directory.deletingLastPathComponent(), resolve: false)
                try textRequirePrivateDirectory(profile)
                local = try profile.openDescendant(profile.url.appendingPathComponent("icloud-copies", isDirectory: true))
                try textRequirePrivateDirectory(local)
            } catch let failure as FileOperationFailure where failure == .notFound { return [] }
            let names = try GroupedCopyFilesystemEvidence.children(in: local, cancellation: cancellation, limit: Self.cloudCopyStorageLimit)
            return try names.sorted().compactMap { name in
                try cancellation.check()
                if let id = PrivateReceiptDirectory.identifier(in: name, prefix: ".retired-icloud-copy-") {
                    return .init(id: id, intendedDestination: nil, state: .retired)
                }
                guard let (id, receipt, intent) = try Self.readICloudCopyReceipt(name, in: local) else { return nil }
                return .init(id: id, intendedDestination: intent?.destination, state: try Self.copyReviewState(intent, in: receipt))
            }
        }
    }

    /// A currently chosen native folder can show private records for its
    /// intended path. The record still needs the separate identity and byte
    /// checks when the user explicitly verifies a publication.
    @_spi(ApplicationOwnership)
    public func pendingICloudTextCopies(in folder: ICloudTextCopyFolder, includingSubfolders: Bool = false) async throws -> [ICloudTextCopyReview] {
        guard folder.engine == continuationSession else { throw FileOperationFailure.invalidRequest }
        return try await pendingICloudTextCopies().filter { review in
            guard let parent = review.intendedDestination?.deletingLastPathComponent() else { return false }
            return folder.containsCopyReviewParent(parent, includingSubfolders: includingSubfolders)
        }
    }

    /// Clear only a private record whose state proves that no verification of
    /// the intended provider output remains. Never open the provider location.
    @_spi(ApplicationOwnership)
    public func clearICloudTextCopyRecord(_ review: ICloudTextCopyReview) async throws {
        guard review.canClearPrivateRecord else { throw FileOperationFailure.invalidRequest }
        try await worker(preventingMaterialization: true) { cancellation in
            try cancellation.check()
            let profile = try DirectoryAnchor(self.directory.deletingLastPathComponent(), resolve: false)
            try textRequirePrivateDirectory(profile)
            let local = try profile.openDescendant(profile.url.appendingPathComponent("icloud-copies", isDirectory: true))
            try textRequirePrivateDirectory(local)
            if review.state == .retired {
                try Self.copyReceiptDirectory.removeRetired(".retired-icloud-copy-" + review.id.uuidString, in: local)
                return
            }
            guard let (_, receipt, intent) = try Self.readICloudCopyReceipt(".icloud-copy-" + review.id.uuidString, in: local),
                  try Self.copyReviewState(intent, in: receipt) == review.state,
                  intent.map({ Data($0.destination.absoluteString.utf8) }) ==
                    review.intendedDestination.map({ Data($0.absoluteString.utf8) }) else {
                throw FileOperationFailure.recoveryUncertain
            }
            try self.retireICloudCopyReceipt(receipt, in: local, owner: review.id)
        }
    }

    /// An explicit review reads only the previously recorded output through
    /// the reselected folder. It can retire private custody after local proof.
    @_spi(ApplicationOwnership)
    public func verifyICloudTextCopy(_ id: UUID, in folder: ICloudTextCopyFolder,
                                    retaining access: (any Sendable)? = nil) async throws -> URL {
        try await verifyICloudTextCopy(id, in: folder, retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    /// Verify one selected record from the chosen folder or a checked child.
    @_spi(ApplicationOwnership)
    public func verifyICloudTextCopy(_ review: ICloudTextCopyReview, in folder: ICloudTextCopyFolder,
                                    retaining access: (any Sendable)? = nil) async throws -> URL {
        guard let destination = review.intendedDestination else { throw FileOperationFailure.invalidRequest }
        return try await verifyICloudTextCopy(review.id, in: folder, includingSubfolders: true,
            expectingDestination: destination, retaining: access, admitting: ICloudTextCopyFolder.nativeAdmission)
    }

    internal func verifyICloudTextCopy(_ id: UUID, in folder: ICloudTextCopyFolder, includingSubfolders: Bool = false,
                                      expectingDestination: URL? = nil, retaining access: (any Sendable)? = nil,
                                      admitting: @escaping ICloudTextCopyFolder.NativeAdmission) async throws -> URL {
        try await worker(preventingMaterialization: true) { cancellation in
            defer { withExtendedLifetime(access) {} }
            guard folder.engine == self.continuationSession else { throw FileOperationFailure.invalidRequest }
            let profile = try DirectoryAnchor(self.directory.deletingLastPathComponent(), resolve: false)
            try textRequirePrivateDirectory(profile)
            let local = try profile.openDescendant(profile.url.appendingPathComponent("icloud-copies", isDirectory: true))
            try textRequirePrivateDirectory(local)
            guard let (_, receipt, savedIntent) = try Self.readICloudCopyReceipt(".icloud-copy-" + id.uuidString, in: local),
                  let intent = savedIntent,
                  expectingDestination.map({ OperationJournal.sameURLRepresentation(intent.destination, $0) }) ?? true else {
                throw FileOperationFailure.recoveryUncertain
            }
            try cancellation.check()
            let parentURL = intent.destination.deletingLastPathComponent()
            let scope = try folder.openCurrent(admittedBy: admitting)
            let target = try folder.openCopyReviewParent(parentURL, within: scope, includingSubfolders: includingSubfolders,
                                                        admittedBy: admitting)
            var volumes = PersistentVolumeBindings()
            try volumes.insert(intent.volume)
            let currentVolume = try PersistentVolumeBinding.qualified(in: target)
            guard volumes.matches(intent.folder, target.identity, currentVolume: currentVolume) else {
                throw FileOperationFailure.destinationChanged
            }
            let name = intent.destination.lastPathComponent
            let current = try EntrySnapshot(parent: target.fd, name: name)
            guard intent.matchesSize(current), volumes.matches(intent.staged, current, currentVolume: currentVolume) else {
                throw FileOperationFailure.recoveryUncertain
            }
            if intent.kind == .folder {
                let winner = try target.openDescendant(intent.destination)
                guard winner.identity == current else { throw FileOperationFailure.destinationChanged }
                try winner.validate()
            } else {
                try Self.requirePublishedICloudCopyContents(
                    .init(bytes: intent.bytes, sha256: intent.sha256, document: intent.document),
                    at: intent.destination, in: target, expecting: current, cancellation: cancellation)
            }
            try folder.validate(scope, admittedBy: admitting)
            if target !== scope {
                let currentParent = try folder.openCopyReviewParent(parentURL, within: scope,
                    includingSubfolders: includingSubfolders, admittedBy: admitting)
                guard currentParent.identity.sameObject(as: target.identity) else { throw FileOperationFailure.destinationChanged }
                try target.validate()
            }
            guard try EntrySnapshot(parent: target.fd, name: name) == current else { throw FileOperationFailure.destinationChanged }
            try cancellation.check()
            try self.retireICloudCopyReceipt(receipt, in: local, owner: id)
            return intent.destination
        }
    }

    private static func readICloudCopyReceipt(_ name: String, in local: DirectoryAnchor) throws
        -> (UUID, DirectoryAnchor, ICloudTextCopyIntent?)? {
        guard let owner = PrivateReceiptDirectory.identifier(in: name, prefix: ".icloud-copy-") else { return nil }
        let receipt = try local.openDescendant(local.url.appendingPathComponent(name, isDirectory: true))
        try textRequirePrivateDirectory(receipt)
        guard try OperationJournal.read(name: ".traverse-text-owner", anchor: receipt) == Data(owner.uuidString.utf8) else {
            throw FileOperationFailure.recoveryUncertain
        }
        let data: Data
        do { data = try OperationJournal.read(name: "intent.json", anchor: receipt) }
        catch let failure as FileOperationFailure where failure == .notFound { return (owner, receipt, nil) }
        let intent = try JSONDecoder().decode(ICloudTextCopyIntent.self, from: data)
        let residentText = intent.kind == .residentText
        let maximumBytes = if residentText { ICloudResidentCopySelection.Contents.text.maximumBytes }
            else if intent.document != nil { ICloudLocalCopySource.maximumDocumentBytes } else { TextDocumentValue.maximumBytes }
        guard intent.version == (residentText ? 2 : 1), intent.destination.isFileURL, intent.destination.path.hasPrefix("/"),
              intent.folder.isDirectory, intent.staged.type == (intent.kind == .folder ? S_IFDIR : S_IFREG),
              intent.volume.device == intent.folder.device, intent.staged.device == intent.folder.device,
              intent.sha256.count == 32, intent.matchesSize(intent.staged),
              (0...maximumBytes).contains(intent.bytes) else { throw FileOperationFailure.recoveryUncertain }
        if intent.kind == .folder, intent.bytes != 0 || intent.sha256 != Data(SHA256.hash(data: Data())) {
            throw FileOperationFailure.recoveryUncertain
        }
        if let document = intent.document {
            let expectedExtension = if residentText {
                ICloudResidentCopySelection.Contents.textExtensions.contains(intent.destination.pathExtension.lowercased())
            } else { intent.kind == nil && ICloudDocumentData.uploadExtension(intent.destination) != nil }
            guard expectedExtension,
                  document.provenanceDigest.map({ $0.count == 32 }) ?? true,
                  document.provenanceLength.map({ (1...4_096).contains($0) }) ?? true,
                  (document.provenanceDigest == nil) == (document.provenanceLength == nil),
                  intent.staged.mode & 0o7777 == 0o600 else { throw FileOperationFailure.recoveryUncertain }
        } else if residentText { throw FileOperationFailure.recoveryUncertain }
        try intent.volume.validateRepresentation()
        return (owner, receipt, intent)
    }

    private func retireICloudCopyReceipt(_ receipt: DirectoryAnchor, in local: DirectoryAnchor, owner: UUID) throws {
        try Self.copyReceiptDirectory.retire(receipt, in: local, id: owner, beforeRename: {
            try hooks.textEditor.boundary?("beforeICloudCopyRetirement", owner)
        }, afterRename: {
            try hooks.textEditor.boundary?("afterICloudCopyRetirement", owner)
        })
    }
}

/// One worker owns the synchronous coordinator. Its documented cross-thread
/// cancel is the only call from the awaiting Task. The worker still joins.
package final class ICloudFileCoordination: @unchecked Sendable {
    package let native = NSFileCoordinator(filePresenter: nil)
    package init() {}
    package func cancel() { native.cancel() }
}

/// Only a positively verified file publication supplies this content witness.
internal struct ICloudPublishedCopyContents: Codable, Equatable, Sendable {
    let bytes: Int
    let sha256: Data
    let document: ICloudDocumentData.Output?
}

extension RecoverableFileOperations {
    internal static func requirePublishedICloudCopyContents(_ expected: ICloudPublishedCopyContents, at url: URL,
        in parent: DirectoryAnchor, expecting file: EntrySnapshot, cancellation: OperationCancellation) throws {
        guard file.size == off_t(expected.bytes) else { throw FileOperationFailure.copyContentMismatch }
        let digest: Data
        if let protection = expected.document {
            digest = try iCloudDocumentDigest(at: url, in: parent, expecting: file,
                protection: protection, cancellation: cancellation)
        } else {
            let bytes = try LocalTextComparisonRead.fileBytes(at: url, within: parent,
                maximumBytes: TextDocumentValue.maximumBytes, expecting: file, checkCancellation: cancellation.check)
            digest = Data(SHA256.hash(data: bytes))
        }
        guard digest == expected.sha256 else { throw FileOperationFailure.copyContentMismatch }
    }
}

private struct ICloudTextCopyIntent: Codable {
    enum Kind: String, Codable { case folder, residentText }
    let version: Int
    let destination: URL
    let folder: EntrySnapshot
    let volume: PersistentVolumeBinding
    let staged: EntrySnapshot
    let bytes: Int
    let sha256: Data
    let kind: Kind?
    let document: ICloudDocumentData.Output?

    func matchesSize(_ observed: EntrySnapshot) -> Bool { kind == .folder || observed.size == off_t(bytes) }
}
