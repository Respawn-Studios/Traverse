import AppKit
import CryptoKit
import Darwin
import Foundation

/// Owned private cache directory outside `AppStorageLocations.protectedDirectories`
/// used for transparent cloud draft editing, Spacebar Quick Look, and double-click file opening.
actor ManagedCloudCache {
    static let shared = ManagedCloudCache()

    private static let maxQuickLookBytes: Int64 = 256 * 1024 * 1024 // 256 MiB
    private let rootURL: URL
    private let quickLookURL: URL
    private let draftsURL: URL
    private let transfersURL: URL
    private var prepared = false

    /// Resolves the physical path using POSIX `realpath(3)` so `/var` never strips `/private`
    /// and downstream `O_NOFOLLOW_ANY` readers (`DirectoryAnchor`, `PinnedLocalFileSource`)
    /// never fail with `ELOOP` (errno 62).
    private static func physicalTemporaryDirectory() -> URL {
        let raw = FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: raw, withIntermediateDirectories: true)
        if let resolved = raw.withUnsafeFileSystemRepresentation({ ptr in
            ptr.flatMap { Darwin.realpath($0, nil) }
        }) {
            defer { free(resolved) }
            if let path = String(validatingCString: resolved) {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return raw.resolvingSymlinksInPath()
    }

    init() {
        let base = Self.physicalTemporaryDirectory()
            .appendingPathComponent("com.respawnstudios.traverse.cloud-cache", isDirectory: true)
        rootURL = base
        quickLookURL = base.appendingPathComponent("quicklook", isDirectory: true)
        draftsURL = base.appendingPathComponent("drafts", isDirectory: true)
        transfersURL = base.appendingPathComponent("transfers", isDirectory: true)
    }

    private func ensurePrepared() throws {
        guard !prepared else { return }
        let fm = FileManager.default
        let attrs: [FileAttributeKey: Any] = [.posixPermissions: NSNumber(value: 0o700)]
        // Sweep any orphaned transfer spools or temp drafts left behind by a prior interrupted process.
        for transient in [transfersURL, draftsURL] {
            if fm.fileExists(atPath: transient.path) {
                try? fm.removeItem(at: transient)
            }
        }
        for dir in [rootURL, quickLookURL, draftsURL, transfersURL] {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: attrs)
            }
        }
        prepared = true
        evictQuickLookIfNeeded()
    }

    private static func safeFilename(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty || cleaned == "." || cleaned == ".." { return "item" }
        return String(cleaned.prefix(200))
    }

    private static func keyFolder(_ key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Stages a remote/cloud file into the Quick Look cache (deduplicated by `key`),
    /// returning an existing cached file URL immediately on cache hit.
    func stageForQuickLook(key: String, filename: String, fetch: @Sendable () async throws -> Data) async throws -> URL {
        try ensurePrepared()
        let folder = quickLookURL.appendingPathComponent(Self.keyFolder(key), isDirectory: true)
        let target = folder.appendingPathComponent(Self.safeFilename(filename), isDirectory: false)
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
            return target
        }
        let data = try await fetch()
        try Task.checkCancellation()
        try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: NSNumber(value: 0o700)])
        try data.write(to: target, options: .atomic)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: target.path)
        evictQuickLookIfNeeded()
        return target
    }

    /// Stages a cloud text draft into a managed background folder without prompting `NSSavePanel`.
    func stageManagedDraft(filename: String, data: Data) throws -> URL {
        try ensurePrepared()
        let sessionDir = draftsURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: sessionDir, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: NSNumber(value: 0o700)])
        let target = sessionDir.appendingPathComponent(Self.safeFilename(filename), isDirectory: false)
        try data.write(to: target, options: .atomic)
        try? fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: target.path)
        return target
    }

    /// Allocates an isolated `0o700` spool directory for a cross-provider transfer job.
    func makeTransferDirectory(jobID: UUID) throws -> URL {
        try ensurePrepared()
        let dir = transfersURL.appendingPathComponent(jobID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: NSNumber(value: 0o700)])
        return dir
    }

    /// Streams a cross-provider file chunk-by-chunk into a `0o600` spool file without buffering the whole payload in RAM.
    func stageStreamingFile(jobID: UUID, filename: String, writer: @Sendable (FileHandle) async throws -> Void) async throws -> URL {
        let dir = try makeTransferDirectory(jobID: jobID)
        let target = dir.appendingPathComponent(Self.safeFilename(filename), isDirectory: false)
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) { try? fm.removeItem(at: target) }
        guard fm.createFile(atPath: target.path, contents: nil,
                            attributes: [.posixPermissions: NSNumber(value: 0o600)]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: target)
        do {
            try await writer(handle)
            try handle.close()
            try Task.checkCancellation()
            return target
        } catch {
            try? handle.close()
            try? fm.removeItem(at: target)
            throw error
        }
    }

    /// Removes the entire spool directory for a completed or failed cross-provider transfer job.
    func cleanupTransfer(jobID: UUID) {
        let dir = transfersURL.appendingPathComponent(jobID.uuidString, isDirectory: true)
        guard dir.standardizedFileURL.path.hasPrefix(transfersURL.standardizedFileURL.path) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    func removeDraft(at url: URL) {
        let dir = url.deletingLastPathComponent()
        guard dir.standardizedFileURL.path.hasPrefix(draftsURL.standardizedFileURL.path) else { return }
        try? FileManager.default.removeItem(at: dir)
    }

    func cleanupAll() {
        try? FileManager.default.removeItem(at: rootURL)
        prepared = false
    }

    private func evictQuickLookIfNeeded() {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: quickLookURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                  vals.isRegularFile == true else { continue }
            let size = Int64(vals.fileSize ?? 0)
            total += size
            entries.append((fileURL, size, vals.contentModificationDate ?? .distantPast))
        }
        guard total > Self.maxQuickLookBytes else { return }
        entries.sort { $0.modified < $1.modified }
        for entry in entries where total > Self.maxQuickLookBytes {
            try? fm.removeItem(at: entry.url.deletingLastPathComponent())
            total -= entry.size
        }
    }
}
