import Darwin
import ExplorerCore
import Foundation

public struct TextComparisonDocuments: Sendable {
    public let left: TextDocumentValue
    public let right: TextDocumentValue

    public init(left: TextDocumentValue, right: TextDocumentValue) {
        self.left = left
        self.right = right
    }
}

@_spi(ApplicationOwnership)
public struct LocalTextComparisonSelection: Sendable {
    package let url: URL
    package let parent: EntrySnapshot
    package let file: EntrySnapshot
    fileprivate let flags: UInt32
}

/// Both files from the last successful comparison. Refresh may read changed
/// contents in these objects, but a different file or parent needs reselection.
@_spi(ApplicationOwnership)
public struct LocalTextComparisonPairSelection: Sendable {
    fileprivate let left: LocalTextComparisonSelection
    fileprivate let right: LocalTextComparisonSelection
}

public enum TextComparisonReadFailure: Error, Equatable, Sendable {
    case leftUnavailable, rightUnavailable, leftUnsupportedText, rightUnsupportedText, changed
    case selectedFileUnavailable, selectedFileUnsupportedText, selectedFileNeedsLatestVersion

    public var userMessage: String {
        switch self {
        case .leftUnavailable: "The left file could not be read."
        case .rightUnavailable: "The right file could not be read."
        case .leftUnsupportedText: "The left file needs UTF‑8 text, or UTF‑16 or UTF‑32 with a byte order mark."
        case .rightUnsupportedText: "The right file needs UTF‑8 text, or UTF‑16 or UTF‑32 with a byte order mark."
        case .changed: "A file changed during the comparison. Refresh to read the current files."
        case .selectedFileUnavailable: "The selected file is no longer available to compare."
        case .selectedFileUnsupportedText: "The selected file needs UTF‑8 text, or UTF‑16 or UTF‑32 with a byte order mark."
        case .selectedFileNeedsLatestVersion: "Check the file’s availability and get the latest version before comparing it."
        }
    }
}

/// Both comparison types share a small read budget. A plain pair
/// charges both endpoints. A Git blob identity needs only the on-disk side.
package struct FileContentsReviewBudget {
    package enum Admission: Equatable { case accepted(Int), fileTooLarge, exhaustedBytes, exhaustedPairs }
    private var pairs = 0
    private var remainingBytes = 4 << 20

    package init() {}

    package mutating func admit(size: Int64, copies: Int) -> Admission {
        guard pairs < 64 else { return .exhaustedPairs }
        pairs += 1
        guard size >= 0, size <= 1 << 20 else { return .fileTooLarge }
        let bytes = Int(size)
        guard (1...2).contains(copies), bytes * copies <= remainingBytes else { return .exhaustedBytes }
        remainingBytes -= bytes * copies
        return .accepted(bytes)
    }
}

