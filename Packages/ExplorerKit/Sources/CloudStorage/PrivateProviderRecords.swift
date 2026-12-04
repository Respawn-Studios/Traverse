import Darwin
import ExplorerCore
import FileOperations
import Foundation

enum PrivateProviderRecordFailure: Error { case unavailable }

/// Keeps one private receipt reserved across an asynchronous provider
/// request. The caller holds the namespace lock while opening or retiring it.
final class ProviderRecordReservation<Intent: Sendable & Equatable>: Sendable {
    let intent: Intent
    let identity: EntrySnapshot
    private let descriptor: Int32

    private init(intent: Intent, identity: EntrySnapshot, descriptor: Int32) {
        self.intent = intent
        self.identity = identity
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    static func open(_ name: String, in directory: DirectoryAnchor, read: () throws -> Intent) throws -> ProviderRecordReservation? {
        let before = try EntrySnapshot(parent: directory.fd, name: name)
        let fd = openat(directory.fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw PrivateProviderRecordFailure.unavailable }
        var retained = false
        defer { if !retained { close(fd) } }
        var facts = stat()
        guard fstat(fd, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG, facts.st_uid == geteuid(),
              facts.st_mode & 0o7777 == 0o600, facts.st_nlink == 1,
              EntrySnapshot(facts) == before else { throw PrivateProviderRecordFailure.unavailable }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK { return nil }
            throw PrivateProviderRecordFailure.unavailable
        }
        let intent = try read()
        guard try EntrySnapshot(fd: fd) == before, try EntrySnapshot(parent: directory.fd, name: name) == before else {
            throw PrivateProviderRecordFailure.unavailable
        }
        retained = true
        return .init(intent: intent, identity: before, descriptor: fd)
    }

    func revalidate(_ name: String, in directory: DirectoryAnchor, read: () throws -> Intent) throws {
        guard try EntrySnapshot(parent: directory.fd, name: name) == identity, try read() == intent else {
            throw PrivateProviderRecordFailure.unavailable
        }
        try directory.validate()
        guard try EntrySnapshot(parent: directory.fd, name: name) == identity,
              try EntrySnapshot(fd: descriptor) == identity else { throw PrivateProviderRecordFailure.unavailable }
    }

    func retire(_ name: String, in directory: DirectoryAnchor, read: () throws -> Intent) throws {
        try revalidate(name, in: directory, read: read)
        try Task.checkCancellation()
        guard unlinkat(directory.fd, name, 0) == 0, fsync(directory.fd) == 0 else {
            throw PrivateProviderRecordFailure.unavailable
        }
        try directory.validate()
    }
}

/// The app-owned directory and its locks are shared by provider journals.
/// Each action defines its own receipt, account binding and conflict policy.
struct PrivateProviderRecords: Sendable {
    struct Namespace: Sendable {
        let leaf: String
        let marker: String
        let markerBytes: Data

        func isInfrastructure(_ name: String) -> Bool {
            name == marker || name == PrivateProviderRecords.mutex || name.hasPrefix(".pending-")
        }
    }

    static let mutex = ".record-lock"
    private static let worker = RecordWorker()
    let stateDirectory: URL
    let namespace: Namespace

    private actor RecordWorker {
        func perform<Output: Sendable>(_ work: @Sendable () throws -> Output) throws -> Output {
            try Task.checkCancellation()
            return try work()
        }
    }

    func locked<Output: Sendable>(create: Bool, allowingMissingState: Bool = false,
        work: @escaping @Sendable (DirectoryAnchor?) throws -> Output) async throws -> Output {
        // Serialize local scans and writes before taking the cross-process
        // lock. This scope contains private disk work and no provider awaits.
        try await Self.worker.perform {
            try DatalessFilePolicy.withoutMaterialization {
                try withDirectory(create: create, allowingMissingState: allowingMissingState, work: work)
            }
        }
    }

    private func withDirectory<Output>(create: Bool, allowingMissingState: Bool,
        work: (DirectoryAnchor?) throws -> Output) throws -> Output {
        let base: DirectoryAnchor
        do { base = try DirectoryAnchor(stateDirectory, resolve: false) }
        catch FileOperationFailure.notFound where !create && allowingMissingState { return try work(nil) }
        try textRequirePrivateDirectory(base)
        guard base.isOnLocalVolume, !KnownCloudLocation.contains(base.url),
              try base.url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem != true else {
            throw PrivateProviderRecordFailure.unavailable
        }
        try base.validate()
        let path = base.url.appendingPathComponent(namespace.leaf, isDirectory: true)
        var made = false
        if create {
            if mkdirat(base.fd, namespace.leaf, 0o700) == 0 { made = true }
            else if errno != EEXIST { throw PrivateProviderRecordFailure.unavailable }
        }
        let owner: DirectoryAnchor
        do { owner = try base.openDescendant(path) }
        catch let failure as FileOperationFailure where failure == .notFound && !create { return try work(nil) }
        try textRequirePrivateDirectory(owner)
        if made {
            guard try OperationJournal.privateDirectoryEntries(in: owner, limit: 1).isEmpty else {
                throw PrivateProviderRecordFailure.unavailable
            }
            try OperationJournal.writePrivateRecord(namespace.markerBytes, name: namespace.marker, anchor: owner)
            try OperationJournal.writePrivateRecord(Data(), name: Self.mutex, anchor: owner)
            guard fsync(base.fd) == 0 else { throw PrivateProviderRecordFailure.unavailable }
        }
        let lock = openat(owner.fd, Self.mutex, O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard lock >= 0 else { throw PrivateProviderRecordFailure.unavailable }
        defer { close(lock) }
        var facts = stat()
        guard fstat(lock, &facts) == 0, facts.st_mode & S_IFMT == S_IFREG, facts.st_uid == geteuid(),
              facts.st_mode & 0o7777 == 0o600, facts.st_nlink == 1, facts.st_size == 0,
              flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw PrivateProviderRecordFailure.unavailable }
        defer { flock(lock, LOCK_UN) }
        try owner.validate()
        let marker = namespace.markerBytes
        guard try EntrySnapshot(parent: owner.fd, name: Self.mutex) == EntrySnapshot(fd: lock),
              try OperationJournal.readPrivateRecord(name: namespace.marker, anchor: owner, maximumBytes: marker.count) == marker else {
            throw PrivateProviderRecordFailure.unavailable
        }
        try Task.checkCancellation()
        return try work(owner)
    }
}
