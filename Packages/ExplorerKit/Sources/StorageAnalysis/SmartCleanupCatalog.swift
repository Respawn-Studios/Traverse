import Foundation

public enum SmartCleanupSafetyTier: String, Sendable {
    case safeCache = "Safe Cache"
    case reviewRecommended = "Review Recommended"
    case userData = "User Data"
}

public struct SmartCleanupCandidate: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let category: String
    public let url: URL
    public let bytes: Int64
    public let safety: SmartCleanupSafetyTier
    public let detail: String

    public init(title: String, category: String, url: URL, bytes: Int64, safety: SmartCleanupSafetyTier, detail: String) {
        self.id = url.standardizedFileURL.path
        self.title = title
        self.category = category
        self.url = url
        self.bytes = bytes
        self.safety = safety
        self.detail = detail
    }
}

public struct DuplicateFileGroup: Identifiable, Equatable, Sendable, Decodable {
    public let size: UInt64
    public let reclaimable: UInt64
    public let sha256: String
    public let paths: [String]
    public var id: String { "\(sha256)-\(size)" }

    public init(size: UInt64, reclaimable: UInt64, sha256: String, paths: [String]) {
        self.size = size
        self.reclaimable = reclaimable
        self.sha256 = sha256
        self.paths = paths
    }
}

public struct DuplicateScanReport: Equatable, Sendable, Decodable {
    public let scanned_files: UInt64
    public let total_reclaimable: UInt64
    public let groups: [DuplicateFileGroup]

    public init(scanned_files: UInt64, total_reclaimable: UInt64, groups: [DuplicateFileGroup]) {
        self.scanned_files = scanned_files
        self.total_reclaimable = total_reclaimable
        self.groups = groups
    }

    public func pruning(removedStandardizedPaths: Set<String>) -> DuplicateScanReport {
        guard !removedStandardizedPaths.isEmpty else { return self }
        let prunedGroups: [DuplicateFileGroup] = groups.compactMap { group in
            let remaining = group.paths.filter {
                !removedStandardizedPaths.contains(URL(fileURLWithPath: $0).standardizedFileURL.path)
            }
            guard remaining.count >= 2 else { return nil }
            let reclaimable = group.size * UInt64(remaining.count - 1)
            return DuplicateFileGroup(size: group.size, reclaimable: reclaimable, sha256: group.sha256, paths: remaining)
        }
        let total = prunedGroups.reduce(UInt64(0)) { $0 + $1.reclaimable }
        return DuplicateScanReport(scanned_files: scanned_files, total_reclaimable: total, groups: prunedGroups)
    }
}

/// Explicit user-initiated macOS developer/system cleanup discovery and Rust duplicate finder bridge.
/// Never indexes in background and never deletes files directly (callers route through recoverable Move to Trash).
public struct SpaceTreeNode: Codable, Identifiable, Sendable, Hashable {
    public let name: String
    public let path: String
    public let size_bytes: UInt64
    public let is_dir: Bool
    public let file_count: UInt64
    public let children: [SpaceTreeNode]

    public var id: String { path }
    public var url: URL { URL(fileURLWithPath: path, isDirectory: is_dir) }
}

public struct SpaceTreeReport: Codable, Sendable {
    public let kind: String
    public let schema: Int
    public let root: String
    public let elapsed_ms: UInt64
    public let total_bytes: UInt64
    public let total_files: UInt64
    public let total_dirs: UInt64
    public let tree: SpaceTreeNode
}

