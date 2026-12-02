import Darwin
import ExplorerCore
import Foundation

/// A listed media file admitted by the chosen sync folder. This grants only
/// a bounded, no-materialization read of the selected local object.
package struct SyncedMediaCopySource: Sendable {
    private static let extensions: Set<String> = ["png", "jpg", "jpeg", "pdf"]
    private static let maximumBytes = 16 << 20
    private static let metadataKeys: Set<URLResourceKey> = [.isAliasFileKey, .isRegularFileKey, .isReadableKey, .isPackageKey,
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]

    let url: URL
    let rootURL: URL
    private let rootIdentity: EntrySnapshot
    private let parentIdentity: EntrySnapshot
    private let file: EntrySnapshot
    private let flags: UInt32
    private let inICloudDrive: Bool
    var byteCount: UInt64 { UInt64(file.size) }

    package static func supports(_ entry: FileEntry) -> Bool {
        entry.kind == .file && entry.listedIdentity != nil && !entry.isDataless
            && entry.byteCount.map { (1...Int64(maximumBytes)).contains($0) } == true
            && extensions.contains(entry.url.pathExtension.lowercased()) && !AutomaticMetadataPolicy.excludes(entry.url)
    }

    package init(_ entry: FileEntry, parent: DirectoryAnchor, root: (URL, EntrySnapshot), file: stat,
                 inICloudDrive: Bool) throws {
        guard Self.supports(entry), entry.matchesListedFile(file), file.st_dev == parent.device,
              file.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw FileOperationFailure.sourceChanged }
        url = entry.url
        rootURL = root.0
        rootIdentity = root.1
        parentIdentity = parent.identity
        self.file = EntrySnapshot(file)
        flags = file.st_flags
        self.inICloudDrive = inICloudDrive
    }

    package static func allowsReportedAvailability(ubiquitous: Bool?, status: URLUbiquitousItemDownloadingStatus?,
                                                   inICloudDrive: Bool) -> Bool {
        if ubiquitous == true { return inICloudDrive && status == .current }
        return status == nil
    }

    func validate(check: () throws -> Void) throws {
        try withAvailableFile(check: check) { _ in }
    }

    func read(check: () throws -> Void) throws -> Data {
        try withAvailableFile(check: check) { descriptor in
            try boundedRegularFileBytes(descriptor, maximumBytes: Self.maximumBytes, checkCancellation: check)
        }
    }

    private func withAvailableFile<Value>(check: () throws -> Void, read: (Int32) throws -> Value) throws -> Value {
        try withoutMaterialization {
            try check()
            let root = try DirectoryAnchor(rootURL, resolve: false)
            var filesystem = statfs(), facts = stat()
            guard root.identity.sameObject(as: rootIdentity), root.isOnLocalVolume,
                  fstatfs(root.fd, &filesystem) == 0,
                  withUnsafeBytes(of: &filesystem.f_fstypename, { $0.prefix { $0 != 0 }.elementsEqual("apfs".utf8) }),
                  fstat(root.fd, &facts) == 0, facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else {
                throw FileOperationFailure.sourceChanged
            }
            let parent = try root.openDescendant(url.deletingLastPathComponent(), requiringResident: true)
            guard parent.identity.sameObject(as: parentIdentity) else { throw FileOperationFailure.sourceChanged }
            func requireNamedFile() throws {
                try parent.validate()
                var facts = stat()
                guard fstatat(parent.fd, url.lastPathComponent, &facts, AT_SYMLINK_NOFOLLOW) == 0,
                      EntrySnapshot(facts) == file, facts.st_flags == flags, facts.st_uid == geteuid(), facts.st_nlink == 1,
                      facts.st_mode & 0o7111 == 0 else { throw FileOperationFailure.sourceChanged }
            }
            func requireAvailableMetadata() throws -> URLResourceValues {
                try requireNamedFile()
                let metadata = try URL(fileURLWithPath: url.path).resourceValues(forKeys: Self.metadataKeys)
                try requireNamedFile()
                guard metadata.isAliasFile == false, metadata.isRegularFile == true, metadata.isReadable == true,
                      metadata.isPackage != true, Self.allowsReportedAvailability(ubiquitous: metadata.isUbiquitousItem,
                          status: metadata.ubiquitousItemDownloadingStatus, inICloudDrive: inICloudDrive)
                else { throw FileOperationFailure.sourceChanged }
                return metadata
            }
            let before = try requireAvailableMetadata()
            let value = try LocalTextComparisonRead.withRegularFile(at: url, within: parent, expecting: file,
                requiresUnquarantinedSource: true, checkCancellation: check) { descriptor in
                guard fgetxattr(descriptor, "com.apple.ResourceFork", nil, 0, 0, 0) == -1, errno == ENOATTR else {
                    throw FileOperationFailure.copyMetadataMismatch
                }
                return try read(descriptor)
            }
            let after = try requireAvailableMetadata()
            guard before.isUbiquitousItem == after.isUbiquitousItem,
                  before.ubiquitousItemDownloadingStatus == after.ubiquitousItemDownloadingStatus
            else { throw FileOperationFailure.sourceChanged }
            try root.validate()
            try check()
            return value
        }
    }
}

extension RecoverableFileOperations {
    package func prepareSyncedMediaCopy(_ source: SyncedMediaCopySource, into directory: URL, observing destination: FileOperationSelection,
                                       chosenCloudRoots: [URL]) async throws -> ReceivedFilePlan {
        guard prefersPrivateTransferStorage, destination.urls == [directory], destination.identities.count == 1,
              let expected = destination.identities.first, expected.isDirectory else { throw FileOperationFailure.invalidRequest }
        let target = try await observeLocalPublicationDirectory(directory, chosenCloudRoots: chosenCloudRoots + [source.rootURL])
        guard target.identity.sameObject(as: expected) else { throw FileOperationFailure.destinationChanged }
        return try await prepareReceivedFile(parent: directory, name: source.url.lastPathComponent, observing: target.selection,
            origin: .syncedMediaCopy, makeProducer: { _ in BoundedLocalFileProducer(input: .syncedMedia(source), destination: target) })
    }
}
