import Darwin
import ExplorerCore
import Foundation
import LocalStorage

struct StorageMaintenanceReport: Sendable, Equatable {
    let reclaimedBytes: UInt64
    let removedItems: Int
    let categoriesCleaned: [String]

    var formattedReclaimedBytes: String {
        ByteCountFormatter.string(fromByteCount: Int64(min(reclaimedBytes, UInt64(Int64.max))), countStyle: .file)
    }
}

/// Unified, non-blocking storage hygiene and crash-artifact recovery engine.
/// Strictly touches only Traverse-owned cache, state, and temporary paths.
actor TraverseStorageMaintenance {
    static let shared = TraverseStorageMaintenance()

    private var launchSweepScheduled = false

    func scheduleLaunchSweep() {
        guard !launchSweepScheduled else { return }
        launchSweepScheduled = true
        Task.detached(priority: .utility) { [self] in
            try? await Task.sleep(for: .seconds(2))
            let report = await self.runSweep(mode: .launch)
            if report.removedItems > 0 || report.reclaimedBytes > 0 {
                AppLog.record(
                    category: .storage,
                    level: .info,
                    event: "storage.launchSweep",
                    message: "Reclaimed \(report.formattedReclaimedBytes) across \(report.removedItems) item(s)",
                    metadata: ["categories": report.categoriesCleaned.joined(separator: ",")]
                )
            }
        }
    }

    func runShutdownSweep() async {
        let report = await runSweep(mode: .shutdown)
        if report.removedItems > 0 {
            AppLog.record(
                category: .storage,
                level: .info,
                event: "storage.shutdownSweep",
                message: "Cleaned \(report.removedItems) temporary item(s) (\(report.formattedReclaimedBytes))"
            )
        }
    }

    func runManualCleanup() async -> StorageMaintenanceReport {
        let report = await runSweep(mode: .manual)
        AppLog.record(
            category: .storage,
            level: .notice,
            event: "storage.manualCleanup",
            message: "Manual cleanup reclaimed \(report.formattedReclaimedBytes) across \(report.removedItems) item(s)",
            metadata: ["categories": report.categoriesCleaned.joined(separator: ",")]
        )
        return report
    }

    enum SweepMode: Sendable {
        case launch
        case shutdown
        case manual
    }

    private func runSweep(mode: SweepMode) async -> StorageMaintenanceReport {
        let now = Date()
        var totalBytes: UInt64 = 0
        var totalItems = 0
        var categories: [String] = []

        func accumulate(_ category: String, _ delta: (removed: Int, bytes: UInt64)) {
            guard delta.removed > 0 else { return }
            totalItems += delta.removed
            totalBytes += delta.bytes
            categories.append(category)
        }

        // 1. Expired operational App Logs (1/3/7d retention + 16 MiB cap).
        let logSweep = await AppLog.sweepExpired(now: now)
        accumulate("app-logs", (logSweep.removedFiles, logSweep.reclaimedBytes))

        // 2. ManagedCloudCache: quicklook 7-day TTL + orphaned transfers/drafts.
        let cloudResult = await sweepManagedCloudCache(mode: mode, now: now)
        accumulate("cloud-cache", cloudResult)

        // Fast path for shutdown: keep quit snappy.
        if mode == .shutdown {
            return StorageMaintenanceReport(reclaimedBytes: totalBytes, removedItems: totalItems, categoriesCleaned: categories)
        }

        // 3. Sparkle PersistentDownloads (.dmg / .zip / completed version folders).
        accumulate("sparkle-downloads", sweepSparklePersistentDownloads(now: now))

        // 4. Orphaned Storage Analysis SQLite session directories older than 24h (unlocked).
        accumulate("storage-analysis", sweepOrphanedAnalysisSessions(now: now))

        // 5. Git Reviews temp checkouts (git-read-* older than 2h).
        accumulate("git-reviews", sweepGitReviewTempCheckouts(mode: mode, now: now))

        // 6. OpenWithPreferences (UserDefaults "TraversePerFileOpenWithV1") dead-entry pruning + 512 cap.
        accumulate("open-with-prefs", pruneOpenWithPreferences())

        // 7. Stale Traverse temp artifacts inside owned roots (.snapshot-*.tmp, .apfs-scratch-*, .traverse-origin-*).
        accumulate("stale-temp", sweepStaleOwnedTempArtifacts(now: now))

        // 8. Cloud spool .receiving & journal .pending-* crash recovery markers older than 1h.
        accumulate("cloud-spool-recovery", sweepOrphanedCloudSpoolAndJournals(now: now))

        // 9. Expired update-workspace-v1.json older than 24h.
        accumulate("update-workspace", sweepExpiredUpdateWorkspace(now: now))

        // 10. Orphaned custom sidebar icons not referenced by active SidebarCustomizationPreferences.
        accumulate("sidebar-icons", await sweepOrphanedSidebarIcons())

        return StorageMaintenanceReport(
            reclaimedBytes: totalBytes,
            removedItems: totalItems,
            categoriesCleaned: categories
        )
    }

    // MARK: - Individual Owned Sweepers

    private func sweepManagedCloudCache(mode: SweepMode, now: Date) async -> (removed: Int, bytes: UInt64) {
        await ManagedCloudCache.shared.sweepExpiredAndOrphans(
            now: now,
            sweepActiveTransients: mode == .launch || mode == .manual,
            quickLookTTLSeconds: 7 * 86_400
        )
    }

    private func sweepSparklePersistentDownloads(now: Date) -> (removed: Int, bytes: UInt64) {
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return (0, 0) }
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        var candidates: [URL] = [
            caches.appendingPathComponent("org.sparkle-project.Sparkle/PersistentDownloads", isDirectory: true)
        ]
        if !bundleID.isEmpty {
            candidates.append(
                caches.appendingPathComponent(bundleID, isDirectory: true)
                    .appendingPathComponent("org.sparkle-project.Sparkle/PersistentDownloads", isDirectory: true)
            )
        }
        if let ownCache = AppStorageLocations.cacheDirectory {
            candidates.append(ownCache.appendingPathComponent("org.sparkle-project.Sparkle/PersistentDownloads", isDirectory: true))
        }

        let cutoff = now.addingTimeInterval(-2 * 3600) // 2 hours
        let currentBuild = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init)
        var removed = 0
        var bytes: UInt64 = 0

        for root in candidates where fm.fileExists(atPath: root.path) {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isDirectoryKey]
            ) else { continue }
            for item in items {
                let values = try? item.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
                let modified = values?.contentModificationDate ?? .distantPast
                let name = item.lastPathComponent
                let ext = item.pathExtension.lowercased()
                let isArchive = ["dmg", "zip", "xz", "gz", "bz2", "pkg", "tar"].contains(ext)
                let versionMatchesOrOlder: Bool = {
                    guard let currentBuild, let dirBuild = Int(name) else { return false }
                    return dirBuild <= currentBuild
                }()
                if modified < cutoff || versionMatchesOrOlder || isArchive {
                    let itemBytes = Self.directoryOrFileBytes(at: item)
                    if (try? fm.removeItem(at: item)) != nil {
                        removed += 1
                        bytes += itemBytes
                    }
                }
            }
        }
        return (removed, bytes)
    }

    private func sweepOrphanedAnalysisSessions(now: Date) -> (removed: Int, bytes: UInt64) {
        let fm = FileManager.default
        guard let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first else { return (0, 0) }
        let pool = caches.appendingPathComponent("MacExplorer-Analysis", isDirectory: true)
        guard fm.fileExists(atPath: pool.path),
              let items = try? fm.contentsOfDirectory(
                  at: pool,
                  includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]
              ) else { return (0, 0) }

        let cutoff = now.addingTimeInterval(-24 * 3600) // 24 hours
        var removed = 0
        var bytes: UInt64 = 0

        for item in items where item.lastPathComponent.hasPrefix("session-") {
            let values = try? item.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            let modified = values?.contentModificationDate ?? now
            guard modified < cutoff else { continue }
            // Never remove if a live session holds a lease lock.
            let leasePath = item.appendingPathComponent("owner.lease").path
            if fm.fileExists(atPath: leasePath) {
                let fd = open(leasePath, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                if fd >= 0 {
                    let locked = flock(fd, LOCK_EX | LOCK_NB) != 0
                    if !locked { _ = flock(fd, LOCK_UN) }
                    close(fd)
                    if locked { continue }
                }
            }
            let itemBytes = Self.directoryOrFileBytes(at: item)
            if (try? fm.removeItem(at: item)) != nil {
                removed += 1
                bytes += itemBytes
            }
        }
        return (removed, bytes)
    }

    private func sweepGitReviewTempCheckouts(mode: SweepMode, now: Date) -> (removed: Int, bytes: UInt64) {
        let fm = FileManager.default
        var roots: [URL] = [
            fm.temporaryDirectory.appendingPathComponent("Git Reviews", isDirectory: true)
        ]
        if let cache = AppStorageLocations.cacheDirectory {
            roots.append(cache.appendingPathComponent("Git Reviews", isDirectory: true))
        }
        let cutoff = mode == .launch ? now : now.addingTimeInterval(-2 * 3600)
        var removed = 0
        var bytes: UInt64 = 0
        for root in roots where fm.fileExists(atPath: root.path) {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { continue }
            for item in items where item.lastPathComponent.hasPrefix("git-read-") {
                let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                guard modified <= cutoff else { continue }
                let size = Self.directoryOrFileBytes(at: item)
                if (try? fm.removeItem(at: item)) != nil {
                    removed += 1
                    bytes += size
                }
            }
        }
        return (removed, bytes)
    }

    private func pruneOpenWithPreferences() -> (removed: Int, bytes: UInt64) {
        let key = "TraversePerFileOpenWithV1"
        guard let raw = UserDefaults.standard.dictionary(forKey: key) as? [String: String], !raw.isEmpty else {
            return (0, 0)
        }
        let fm = FileManager.default
        let mountedVolumes = Set(
            (fm.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? [])
                .map { $0.standardizedFileURL.path }
        )

        var kept: [String: String] = [:]
        var removed = 0
        for (path, bundleID) in raw {
            if path.hasPrefix("/Volumes/") {
                let parts = path.split(separator: "/", omittingEmptySubsequences: true)
                if parts.count >= 2 {
                    let volumeRoot = "/Volumes/" + parts[1]
                    if !mountedVolumes.contains(volumeRoot) {
                        // Preserve entries on currently unmounted external drives.
                        kept[path] = bundleID
                        continue
                    }
                }
            }
            if fm.fileExists(atPath: path) {
                kept[path] = bundleID
            } else {
                removed += 1
            }
        }

        // Enforce 512-entry cap.
        if kept.count > 512 {
            let excess = kept.count - 512
            let sortedKeys = kept.keys.sorted()
            for k in sortedKeys.prefix(excess) {
                kept.removeValue(forKey: k)
                removed += 1
            }
        }

        if removed > 0 {
            UserDefaults.standard.set(kept, forKey: key)
        }
        return (removed, UInt64(removed * 96))
    }

    private func sweepStaleOwnedTempArtifacts(now: Date) -> (removed: Int, bytes: UInt64) {
        let fm = FileManager.default
        let cutoff = now.addingTimeInterval(-2 * 3600)
        var roots: [URL] = [fm.temporaryDirectory]
        if let state = AppStorageLocations.stateDirectory { roots.append(state) }
        if let cache = AppStorageLocations.cacheDirectory { roots.append(cache) }

        let prefixes = [".snapshot-", ".apfs-scratch-", ".traverse-origin-", "traverse-tar-extract-"]
        var removed = 0
        var bytes: UInt64 = 0

        for root in roots where fm.fileExists(atPath: root.path) {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey]
            ) else { continue }
            for item in items {
                let name = item.lastPathComponent
                guard prefixes.contains(where: { name.hasPrefix($0) }) else { continue }
                let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                guard modified < cutoff else { continue }
                let size = Self.directoryOrFileBytes(at: item)
                if (try? fm.removeItem(at: item)) != nil {
                    removed += 1
                    bytes += size
                }
            }
        }
        return (removed, bytes)
    }

    private func sweepOrphanedCloudSpoolAndJournals(now: Date) -> (removed: Int, bytes: UInt64) {
        let fm = FileManager.default
        let cutoff = now.addingTimeInterval(-3600) // 1 hour
        var roots: [URL] = []
        if let state = AppStorageLocations.stateDirectory {
            roots.append(state.appendingPathComponent("connection-workspace", isDirectory: true))
        }
        if let cache = AppStorageLocations.cacheDirectory {
            roots.append(cache.appendingPathComponent("cloud-transfers", isDirectory: true))
        }
        var removed = 0
        var bytes: UInt64 = 0
        for root in roots where fm.fileExists(atPath: root.path) {
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsPackageDescendants]
            ) else { continue }
            var toDelete: [URL] = []
            while let url = enumerator.nextObject() as? URL {
                let name = url.lastPathComponent
                guard name.hasSuffix(".receiving") || name.hasPrefix(".pending-") else { continue }
                let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                if modified < cutoff {
                    toDelete.append(url)
                }
            }
            for url in toDelete {
                let size = Self.directoryOrFileBytes(at: url)
                if (try? fm.removeItem(at: url)) != nil {
                    removed += 1
                    bytes += size
                }
            }
        }
        return (removed, bytes)
    }

    private func sweepExpiredUpdateWorkspace(now: Date) -> (removed: Int, bytes: UInt64) {
        let fm = FileManager.default
        guard let state = AppStorageLocations.stateDirectory else { return (0, 0) }
        let file = state.appendingPathComponent("update-workspace-v1.json", isDirectory: false)
        guard fm.fileExists(atPath: file.path) else { return (0, 0) }
        let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        guard modified < now.addingTimeInterval(-24 * 3600) else { return (0, 0) }
        let size = Self.directoryOrFileBytes(at: file)
        if (try? fm.removeItem(at: file)) != nil {
            return (1, size)
        }
        return (0, 0)
    }

    private func sweepOrphanedSidebarIcons() async -> (removed: Int, bytes: UInt64) {
        guard let state = AppStorageLocations.stateDirectory else { return (0, 0) }
        let iconsDir = state.appendingPathComponent("sidebar-icons", isDirectory: true)
        let configFile = state.appendingPathComponent("sidebar-customization-v1.json", isDirectory: false)
        let fm = FileManager.default
        guard fm.fileExists(atPath: iconsDir.path),
              let data = try? Data(contentsOf: configFile),
              let value = try? JSONDecoder().decode(SidebarCustomizationPreferences.self, from: data),
              let files = try? fm.contentsOfDirectory(at: iconsDir, includingPropertiesForKeys: nil) else {
            return (0, 0)
        }
        var referencedNames = Set<String>()
        func collect(_ icon: SidebarCustomIcon?) {
            if case .imageFile(let name) = icon { referencedNames.insert((name as NSString).lastPathComponent) }
        }
        for cat in value.customCategories { collect(cat.customIcon) }
        for ov in value.sectionOverrides.values { collect(ov.customIcon) }
        for ov in value.itemOverrides.values { collect(ov.customIcon) }
        for item in value.customItems { collect(item.customIcon) }

        var removed = 0
        var bytes: UInt64 = 0
        for file in files where !referencedNames.contains(file.lastPathComponent) {
            let size = Self.directoryOrFileBytes(at: file)
            if (try? fm.removeItem(at: file)) != nil {
                removed += 1
                bytes += size
            }
        }
        return (removed, bytes)
    }

    static func directoryOrFileBytes(at url: URL) -> UInt64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: []
        ) else { return 0 }
        var total: UInt64 = 0
        while let item = enumerator.nextObject() as? URL {
            if let values = try? item.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true,
               let size = values.fileSize, size > 0 {
                total += UInt64(size)
            }
        }
        return total
    }
}
