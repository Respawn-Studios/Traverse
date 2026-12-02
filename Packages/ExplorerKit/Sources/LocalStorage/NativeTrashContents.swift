import Darwin
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

/// An immediate metadata listing. No row is a file-operation selection.
@_spi(ApplicationOwnership)
public struct NativeTrashContents: Sendable, CustomReflectable {
    fileprivate struct FinderBinding: Sendable {
        let parent: EntrySnapshot
        let item: EntrySnapshot
        let flags: UInt32
    }

    public struct Item: Sendable, CustomReflectable {
        public let name: String
        public let kind: FileKind
        public let byteCount: Int64?
        public let modifiedAt: Date
        public let addedAt: Date?
        fileprivate var finderBinding: FinderBinding? = nil
        public var canRevealInFinder: Bool { finderBinding != nil }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

        public init(name: String, kind: FileKind, byteCount: Int64?, modifiedAt: Date, addedAt: Date? = nil) {
            self.name = name
            self.kind = kind
            self.byteCount = byteCount
            self.modifiedAt = modifiedAt
            self.addedAt = addedAt
        }
    }

    public let items: [Item]
    public let isComplete: Bool
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public init(items: [Item], isComplete: Bool) {
        self.items = items
        self.isComplete = isComplete
    }

    internal static func observe(_ url: URL, limit: Int = 256, check: () throws -> Void) throws -> Self {
        guard (1...256).contains(limit) else { throw LocalStorageError.unavailable }
        return try withNativeTrashObservation(at: url, check: check) { root in
            let fd = openat(root.fd, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw listingFailure(errno) }
            guard let directory = fdopendir(fd) else { close(fd); throw LocalStorageError.unavailable }
            defer { closedir(directory) }
            let original = try EntrySnapshot(fd: fd)
            var items: [Item] = []
            var complete = true
            var visited = 0
            while true {
                try check()
                errno = 0
                guard let entry = readdir(directory) else {
                    guard errno == 0 else { throw listingFailure(errno) }
                    break
                }
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(validatingCString: $0) }
                }
                if name == "." || name == ".." || name == ".DS_Store" { continue }
                if visited == limit { complete = false; break }
                visited += 1
                var facts = stat()
                guard let name, fstatat(fd, name, &facts, AT_SYMLINK_NOFOLLOW) == 0, facts.st_dev == root.device,
                      facts.st_flags & UInt32(SF_FIRMLINK) == 0 else { complete = false; continue }
                let kind: FileKind = switch facts.st_mode & S_IFMT {
                case S_IFREG: .file
                case S_IFDIR: .directory
                case S_IFLNK: .symbolicLink
                default: .other
                }
                let modified = Date(timeIntervalSince1970: Double(facts.st_mtimespec.tv_sec)
                    + Double(facts.st_mtimespec.tv_nsec) / 1_000_000_000)
                let bytes = kind == .file && facts.st_size >= 0 ? Int64(facts.st_size) : nil
                let added = (kind == .file && facts.st_nlink > 1) || facts.st_flags & UInt32(SF_DATALESS) != 0
                    ? nil : addedDate(parent: fd, name: name, inode: facts.st_ino)
                var item = Item(name: name, kind: kind, byteCount: bytes, modifiedAt: modified, addedAt: added)
                if (kind == .file || kind == .directory), facts.st_flags & UInt32(SF_DATALESS) == 0 {
                    item.finderBinding = .init(parent: root.identity, item: EntrySnapshot(facts), flags: facts.st_flags)
                }
                items.append(item)
            }
            guard try EntrySnapshot(fd: fd) == original else { throw LocalStorageError.unavailable }
            return Self(items: items.sorted {
                let comparison = $0.name.localizedStandardCompare($1.name)
                return comparison == .orderedSame ? $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) : comparison == .orderedAscending
            }, isComplete: complete)
        }
    }

    private static func listingFailure(_ code: Int32) -> LocalStorageError {
        code == EACCES || code == EPERM ? .accessDenied : .unavailable
    }

    internal static func checkedLocation(for item: Item, at url: URL, check: () throws -> Void) throws -> HomeTrashLookupSelection {
        guard let binding = item.finderBinding else { throw LocalStorageError.unavailable }
        return try withNativeTrashObservation(at: url, check: check) { root in
            guard root.identity.sameObject(as: binding.parent) else { throw LocalStorageError.unavailable }
            func matchesNamedItem() throws {
                var facts = stat()
                guard fstatat(root.fd, item.name, &facts, AT_SYMLINK_NOFOLLOW) == 0,
                      EntrySnapshot(facts) == binding.item, facts.st_flags == binding.flags else {
                    throw LocalStorageError.unavailable
                }
            }
            try matchesNamedItem()
            let fd = openat(root.fd, item.name, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw LocalStorageError.unavailable }
            defer { close(fd) }
            let location = root.url.appendingPathComponent(item.name, isDirectory: item.kind == .directory)
            var facts = stat()
            guard fstat(fd, &facts) == 0, EntrySnapshot(facts) == binding.item, facts.st_flags == binding.flags,
                  let actual = entryURL(for: fd, matching: binding.item),
                  actual.path.utf8.elementsEqual(location.path.utf8) else { throw LocalStorageError.unavailable }
            try matchesNamedItem()
            return HomeTrashLookupSelection(url: location, parent: binding.parent, item: binding.item, flags: binding.flags)
        }
    }

    private static func addedDate(parent: Int32, name: String, inode: ino_t) -> Date? {
        let fields = UInt32(ATTR_CMN_FILEID | ATTR_CMN_ADDEDTIME)
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | fields
        // Darwin returns a length, the attribute bitmap, the inode and the
        // timespec. Compare the returned inode to the no-follow listing row.
        var record = Data(count: 48)
        guard record.withUnsafeMutableBytes({ buffer in
            getattrlistat(parent, name, &attributes, buffer.baseAddress!, buffer.count, UInt(FSOPT_NOFOLLOW))
        }) == 0 else { return nil }
        return record.withUnsafeBytes { buffer in
            guard buffer.loadUnaligned(as: UInt32.self) == buffer.count,
                  buffer.loadUnaligned(fromByteOffset: 4, as: UInt32.self) & fields == fields,
                  buffer.loadUnaligned(fromByteOffset: 24, as: UInt64.self) == UInt64(inode) else { return nil }
            let seconds = buffer.loadUnaligned(fromByteOffset: 32, as: Int64.self)
            let nanoseconds = buffer.loadUnaligned(fromByteOffset: 40, as: Int64.self)
            guard seconds > 0, (0..<1_000_000_000).contains(nanoseconds) else { return nil }
            return Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1_000_000_000)
        }
    }
}
