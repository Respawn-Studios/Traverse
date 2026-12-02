import Darwin
@_spi(ApplicationOwnership) import ExplorerCore
import FileMemory
import Foundation
@_spi(ApplicationOwnership) import LocalStorage
import Search

/// Selected-reference metadata only, never directory traversal or body reads.
final class PrivateNameEntryReader: @unchecked Sendable {
    private let queue = OperationQueue()
    private let lock = NSLock()
    private var pending = 0
    init() { queue.name = "MacExplorer.PrivateNames.Metadata"; queue.maxConcurrentOperationCount = 2 }
    func read(_ url: URL, scope: SearchScope? = nil, includeExternal: Bool = true, showHidden: Bool = true) async throws -> FileEntry {
        try lock.withLock { guard pending < 64 else { throw RememberedReferenceFailure.capacity }; pending += 1 }
        return try await withCheckedThrowingContinuation { continuation in
            queue.addOperation {
                defer { self.lock.withLock { self.pending -= 1 } }
                continuation.resume(with: Result {
                    let activity = try ApplicationFileActivity.gate.begin(); defer { withExtendedLifetime(activity) {} }
                    return try LocalFileSystem.withoutMaterializingDatalessFiles {
                        try Self.observe(url, scope: scope, includeExternal: includeExternal, showHidden: showHidden)
                    }
                })
            }
        }
    }

    private static func observe(_ url: URL, scope: SearchScope?, includeExternal: Bool, showHidden: Bool) throws -> FileEntry {
        let visiblePath = scope.map { String(url.path.dropFirst($0.root.path.count)) } ?? url.path
        guard url.isFileURL, url.path.hasPrefix("/"), url.path != "/", !url.path.utf8.contains(0),
              url.host == nil || url.host == "" || url.host == "localhost", url.query == nil, url.fragment == nil,
              !AutomaticMetadataPolicy.excludes(url), scope?.permits(url) != false,
              showHidden || !visiblePath.split(separator: "/").contains(where: { $0.hasPrefix(".") })
        else { throw RememberedReferenceFailure.unsupported }
        let name = url.lastPathComponent
        // A saved bookmark can grant the leaf without granting its parent.
        // Pin only that leaf and disable materialization around all probes.
        let options = O_EVTONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY
        let fd = open(url.path, options)
        guard fd >= 0 else { throw RememberedReferenceFailure.unavailable }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0 else { throw RememberedReferenceFailure.unavailable }
        let type = before.st_mode & S_IFMT
        guard before.st_flags & UInt32(SF_DATALESS) == 0, type == S_IFREG || type == S_IFDIR,
              showHidden || before.st_flags & UInt32(UF_HIDDEN) == 0 else { throw RememberedReferenceFailure.unsupported }

        let directory = type == S_IFDIR
        let fresh = URL(fileURLWithPath: url.path, isDirectory: directory)
        let values = try fresh.resourceValues(forKeys: [.isAliasFileKey, .isPackageKey, .isUbiquitousItemKey, .volumeIsLocalKey, .volumeIsInternalKey])
        guard values.volumeIsLocal == true, includeExternal || values.volumeIsInternal == true else {
            throw RememberedReferenceFailure.unsupported
        }
        guard values.isAliasFile != true, values.isUbiquitousItem != true else { throw RememberedReferenceFailure.changed }
        let current = open(url.path, options)
        guard current >= 0 else { throw RememberedReferenceFailure.changed }
        defer { close(current) }
        var after = stat()
        guard fstat(current, &after) == 0, matches(before, after) else { throw RememberedReferenceFailure.changed }
        func date(_ time: timespec) -> Date { Date(timeIntervalSince1970: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9) }
        var entry = FileEntry(url: url, name: name,
            kind: directory ? (values.isPackage == true ? .package : .directory) : .file,
            byteCount: directory ? nil : before.st_size, modifiedAt: date(before.st_mtimespec),
            createdAt: date(before.st_birthtimespec), accessedAt: date(before.st_atimespec))
        entry.recordListedFileIdentity(after)
        return entry
    }

    private static func matches(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_gen == b.st_gen
            && a.st_mode & S_IFMT == b.st_mode & S_IFMT && a.st_flags == b.st_flags
            && a.st_size == b.st_size && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec
            && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
    }
}
