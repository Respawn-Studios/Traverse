import Darwin
import ExplorerCore
import Foundation

/// Local operations do not own provider coordination. Call from a worker
/// with dataless materialization disabled, using the same anchored objects
/// that the operation will read or change.
package struct OrdinaryCloudAccess: Sendable {
    let chosenCloudRoots: [URL]
    var refusal: FileOperationFailure

    package init(chosenCloudRoots: [URL], refusal: FileOperationFailure = .cloudOperationUnsupported) {
        self.chosenCloudRoots = chosenCloudRoots
        self.refusal = refusal
    }

    func including(_ roots: [URL]) -> Self {
        .init(chosenCloudRoots: Array(Set(chosenCloudRoots + roots)), refusal: refusal)
    }

    func requirePath(_ url: URL) throws {
        guard !KnownCloudLocation.contains(url, including: chosenCloudRoots) else { throw refusal }
    }

    func requireDirectory(_ directory: DirectoryAnchor) throws {
        try requirePath(directory.url)
        func flags() throws -> UInt32 {
            try directory.validate()
            var facts = stat()
            guard fstat(directory.fd, &facts) == 0, EntrySnapshot(facts).sameObject(as: directory.identity)
            else { throw FileOperationFailure.destinationChanged }
            guard facts.st_flags & UInt32(SF_DATALESS) == 0 else { throw refusal }
            return facts.st_flags
        }
        let before = try flags()
        let ubiquitous = try isUbiquitous(directory.url)
        guard try flags() == before else { throw FileOperationFailure.destinationChanged }
        guard !ubiquitous else { throw refusal }
    }

    package func requireItem(in parent: DirectoryAnchor, name: String, matching identity: EntrySnapshot) throws {
        try requireDirectory(parent)
        let url = parent.url.appendingPathComponent(name, isDirectory: identity.isDirectory)
        try requireEntry(parent: parent.fd, name: name, url: url, matching: identity)
        try parent.validate()
    }

    func requireEntry(parent: Int32, name: String, url: URL, matching identity: EntrySnapshot) throws {
        try requirePath(identity.isDirectory ? url : url.deletingLastPathComponent())
        func flags() throws -> UInt32 {
            var item = stat(), directory = stat()
            guard fstatat(parent, name, &item, AT_SYMLINK_NOFOLLOW) == 0, EntrySnapshot(item) == identity
            else { throw FileOperationFailure.sourceChanged }
            guard fstat(parent, &directory) == 0 else { throw FileOperationFailure.sourceChanged }
            guard (item.st_flags | directory.st_flags) & UInt32(SF_DATALESS) == 0 else { throw refusal }
            return item.st_flags
        }
        let before = try flags()
        // The operation owns the link itself. A target's provider state
        // neither grants nor removes authority over the link.
        guard identity.type != S_IFLNK else { return }
        let ubiquitous = try isUbiquitous(url)
        guard try flags() == before else { throw FileOperationFailure.sourceChanged }
        guard !ubiquitous else { throw refusal }
    }

    func requireTree(in parent: DirectoryAnchor, name: String, matching identity: EntrySnapshot,
                     cancellation: OperationCancellation, budget: TraversalBudget = TraversalBudget()) throws {
        try requireDirectory(parent)
        func check(_ descriptor: Int32, _ name: String, _ url: URL, _ current: EntrySnapshot, _ depth: Int) throws {
            try cancellation.check()
            try budget.consume(current, depth: depth)
            try requireEntry(parent: descriptor, name: name, url: url, matching: current)
            guard current.isDirectory else { return }
            let fd = openat(descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw posixFailure() }
            defer { close(fd) }
            guard try EntrySnapshot(fd: fd) == current else { throw FileOperationFailure.sourceChanged }
            for child in try childNames(in: fd, cancellation: cancellation, limit: budget.remaining) {
                let entry = try EntrySnapshot(parent: fd, name: child)
                guard entry.device == identity.device else { throw FileOperationFailure.unsupported }
                try check(fd, child, url.appendingPathComponent(child, isDirectory: entry.isDirectory), entry, depth + 1)
            }
            guard try EntrySnapshot(fd: fd) == current else { throw FileOperationFailure.sourceChanged }
            try requireEntry(parent: descriptor, name: name, url: url, matching: current)
        }
        try check(parent.fd, name, parent.url.appendingPathComponent(name, isDirectory: identity.isDirectory), identity, 0)
        try parent.validate()
    }

    private func isUbiquitous(_ url: URL) throws -> Bool {
        var fresh = url
        fresh.removeAllCachedResourceValues()
        return try fresh.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem == true
    }
}

struct OrdinaryCloudSource {
    let root: URL
    let access: OrdinaryCloudAccess
    private let rejectsRoot: Bool

    init(root: URL, access: OrdinaryCloudAccess, allowsPrivateStage: Bool = false) {
        self.root = root
        self.access = access
        rejectsRoot = !allowsPrivateStage && ExternalCopyStorage.contains(root)
    }

    func requireEntry(parent: Int32, name: String, relative: String, matching identity: EntrySnapshot) throws {
        let path = relative.hasPrefix("/") ? String(relative.dropFirst()) : relative
        // The publisher can read its own checked stage. A reserved name
        // within any selected tree is still refused before traversing it.
        guard !rejectsRoot, path.isEmpty || !ExternalCopyStorageNames.containsComponent(name) else {
            throw FileOperationFailure.operationHistoryProtected
        }
        let url = path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: identity.isDirectory)
        try access.requireEntry(parent: parent, name: name, url: url, matching: identity)
    }
}
