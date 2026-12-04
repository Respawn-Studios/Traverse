import Darwin
import ExplorerCore
import FileOperations
import Foundation

/// A complete, bounded selection of a local folder. An unsupported child
/// refuses the entire selection before any Drive create request.
@_spi(ApplicationOwnership)
public struct GoogleDriveLocalFolderUpload: Sendable {
    public static let maximumFiles = 4
    public static let maximumSubfolders = 4
    public static let maximumDepth = 2
    public var name: String { inventory.name }
    public var fileNames: [String] { inventory.fileNames + subfolders.flatMap { child in child.fileNames.map { child.name + "/" + $0 } } }
    public var subfolderNames: [String] {
        subfolders.flatMap { child in [child.name] + child.subfolderNames.map { child.name + "/" + $0 } }
    }
    public var totalBytes: Int { inventory.files.reduce(0) { $0 + $1.bytes } + subfolders.reduce(0) { $0 + $1.totalBytes } }

    private let inventory: ResidentUploadFolder
    var files: [GoogleDriveLocalUpload] { inventory.files.map { .init(source: $0.source) } }
    var subfolders: [Self] { inventory.subfolders.map(Self.init(inventory:)) }
    var depth: Int { subfolders.map { $0.depth + 1 }.max() ?? 0 }

    static func observe(_ url: URL, excluding cloudRoots: [URL], retaining lifetime: (any Sendable)? = nil,
                        allowingSubfolders: Bool = false, matchingLeaf: EntrySnapshot? = nil,
                        checking check: () throws -> Void) throws -> Self {
        try withSourceErrors {
            let inventory = try ResidentUploadFolder.observe(url, excluding: cloudRoots, retaining: lifetime ?? (),
                acceptsName: GoogleDriveCopyHistory.validName, matches: { $0.utf8.elementsEqual($1.utf8) }, allowsEmptyFiles: true,
                maximumFiles: maximumFiles, maximumSubfolders: allowingSubfolders ? maximumSubfolders : 0,
                maximumDepth: allowingSubfolders ? maximumDepth : 0, matchingLeaf: matchingLeaf, checking: check)
            return .init(inventory: inventory)
        }
    }

    func validate(excluding roots: [URL] = [], checking check: () throws -> Void) throws {
        try Self.withSourceErrors { try inventory.validate(excluding: roots, checking: check) }
    }

    private static func withSourceErrors<Value>(_ read: () throws -> Value) throws -> Value {
        do { return try read() }
        catch ResidentUploadFolder.Failure.changed, ResidentLocalFileSource.Failure.changed { throw GoogleDriveFailure.localUploadChanged }
        catch ResidentLocalFileSource.Failure.tooLarge { throw GoogleDriveFailure.responseLimit }
        catch is ResidentUploadFolder.Failure { throw GoogleDriveFailure.localFolderUploadUnavailable }
        catch ResidentLocalFileSource.Failure.unavailable, FileOperationFailure.unsupported {
            throw GoogleDriveFailure.localFolderUploadUnavailable
        }
    }
}

/// A single native Copy drop can supply a regular file or a checked folder.
/// Classify the admitted local object without trusting a URL's directory hint.
@_spi(ApplicationOwnership)
public enum GoogleDriveLocalDrop: Sendable {
    case file(GoogleDriveLocalUpload)
    case folder(GoogleDriveLocalFolderUpload)

    static func observe(_ url: URL, excluding cloudRoots: [URL], allowingLargeFile: Bool,
                        matching expected: FileOperationSelection?, retaining lifetime: (any Sendable)?, allowingSubfolders: Bool,
                        checking check: () throws -> Void) throws -> Self {
        try check()
        let name = url.lastPathComponent
        guard url.isFileURL, url.query == nil, url.fragment == nil, GoogleDriveCopyHistory.validName(name),
              !KnownCloudLocation.contains(url, including: cloudRoots) else { throw GoogleDriveFailure.localUploadUnavailable }
        let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
        var native = stat()
        guard parent.isOnLocalVolume, fstatat(parent.fd, name, &native, AT_SYMLINK_NOFOLLOW) == 0,
              native.st_dev == parent.device, native.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else {
            throw GoogleDriveFailure.localUploadUnavailable
        }
        let snapshot = EntrySnapshot(native)
        if let expected, !expected.matchesSnapshot(snapshot, at: url) { throw GoogleDriveFailure.localUploadChanged }
        let selection: Self
        switch native.st_mode & S_IFMT {
        case S_IFDIR:
            selection = .folder(try GoogleDriveLocalFolderUpload.observe(url, excluding: cloudRoots, retaining: lifetime,
                allowingSubfolders: allowingSubfolders, matchingLeaf: snapshot, checking: check))
        case S_IFREG:
            selection = .file(try GoogleDriveLocalUpload.observe(url, excluding: cloudRoots, allowingLargeFile: allowingLargeFile,
                matchingParent: parent.identity, matchingLeaf: snapshot, check: check))
        default:
            throw GoogleDriveFailure.localUploadUnavailable
        }
        try parent.validate()
        guard try EntrySnapshot(parent: parent.fd, name: name) == snapshot else { throw GoogleDriveFailure.localUploadChanged }
        try check()
        return selection
    }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveFolderUploadOutcome: Sendable {
    public enum Interruption: Equatable, Sendable { case stopped, sourceOrFolderChanged, checkChildActivity }
    public let folder: GoogleDriveCopyOutcome
    public let filesVerified: Int
    public let totalFiles: Int
    public let interruption: Interruption?
    public let subfoldersVerified: Int
    public let totalSubfolders: Int

    init(folder: GoogleDriveCopyOutcome, filesVerified: Int, totalFiles: Int, interruption: Interruption?,
         subfoldersVerified: Int = 0, totalSubfolders: Int = 0) {
        self.folder = folder
        self.filesVerified = filesVerified
        self.totalFiles = totalFiles
        self.interruption = interruption
        self.subfoldersVerified = subfoldersVerified
        self.totalSubfolders = totalSubfolders
    }
}
