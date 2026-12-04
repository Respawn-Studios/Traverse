import Darwin
import FileOperations
import Foundation

package enum RemoteDownloadStorageFailure: Error, Equatable { case unsafe, changed, unavailable, capacity, busy, incomplete, io(Int32) }

package final class DownloadExecutor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "MacExplorer.Download.Storage", qos: .utility), lock = NSLock()
    private var pending = 0
    package init() {}
    package func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock(); guard pending < 4 else { lock.unlock(); continuation.resume(throwing: RemoteDownloadStorageFailure.busy); return }
            pending += 1
            queue.async { [self] in
                let result = Result { try work() }; lock.withLock { pending -= 1 }; continuation.resume(with: result)
            }
            lock.unlock()
        }
    }
    package func drain(_ work: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { continuation in queue.async { work(); continuation.resume() } }
    }
}

package enum DownloadDisk {
    package struct Identity: Equatable {
        package let device: dev_t, inode: ino_t, birthSeconds: Int, birthNanos: Int
        package init(_ s: stat) { device = s.st_dev; inode = s.st_ino; birthSeconds = s.st_birthtimespec.tv_sec; birthNanos = s.st_birthtimespec.tv_nsec }
    }
    package struct Stamp: Equatable {
        package let identity: Identity, modified: Int, modifiedNanos: Int, changed: Int, changedNanos: Int, size: Int64, mode: mode_t, flags: UInt32
    }
    package static func stamp(_ fd: Int32) throws -> Stamp {
        var s = stat(); guard fstat(fd, &s) == 0 else { throw RemoteDownloadStorageFailure.unavailable }
        return .init(identity: Identity(s), modified: s.st_mtimespec.tv_sec, modifiedNanos: s.st_mtimespec.tv_nsec,
                     changed: s.st_ctimespec.tv_sec, changedNanos: s.st_ctimespec.tv_nsec, size: s.st_size, mode: s.st_mode, flags: s.st_flags)
    }
    package static func privateFile(_ s: stat) -> Bool {
        s.st_mode & S_IFMT == S_IFREG && s.st_mode & 0o7777 == 0o600 && s.st_nlink == 1 && s.st_uid == geteuid()
            && s.st_size >= 0 && s.st_blocks >= 0 && s.st_flags & UInt32(SF_DATALESS | SF_RESTRICTED) == 0
    }
    package static func identity(_ fd: Int32) throws -> Identity {
        var s = stat(); guard fstat(fd, &s) == 0 else { throw RemoteDownloadStorageFailure.unavailable }; return Identity(s)
    }
    package static func writeAll(_ fd: Int32, _ bytes: Data, maximumBytes: UInt64? = nil) throws {
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                if let maximumBytes, UInt64(offset) >= maximumBytes { throw RemoteDownloadStorageFailure.io(ENOSPC) }
                let count = Int(min(UInt64(buffer.count - offset), maximumBytes.map { $0 - UInt64(offset) } ?? UInt64.max))
                let found = write(fd, buffer.baseAddress!.advanced(by: offset), count)
                if found < 0, errno == EINTR { continue }
                guard found > 0 else { throw RemoteDownloadStorageFailure.io(found == 0 ? EIO : errno) }; offset += found
            }
        }
    }
    package static func names(_ fd: Int32, maximum: Int) throws -> [String] {
        let copy = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard copy >= 0, let directory = fdopendir(copy) else { if copy >= 0 { close(copy) }; throw RemoteDownloadStorageFailure.unavailable }
        defer { closedir(directory) }; var result: [String] = []; errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) } }
            if name == "." || name == ".." { continue }
            guard result.count < maximum else { throw RemoteDownloadStorageFailure.capacity }; result.append(name)
        }
        guard errno == 0 else { throw RemoteDownloadStorageFailure.unavailable }; return result
    }
}

package extension DownloadDisk {
    static func withVerifiedTreeNode<T>(_ root: Int32, parts: [Data], identities: [Data: Identity], directory: Bool,
        check: @Sendable () throws -> Void, body: (Int32) throws -> T) throws -> T {
        var held = dup(root)
        guard held >= 0 else { throw Self.treeProductionFailure(errno) }; defer { close(held) }
        guard try DownloadDisk.identity(held) == identities[Data()] else { throw FileOperationFailure.destinationChanged }
        for (index, part) in parts.enumerated() {
            try check()
            let options = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | (index < parts.count - 1 || directory ? O_DIRECTORY : 0)
            let next = openat(held, String(decoding: part, as: UTF8.self), options)
            guard next >= 0 else { throw Self.treeProductionFailure(errno) }
            close(held); held = next
            guard try DownloadDisk.identity(held) == identities[DownloadTreeManifest.pathKey(Array(parts.prefix(index + 1)))] else {
                throw FileOperationFailure.destinationChanged
            }
        }
        try check(); return try body(held)
    }

    static func treeProductionFailure(_ code: Int32) -> FileOperationFailure {
        switch code {
        case ENOSPC: .outOfSpace
        case EDQUOT: .quotaExceeded
        case EACCES, EPERM: .accessDenied
        case EEXIST: .conflict
        case ENOENT: .notFound
        default: .ioFailure
        }
    }
}
