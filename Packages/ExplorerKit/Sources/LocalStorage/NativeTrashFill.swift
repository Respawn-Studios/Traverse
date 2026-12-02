import Darwin
import ExplorerCore
import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public enum NativeTrashMeasure: Sendable { case items, files, bytes }

@_spi(ApplicationOwnership)
public struct NativeTrashFill: Equatable, Sendable {
    public static let maximumItemCount = 100_000
    public let amount: Int64
    public let isComplete: Bool

    internal static func observe(_ url: URL, measure: NativeTrashMeasure, stopAt: Int64,
                                 check: () throws -> Void) throws -> Self {
        guard stopAt > 0 else { throw LocalStorageError.unavailable }
        return try withNativeTrashObservation(at: url, check: check) { root in
            let entryLimit = measure == .bytes ? 8_192 : maximumItemCount
            var scan = Scan(measure: measure, stopAt: stopAt, device: root.device, remaining: entryLimit)
            try scan.visit(root.fd, depth: 0, check: check)
            return Self(amount: scan.amount, isComplete: scan.isComplete)
        }
    }

    private struct Scan {
        let measure: NativeTrashMeasure
        let stopAt: Int64
        let device: dev_t
        var amount: Int64 = 0
        var isComplete = true
        var remaining: Int
        var hardLinks = Set<ino_t>()

        mutating func visit(_ anchor: Int32, depth: Int, check: () throws -> Void) throws {
            try check()
            let fd = openat(anchor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw LocalStorageError.accessDenied }
            guard let directory = fdopendir(fd) else { close(fd); throw LocalStorageError.unavailable }
            defer { closedir(directory) }
            let before = try EntrySnapshot(fd: fd)
            var facts = stat()
            guard fstat(fd, &facts) == 0, facts.st_dev == device, facts.st_uid == geteuid(),
                  facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw LocalStorageError.unavailable }

            while true {
                try check()
                errno = 0
                guard let entry = readdir(directory) else {
                    guard errno == 0 else { throw LocalStorageError.unavailable }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingCString: $0) }
                }
                if name == "." || name == ".." || depth == 0 && name == ".DS_Store" { continue }
                if remaining == 0 || amount >= stopAt { isComplete = false; break }
                remaining -= 1
                if measure == .items { amount += 1 }
                else if let name { try visitEntry(name, parent: fd, depth: depth, check: check) }
                else { isComplete = false }
            }
            guard try EntrySnapshot(fd: fd) == before else { throw LocalStorageError.unavailable }
        }

        private mutating func visitEntry(_ name: String, parent: Int32, depth: Int, check: () throws -> Void) throws {
            var facts = stat()
            guard fstatat(parent, name, &facts, AT_SYMLINK_NOFOLLOW) == 0, facts.st_dev == device,
                  facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { isComplete = false; return }
            switch facts.st_mode & S_IFMT {
            case S_IFREG:
                if measure == .files { amount += 1; return }
                guard facts.st_size >= 0 else { isComplete = false; return }
                if facts.st_nlink <= 1 || hardLinks.insert(facts.st_ino).inserted {
                    let (sum, overflow) = amount.addingReportingOverflow(facts.st_size)
                    amount = overflow ? Int64.max : sum
                }
            case S_IFDIR:
                guard depth < 20 else { isComplete = false; return }
                let child = openat(parent, name, O_SEARCH | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { isComplete = false; return }
                defer { close(child) }
                guard try EntrySnapshot(fd: child).sameObject(as: EntrySnapshot(facts)) else { isComplete = false; return }
                do { try visit(child, depth: depth + 1, check: check) }
                catch is CancellationError { throw CancellationError() }
                catch { isComplete = false }
            default: break // Count regular files without following links.
            }
        }
    }
}

func withNativeTrashObservation<Result>(at url: URL, check: () throws -> Void,
                                        _ observe: (DirectoryAnchor) throws -> Result) throws -> Result {
    try DatalessFilePolicy.withoutMaterialization {
        try check()
        let root = try DirectoryAnchor(url, resolve: false)
        var facts = stat()
        guard root.isOnLocalVolume, fstat(root.fd, &facts) == 0, facts.st_uid == geteuid(),
              facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else { throw LocalStorageError.unavailable }
        let result = try observe(root)
        try root.validate()
        try check()
        return result
    }
}
