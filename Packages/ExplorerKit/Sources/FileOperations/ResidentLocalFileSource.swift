import Darwin
import ExplorerCore
import Foundation

/// Read-only data source for a selected resident file. Call from a
/// synchronous worker with dataless materialization disabled.
package struct ResidentLocalFileSource: Sendable {
    package enum Failure: Error { case unavailable, changed, tooLarge }

    package let url: URL
    package let byteCount: Int
    private let parent: EntrySnapshot
    private let file: EntrySnapshot
    private let excludedCloudRoots: [URL]
    private let maximumBytes: Int

    /// Flat local data used by format-specific writers. The original remains
    /// unchanged. An authored output has its own native provenance.
    static func plainDataProtection(_ fd: Int32) throws -> CopySecurity {
        var info = stat(), filesystem = statfs()
        guard fstat(fd, &info) == 0, fstatfs(fd, &filesystem) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & 0o7111 == 0, info.st_flags == 0,
              filesystem.f_flags & UInt32(MNT_LOCAL) != 0,
              withUnsafeBytes(of: filesystem.f_fstypename, { $0.prefix(while: { $0 != 0 }).elementsEqual("apfs".utf8) }) else {
            throw FileOperationFailure.unsupported
        }
        let marks = try CopySecurity.read(fd, maximumAttributeBytes: 4_096)
        guard marks.provenance?.length != 0 else { throw FileOperationFailure.unsupported }
        do { try marks.requireOnlyProvenanceAttributes(on: fd, allowProvenance: true) }
        catch FileOperationFailure.copyMetadataMismatch { throw FileOperationFailure.unsupported }
        try requireNoExtendedACL(fd, failure: .unsupported)
        return marks
    }

    package static func observe(_ url: URL, maximumBytes: Int, excluding cloudRoots: [URL],
                                matching expected: FileOperationSelection? = nil,
                                listedRow: FileEntry? = nil,
                                matchingParent: EntrySnapshot? = nil,
                                matchingLeaf: EntrySnapshot? = nil,
                                check: () throws -> Void) throws -> Self {
        try check()
        guard !KnownCloudLocation.contains(url, including: cloudRoots) else { throw Failure.unavailable }
        if let listedRow {
            guard !listedRow.isDataless, listedRow.kind == .file, listedRow.listedIdentity != nil,
                  OperationJournal.sameURLRepresentation(listedRow.url, url) else { throw Failure.changed }
        }
        let folder = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
        if let matchingParent, folder.identity != matchingParent { throw Failure.changed }
        let snapshot = try eligibleFile(at: url, in: folder, maximumBytes: maximumBytes, listedRow: listedRow)
        if let matchingLeaf, snapshot != matchingLeaf { throw Failure.changed }
        if let expected, !expected.matchesSnapshot(snapshot, at: url) { throw Failure.changed }
        try check()
        return .init(url: url, byteCount: Int(snapshot.size), parent: folder.identity, file: snapshot,
                     excludedCloudRoots: cloudRoots, maximumBytes: maximumBytes)
    }

    package func read(excluding additionalCloudRoots: [URL] = [],
                      requiresUnquarantinedSource: Bool = true,
                      check: () throws -> Void,
                      validating: (Int32) throws -> Void = { _ in }) throws -> Data {
        try withRegularFile(excluding: additionalCloudRoots,
                            requiresUnquarantinedSource: requiresUnquarantinedSource,
                            check: check) { fd in
            try validating(fd)
            let contents = try boundedRegularFileBytes(fd, maximumBytes: maximumBytes, checkCancellation: check)
            try validating(fd)
            return contents
        }
    }

    package func validate(excluding additionalCloudRoots: [URL] = [],
                          requiresUnquarantinedSource: Bool = true,
                          check: () throws -> Void,
                          validating: (Int32) throws -> Void = { _ in }) throws {
        try withRegularFile(excluding: additionalCloudRoots,
                            requiresUnquarantinedSource: requiresUnquarantinedSource,
                            check: check, read: validating)
    }

    /// Borrow the same checked source descriptor for a bounded synchronous read.
    package func withRegularFile<Value>(excluding additionalCloudRoots: [URL] = [],
                                        requiresUnquarantinedSource: Bool = true, check: () throws -> Void,
                                        read: (Int32) throws -> Value) throws -> Value {
        try withCurrentSource(excluding: additionalCloudRoots, check: check) { folder in
            try LocalTextComparisonRead.withRegularFile(at: url, within: folder, expecting: file,
                requiresUnquarantinedSource: requiresUnquarantinedSource, checkCancellation: check, read: read)
        }
    }

    private func withCurrentSource<Value>(excluding additionalCloudRoots: [URL], check: () throws -> Void,
                                         _ use: (DirectoryAnchor) throws -> Value) throws -> Value {
        try check()
        guard !KnownCloudLocation.contains(url, including: excludedCloudRoots + additionalCloudRoots) else { throw Failure.changed }
        let folder = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
        guard folder.identity.sameObject(as: parent),
              try Self.eligibleFile(at: url, in: folder, maximumBytes: maximumBytes) == file else { throw Failure.changed }
        let result = try use(folder)
        guard try Self.eligibleFile(at: url, in: folder, maximumBytes: maximumBytes) == file else { throw Failure.changed }
        try check()
        return result
    }

    private static func eligibleFile(at url: URL, in parent: DirectoryAnchor, maximumBytes: Int,
                                     listedRow: FileEntry? = nil) throws -> EntrySnapshot {
        guard url.isFileURL, parent.isOnLocalVolume else { throw Failure.unavailable }
        var entry = stat()
        guard fstatat(parent.fd, url.lastPathComponent, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_mode & S_IFMT == S_IFREG, entry.st_dev == parent.device,
              entry.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw Failure.unavailable }
        if let listedRow, !listedRow.matchesListedFile(entry) { throw Failure.changed }
        guard (0...Int64(maximumBytes)).contains(entry.st_size) else { throw Failure.tooLarge }
        let snapshot = EntrySnapshot(entry)
        let resource = try url.resourceValues(forKeys: [.isAliasFileKey, .isUbiquitousItemKey])
        guard resource.isAliasFile != true, resource.isUbiquitousItem != true else { throw Failure.unavailable }
        try parent.validate()
        guard fstatat(parent.fd, url.lastPathComponent, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              EntrySnapshot(entry) == snapshot, entry.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else {
            throw Failure.changed
        }
        return snapshot
    }
}