/// Explicit local review only. Unlike an editor Save token, this does not need
/// persistent volume identity or metadata authority for replacement.
package enum LocalTextComparisonRead {
    /// Call within a non-materializing synchronous worker. Exact path and
    /// descriptor identity matter even when the caller only needs a hash.
    package static func fileBytes(at url: URL, within root: DirectoryAnchor? = nil, maximumBytes: Int,
                                  expecting observation: EntrySnapshot? = nil,
                                  matching entry: FileEntry? = nil,
                                  requiresUnquarantinedSource: Bool = false,
                                  checkCancellation: () throws -> Void) throws -> Data {
        try withRegularFile(at: url, within: root, expecting: observation, matching: entry,
            requiresUnquarantinedSource: requiresUnquarantinedSource, checkCancellation: checkCancellation) { fd in
            try boundedRegularFileBytes(fd, maximumBytes: maximumBytes, checkCancellation: checkCancellation)
        }
    }

    /// The descriptor is borrowed for this synchronous read, then the same
    /// observed file and its directory are revalidated before returning.
    package static func withRegularFile<Result>(at url: URL, within root: DirectoryAnchor? = nil,
        expecting observation: EntrySnapshot? = nil, matching entry: FileEntry? = nil,
        requiresUnquarantinedSource: Bool = false, checkCancellation: () throws -> Void,
        read: (Int32) throws -> Result) throws -> Result {
        try checkCancellation()
        let file = try Pin(url, within: root)
        if let observation, file.observation != observation { throw TextComparisonReadFailure.changed }
        if let entry {
            let modified = Date(timeIntervalSince1970: Double(file.observation.modifiedSeconds)
                + Double(file.observation.modifiedNanos) / 1_000_000_000)
            guard entry.url == url, entry.kind == .file, entry.byteCount == file.observation.size,
                  entry.listedIdentity.map({ $0 == file.listedIdentity }) ?? true,
                  entry.modifiedAt.map({ abs($0.timeIntervalSince(modified)) < 0.000_001 }) == true else {
                throw TextComparisonReadFailure.changed
            }
        }
        if requiresUnquarantinedSource { try requireUnquarantinedSource(at: url, descriptor: file.fd) }
        let result = try read(file.fd)
        if requiresUnquarantinedSource { try requireUnquarantinedSource(at: url, descriptor: file.fd) }
        try file.validate()
        try root?.validate()
        try checkCancellation()
        return result
    }

    private static func requireUnquarantinedSource(at url: URL, descriptor: Int32) throws {
        // A new text document receives its own native provenance. Keep
        // sources with any quarantine mark in their existing preview.
        guard fgetxattr(descriptor, CopySecurity.quarantineName, nil, 0, 0, 0) < 0, errno == ENOATTR else {
            throw FileOperationFailure.copyMetadataMismatch
        }
        guard try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties == nil else {
            throw FileOperationFailure.copyMetadataMismatch
        }
    }

    package static func allowsFreshTextCopy(at url: URL, within root: DirectoryAnchor, expecting observation: EntrySnapshot) -> Bool {
        do {
            let file = try Pin(url, within: root)
            guard file.observation == observation else { return false }
            try requireUnquarantinedSource(at: url, descriptor: file.fd)
            try file.validate()
            try root.validate()
            return true
        } catch { return false }
    }

    package static func read(left: URL, right: URL, checkCancellation: () throws -> Void) throws -> TextComparisonDocuments {
        try withoutMaterialization {
            let first = try open(left, failure: .leftUnavailable, checkCancellation: checkCancellation)
            let second = try open(right, failure: .rightUnavailable, checkCancellation: checkCancellation)
            let before = try read(first, failure: .leftUnsupportedText, checkCancellation: checkCancellation)
            let after = try read(second, failure: .rightUnsupportedText, checkCancellation: checkCancellation)
            try checkCancellation()
            try first.validate()
            try second.validate()
            return .init(left: before, right: after)
        }
    }

    package static func observeSelected(_ entry: FileEntry, expecting selection: LocalTextComparisonSelection?,
                                        checkCancellation: () throws -> Void) throws -> LocalTextComparisonSelection {
        try withoutMaterialization {
            try inspectSelected(entry, expecting: selection.map(SelectionExpectation.exact) ?? .listed,
                                checkCancellation: checkCancellation).selection
        }
    }

    package static func readSelected(_ entry: FileEntry, expecting selection: LocalTextComparisonSelection,
                                     checkCancellation: () throws -> Void) throws -> TextDocumentValue {
        try withoutMaterialization {
            let (parent, checked) = try inspectSelected(entry, expecting: .exact(selection), checkCancellation: checkCancellation)
            let pin = try pinSelected(checked, within: parent)
            let text = try read(pin, failure: .selectedFileUnsupportedText, checkCancellation: checkCancellation)
            try pin.validate()
            try parent.validate()
            try checkCancellation()
            return text
        }
    }

    package static func readListedPair(left: FileEntry, right: FileEntry, refreshing selection: LocalTextComparisonPairSelection?,
                                       checkCancellation: () throws -> Void)
        throws -> (documents: TextComparisonDocuments, selection: LocalTextComparisonPairSelection) {
        try withoutMaterialization {
            let (leftParent, leftSelection) = try inspectSelected(left, expecting: selection.map { .sameObject($0.left) } ?? .listed,
                checkCancellation: checkCancellation)
            let (rightParent, rightSelection) = try inspectSelected(right, expecting: selection.map { .sameObject($0.right) } ?? .listed,
                checkCancellation: checkCancellation)
            let first = try pinSelected(leftSelection, within: leftParent)
            let second = try pinSelected(rightSelection, within: rightParent)
            let before = try read(first, failure: .leftUnsupportedText, checkCancellation: checkCancellation)
            let after = try read(second, failure: .rightUnsupportedText, checkCancellation: checkCancellation)
            _ = try inspectSelected(left, expecting: .exact(leftSelection), checkCancellation: checkCancellation)
            _ = try inspectSelected(right, expecting: .exact(rightSelection), checkCancellation: checkCancellation)
            try first.validate()
            try second.validate()
            try checkCancellation()
            return (.init(left: before, right: after), .init(left: leftSelection, right: rightSelection))
        }
    }

    private static func pinSelected(_ selection: LocalTextComparisonSelection, within parent: DirectoryAnchor) throws -> Pin {
        let pin = try Pin(selection.url, within: parent)
        guard pin.observation == selection.file else { throw TextComparisonReadFailure.changed }
        return pin
    }

    private enum SelectionExpectation {
        case listed, exact(LocalTextComparisonSelection), sameObject(LocalTextComparisonSelection)

        func matches(_ entry: FileEntry, in parent: DirectoryAnchor, facts: stat) -> Bool {
            let current = EntrySnapshot(facts)
            guard entry.listedIdentity == ListedEntryIdentity(facts) else { return false }
            switch self {
            case .listed:
                let modified = Date(timeIntervalSince1970: Double(current.modifiedSeconds) + Double(current.modifiedNanos) / 1_000_000_000)
                let created = Date(timeIntervalSince1970: Double(current.birthSeconds) + Double(current.birthNanos) / 1_000_000_000)
                return entry.byteCount == current.size && entry.modifiedAt == modified && (entry.createdAt.map { $0 == created } ?? true)
            case .exact(let selected):
                return sameLocation(selected, entry: entry, parent: parent) && selected.file == current && selected.flags == facts.st_flags
            case .sameObject(let selected):
                return sameLocation(selected, entry: entry, parent: parent) && selected.file.sameObject(as: current)
            }
        }

        private func sameLocation(_ selection: LocalTextComparisonSelection, entry: FileEntry, parent: DirectoryAnchor) -> Bool {
            selection.url.path.utf8.elementsEqual(entry.url.path.utf8) && parent.identity.sameObject(as: selection.parent)
        }
    }

    /// Inspect native availability before any body read and bracket the path-based
    /// resource query with an exact directory and leaf observation.
    private static func inspectSelected(_ entry: FileEntry, expecting selection: SelectionExpectation,
                                        checkCancellation: () throws -> Void) throws
        -> (parent: DirectoryAnchor, selection: LocalTextComparisonSelection) {
        try checkCancellation()
        let url = entry.url
        guard entry.kind == .file, !entry.isDataless, url.isFileURL, url.query == nil, url.fragment == nil,
              url.path.utf8.elementsEqual(url.standardizedFileURL.path.utf8), !AutomaticMetadataPolicy.excludes(url),
              let parent = try? DirectoryAnchor(url.deletingLastPathComponent(), resolve: false), parent.isOnLocalVolume
        else { throw TextComparisonReadFailure.selectedFileUnavailable }
        let name = url.lastPathComponent
        try validateName(name)
        func observe() throws -> stat {
            var value = stat()
            guard fstatat(parent.fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0, value.st_dev == parent.device,
                  value.st_mode & S_IFMT == S_IFREG, value.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0 else {
                throw TextComparisonReadFailure.selectedFileUnavailable
            }
            return value
        }
        try parent.validate()
        let observed = try observe(), current = EntrySnapshot(observed)
        guard selection.matches(entry, in: parent, facts: observed) else { throw TextComparisonReadFailure.changed }
        let keys: Set<URLResourceKey> = [.isAliasFileKey, .isPackageKey, .isRegularFileKey,
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey]
        guard let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: keys),
              values.isAliasFile == false, values.isPackage != true, values.isRegularFile == true else {
            throw TextComparisonReadFailure.selectedFileUnavailable
        }
        guard values.isUbiquitousItem != true || values.ubiquitousItemDownloadingStatus == .current else {
            throw TextComparisonReadFailure.selectedFileNeedsLatestVersion
        }
        try parent.validate()
        let after = try observe()
        guard EntrySnapshot(after) == current, after.st_flags == observed.st_flags else { throw TextComparisonReadFailure.changed }
        try checkCancellation()
        return (parent, .init(url: url, parent: parent.identity, file: current, flags: observed.st_flags))
    }

    package static func read(_ selection: FolderComparisonReport.TextSelection,
                             checkCancellation: () throws -> Void) throws -> TextComparisonDocuments {
        try withoutMaterialization {
            try checkCancellation()
            let first = try selectedEndpoint(selection.leftRoot, path: selection.relativePath, expecting: selection.left)
            let second = try selectedEndpoint(selection.rightRoot, path: selection.relativePath, expecting: selection.right)
            let before = try first.file.map { try read($0, failure: .leftUnsupportedText, checkCancellation: checkCancellation) }
            let after = try second.file.map { try read($0, failure: .rightUnsupportedText, checkCancellation: checkCancellation) }
            try checkCancellation()
            try first.validate()
            try second.validate()
            let empty = try TextDocumentValue.original(Data())
            return .init(left: before ?? empty, right: after ?? empty)
        }
    }

    package static func editorSelection(_ selection: FolderComparisonReport.EditorSelection,
                                        checkCancellation: () throws -> Void) throws -> LocalTextOpenSelection {
        try withoutMaterialization {
            try checkCancellation()
            let endpoint = try selectedEndpoint(selection.root, path: selection.relativePath, expecting: selection.observation)
            try endpoint.validate()
            try checkCancellation()
            return .init(url: selection.url, parent: endpoint.parent.identity, file: selection.observation)
        }
    }

    /// The folder metadata worker already suppresses materialization. Retain
    /// both exact file observations until the raw-byte comparison has settled.
    /// Streams both descriptors in 64 KiB stack buffers with immediate early
    /// exit on the first differing chunk, and short-circuits identical-inode
    /// hardlinks without reading bytes.
    static func contentsMatch(_ selection: FolderComparisonReport.TextSelection, maximumBytes: Int,
                              checkCancellation: () throws -> Void) throws -> Bool {
        try checkCancellation()
        let left = try selectedEndpoint(selection.leftRoot, path: selection.relativePath, expecting: selection.left)
        let right = try selectedEndpoint(selection.rightRoot, path: selection.relativePath, expecting: selection.right)
        guard let first = left.file, let second = right.file else { throw TextComparisonReadFailure.changed }
        let expectedSize = first.observation.size
        guard expectedSize >= 0, expectedSize <= Int64(maximumBytes),
              second.observation.size >= 0, second.observation.size <= Int64(maximumBytes) else {
            throw TextComparisonReadFailure.changed
        }
        guard expectedSize == second.observation.size else {
            try left.validate()
            try right.validate()
            try checkCancellation()
            return false
        }
        if first.observation.sameObject(as: second.observation) || expectedSize == 0 {
            try left.validate()
            try right.validate()
            try checkCancellation()
            return true
        }
        let matched = try streamCompareRegularFiles(first.fd, second.fd, expectedBytes: expectedSize,
                                                    checkCancellation: checkCancellation)
        try left.validate()
        try right.validate()
        try checkCancellation()
        return matched
    }

    private static func streamCompareRegularFiles(_ fdA: Int32, _ fdB: Int32, expectedBytes: Int64,
                                                  checkCancellation: () throws -> Void) throws -> Bool {
        if expectedBytes >= 262_144 {
            _ = fcntl(fdA, F_RDAHEAD, 1)
            _ = fcntl(fdB, F_RDAHEAD, 1)
        }
        let chunkSize = Int(min(expectedBytes, 65_536))
        return try withUnsafeTemporaryAllocation(byteCount: chunkSize, alignment: 16) { bufA in
            try withUnsafeTemporaryAllocation(byteCount: chunkSize, alignment: 16) { bufB in
                guard let ptrA = bufA.baseAddress, let ptrB = bufB.baseAddress else {
                    throw TextComparisonReadFailure.changed
                }
                var remaining = expectedBytes
                while remaining > 0 {
                    try checkCancellation()
                    let want = Int(min(remaining, Int64(chunkSize)))
                    let readA = try readExactChunk(fdA, into: ptrA, count: want, checkCancellation: checkCancellation)
                    let readB = try readExactChunk(fdB, into: ptrB, count: want, checkCancellation: checkCancellation)
                    guard readA == want, readB == want else { throw TextComparisonReadFailure.changed }
                    if memcmp(ptrA, ptrB, want) != 0 {
                        return false
                    }
                    remaining -= Int64(want)
                }
                // Confirm both descriptors reached EOF (file did not grow mid-read).
                var probe: UInt8 = 0
                let extraA = Darwin.read(fdA, &probe, 1)
                let extraB = Darwin.read(fdB, &probe, 1)
                guard extraA == 0, extraB == 0 else { throw TextComparisonReadFailure.changed }
                return true
            }
        }
    }

    private static func readExactChunk(_ fd: Int32, into base: UnsafeMutableRawPointer, count: Int,
                                       checkCancellation: () throws -> Void) throws -> Int {
        var filled = 0
        while filled < count {
            try checkCancellation()
            let received = Darwin.read(fd, base.advanced(by: filled), count - filled)
            if received < 0 {
                if errno == EINTR { continue }
                throw posixFailure()
            }
            if received == 0 { break }
            filled += received
        }
        return filled
    }

    private struct ComparedEndpoint {
        let root: DirectoryAnchor
        let parent: DirectoryAnchor
        let name: String
        let file: Pin?

        func validate() throws {
            do {
                try root.validate()
                if let file { try file.validate(); return }
                try parent.validate()
                var item = stat()
                guard fstatat(parent.fd, name, &item, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else {
                    throw TextComparisonReadFailure.changed
                }
            } catch { throw TextComparisonReadFailure.changed }
        }
    }

    private static func selectedEndpoint(_ fact: FolderComparisonReport.ComparedRoot, path: String,
                                         expecting expected: EntrySnapshot?) throws -> ComparedEndpoint {
        do {
            let root = try DirectoryAnchor(fact.url, resolve: false)
            guard root.isOnLocalVolume, root.identity.sameObject(as: fact.observation) else {
                throw TextComparisonReadFailure.changed
            }
            let url = root.url.appendingPathComponent(path)
            if let expected {
                let file = try Pin(url, within: root)
                guard file.observation == expected else { throw TextComparisonReadFailure.changed }
                return .init(root: root, parent: file.parent, name: file.name, file: file)
            }
            let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            guard root.contains(parent), !AutomaticMetadataPolicy.excludes(parent.url) else { throw TextComparisonReadFailure.changed }
            try validateName(url.lastPathComponent)
            let endpoint = ComparedEndpoint(root: root, parent: parent, name: url.lastPathComponent, file: nil)
            try endpoint.validate()
            return endpoint
        } catch { throw TextComparisonReadFailure.changed }
    }

    private static func open(_ url: URL, failure: TextComparisonReadFailure,
                             checkCancellation: () throws -> Void) throws -> Pin {
        try checkCancellation()
        do { return try Pin(url) }
        catch TextComparisonReadFailure.changed { throw TextComparisonReadFailure.changed }
        catch { throw failure }
    }

    private static func read(_ pin: Pin, failure: TextComparisonReadFailure,
                             checkCancellation: () throws -> Void) throws -> TextDocumentValue {
        do {
            let bytes = try boundedRegularFileBytes(pin.fd, maximumBytes: TextDocumentValue.maximumBytes,
                                                    checkCancellation: checkCancellation)
            return try TextDocumentValue.originalLocal(bytes)
        } catch FileOperationFailure.sourceChanged {
            throw TextComparisonReadFailure.changed
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw failure
        }
    }

    private final class Pin {
        let parent: DirectoryAnchor
        let name: String
        let observation: EntrySnapshot
        let listedIdentity: ListedEntryIdentity
        let fd: Int32

        init(_ url: URL, within root: DirectoryAnchor? = nil) throws {
            guard url.isFileURL, url.path.hasPrefix("/"), url.host == nil || url.host == "" || url.host == "localhost",
                  !AutomaticMetadataPolicy.excludes(url) else { throw FileOperationFailure.unsupported }
            let parentURL = url.deletingLastPathComponent()
            let parent: DirectoryAnchor
            if let root {
                do { parent = try root.openDescendant(parentURL) }
                catch { throw TextComparisonReadFailure.changed }
            } else {
                parent = try DirectoryAnchor(parentURL)
            }
            let name = url.lastPathComponent
            try validateName(name)
            guard !AutomaticMetadataPolicy.excludes(parent.url), parent.isOnLocalVolume,
                  root?.contains(parent) != false else { throw FileOperationFailure.unsupported }
            var item = stat()
            guard fstatat(parent.fd, name, &item, AT_SYMLINK_NOFOLLOW) == 0, item.st_mode & S_IFMT == S_IFREG,
                  item.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0,
                  root == nil || item.st_dev == parent.device else { throw FileOperationFailure.unsupported }
            let fd = openat(parent.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw posixFailure() }
            do {
                let observation = EntrySnapshot(item)
                guard try EntrySnapshot(fd: fd) == observation else { throw TextComparisonReadFailure.changed }
                self.parent = parent
                self.name = name
                self.observation = observation
                self.listedIdentity = .init(item)
                self.fd = fd
            } catch {
                close(fd)
                throw error
            }
        }

        deinit { close(fd) }

        func validate() throws {
            do {
                try parent.validate()
                guard try EntrySnapshot(parent: parent.fd, name: name) == observation,
                      try EntrySnapshot(fd: fd) == observation else { throw TextComparisonReadFailure.changed }
            } catch {
                throw TextComparisonReadFailure.changed
            }
        }

    }
}