public enum SmartCleanupCatalog {
    public static func discoverCandidates(home: URL = FileManager.default.homeDirectoryForCurrentUser) async -> [SmartCleanupCandidate] {
        await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let targets: [(title: String, category: String, rel: String, safety: SmartCleanupSafetyTier, detail: String)] = [
                ("Xcode DerivedData", "Developer Caches", "Library/Developer/Xcode/DerivedData", .safeCache, "Regenerated automatically by Xcode on next build."),
                ("Xcode Archives", "Developer Caches", "Library/Developer/Xcode/Archives", .reviewRecommended, "Past app release archives."),
                ("Xcode iOS DeviceSupport", "Developer Caches", "Library/Developer/Xcode/iOS DeviceSupport", .safeCache, "Debug symbols for connected iOS devices."),
                ("CoreSimulator Caches", "Developer Caches", "Library/Developer/CoreSimulator/Caches", .safeCache, "Cached simulator runtime images."),
                ("SwiftPM Cache", "Developer Caches", "Library/Caches/org.swift.swiftpm", .safeCache, "Swift Package Manager download cache."),
                ("Cargo Registry Cache", "Developer Caches", ".cargo/registry/cache", .safeCache, "Downloaded Rust crate archives."),
                ("Homebrew Cache", "Developer Caches", "Library/Caches/Homebrew", .safeCache, "Downloaded Homebrew bottle archives."),
                ("npm Cache", "Developer Caches", ".npm", .safeCache, "Cached Node.js packages."),
                ("pnpm Store", "Developer Caches", "Library/pnpm/store", .safeCache, "Content-addressable pnpm package store."),
                ("pip Cache", "Developer Caches", "Library/Caches/pip", .safeCache, "Cached Python wheel downloads."),
                ("User App Logs", "System & Logs", "Library/Logs", .safeCache, "Diagnostic and application log files."),
                ("Diagnostic Reports", "System & Logs", "Library/Logs/DiagnosticReports", .safeCache, "Past crash and spin diagnostic reports.")
            ]
            var results: [SmartCleanupCandidate] = []
            for t in targets {
                if Task.isCancelled { break }
                let url = home.appendingPathComponent(t.rel)
                guard fm.fileExists(atPath: url.path) else { continue }
                let includePackages = t.rel.hasSuffix("Archives")
                let bytes = directoryAllocatedBytes(at: url, limit: 60_000, includePackages: includePackages)
                if bytes > 0 {
                    results.append(SmartCleanupCandidate(
                        title: t.title, category: t.category, url: url,
                        bytes: bytes, safety: t.safety, detail: t.detail
                    ))
                }
            }
            // Old installers (.dmg / .pkg) in ~/Downloads older than 14 days
            let downloads = home.appendingPathComponent("Downloads", isDirectory: true)
            if let items = try? fm.contentsOfDirectory(
                at: downloads,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) {
                let cutoff = Date().addingTimeInterval(-14 * 86400)
                for url in items {
                    let ext = url.pathExtension.lowercased()
                    guard ["dmg", "pkg", "ipa"].contains(ext),
                          let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
                          vals.isRegularFile == true,
                          let size = vals.fileSize, size >= 5 * 1024 * 1024,
                          let mod = vals.contentModificationDate, mod < cutoff else { continue }
                    results.append(SmartCleanupCandidate(
                        title: url.lastPathComponent,
                        category: "Old Installers",
                        url: url,
                        bytes: Int64(size),
                        safety: .reviewRecommended,
                        detail: "Installer in Downloads untouched since \(mod.formatted(date: .abbreviated, time: .omitted))."
                    ))
                }
            }
            return results.sorted { $0.bytes > $1.bytes }
        }.value
    }

    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private var proc: Process?
        private var cancelled = false

        func set(_ p: Process) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if cancelled { return false }
            proc = p
            return true
        }

        func terminate() {
            lock.lock()
            cancelled = true
            let p = proc
            lock.unlock()
            if let p, p.isRunning { p.terminate() }
        }
    }

    /// Runs the embedded Rust `storage-scanner-worker --find-duplicates` binary in parallel
    /// with cooperative cancellation (`SIGTERM`) and concurrent stderr draining.
    public static func findDuplicates(
        in root: URL,
        workerURL: URL,
        minBytes: UInt64 = 1024 * 1024
    ) async throws -> DuplicateScanReport {
        let box = ProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let proc = Process()
                    proc.executableURL = workerURL
                    proc.arguments = ["--find-duplicates", root.path, "--min-bytes", String(max(1, minBytes))]
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe
                    guard box.set(proc) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try proc.run()
                        let errGroup = DispatchGroup()
                        errGroup.enter()
                        DispatchQueue.global(qos: .utility).async {
                            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
                            errGroup.leave()
                        }
                        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                        errGroup.wait()
                        proc.waitUntilExit()
                        if Task.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        guard proc.terminationStatus == 0 else {
                            continuation.resume(throwing: NSError(
                                domain: "Traverse.Duplicates",
                                code: Int(proc.terminationStatus),
                                userInfo: [NSLocalizedDescriptionKey: "Duplicate scan did not complete."]
                            ))
                            return
                        }
                        let report = try JSONDecoder().decode(DuplicateScanReport.self, from: outData)
                        continuation.resume(returning: report)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.terminate()
        }
    }

    /// Runs the bundled Rust `storage-scanner-worker --analyze-tree` parallel disk analyzer.
    public static func analyzeSpaceTree(
        in root: URL,
        workerURL: URL,
        maxDepth: Int = 3,
        maxChildren: Int = 32
    ) async throws -> SpaceTreeReport {
        final class ProcessBox: @unchecked Sendable {
            private let lock = NSLock()
            private var proc: Process?
            private var cancelled = false

            func set(_ process: Process) -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if cancelled { return false }
                proc = process
                return true
            }

            func terminate() {
                lock.lock()
                cancelled = true
                let p = proc
                lock.unlock()
                if let p, p.isRunning { p.terminate() }
            }
        }
        let box = ProcessBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let proc = Process()
                    proc.executableURL = workerURL
                    proc.arguments = [
                        "--analyze-tree",
                        root.path,
                        "--max-depth",
                        String(max(1, min(6, maxDepth))),
                        "--max-children",
                        String(max(4, min(128, maxChildren)))
                    ]
                    let outPipe = Pipe()
                    let errPipe = Pipe()
                    proc.standardOutput = outPipe
                    proc.standardError = errPipe
                    guard box.set(proc) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        try proc.run()
                        let errGroup = DispatchGroup()
                        errGroup.enter()
                        DispatchQueue.global(qos: .utility).async {
                            _ = errPipe.fileHandleForReading.readDataToEndOfFile()
                            errGroup.leave()
                        }
                        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                        errGroup.wait()
                        proc.waitUntilExit()
                        if Task.isCancelled {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        guard proc.terminationStatus == 0 else {
                            continuation.resume(throwing: NSError(
                                domain: "Traverse.SpaceAnalyzer",
                                code: Int(proc.terminationStatus),
                                userInfo: [NSLocalizedDescriptionKey: "Space analysis did not complete."]
                            ))
                            return
                        }
                        let report = try JSONDecoder().decode(SpaceTreeReport.self, from: outData)
                        continuation.resume(returning: report)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            box.terminate()
        }
    }

    private static func directoryAllocatedBytes(at root: URL, limit: Int, includePackages: Bool = false) -> Int64 {
        let fm = FileManager.default
        let options: FileManager.DirectoryEnumerationOptions = includePackages ? [] : [.skipsPackageDescendants]
        guard let en = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey, .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey],
            options: options
        ) else { return 0 }
        var total: Int64 = 0
        var count = 0
        for case let url as URL in en {
            if Task.isCancelled || count >= limit { break }
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileSizeKey, .isSymbolicLinkKey, .ubiquitousItemDownloadingStatusKey]),
                  vals.isSymbolicLink != true, vals.isRegularFile == true,
                  vals.ubiquitousItemDownloadingStatus != .notDownloaded else { continue }
            total += Int64(vals.totalFileAllocatedSize ?? vals.fileSize ?? 0)
            count += 1
        }
        return total
    }
}
