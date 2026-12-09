import Foundation
import LocalStorage

/// Zero-hop operational logging facade backed by `AppLogStore` in
/// `<cacheDirectory>/app-logs-v2/`. Designed to capture continuous operational
/// breadcrumbs for crash investigation without blocking the main actor.
enum AppLog {
    private final class ConfigBox: @unchecked Sendable {
        private let lock = NSLock()
        private var enabled = true
        private var retentionDays = AppLogStore.defaultRetentionDays
        private var privacyMode: AppLogPrivacyMode = .strict
        private var store: AppLogStore?
        private var sessionID = UUID()

        func snapshot() -> (enabled: Bool, retentionDays: Int, privacyMode: AppLogPrivacyMode, store: AppLogStore?, sessionID: UUID) {
            lock.lock()
            defer { lock.unlock() }
            return (enabled, retentionDays, privacyMode, store, sessionID)
        }

        func configure(directory: URL?, enabled: Bool, retentionDays: Int, privacyMode: AppLogPrivacyMode) -> AppLogStore? {
            lock.lock()
            defer { lock.unlock() }
            self.enabled = enabled
            self.retentionDays = max(1, min(7, retentionDays))
            self.privacyMode = privacyMode
            if store == nil, let directory {
                store = AppLogStore(
                    directory: directory,
                    retentionDays: self.retentionDays,
                    enabled: enabled
                )
            }
            return store
        }

        func currentStore() -> AppLogStore? {
            lock.lock()
            defer { lock.unlock() }
            return store
        }
    }

    private static let box = ConfigBox()

    static func configure(
        enabled: Bool,
        retentionDays: Int,
        privacyMode: AppLogPrivacyMode,
        directory: URL? = AppStorageLocations.appLogsV2Directory
    ) {
        let clampedDays = max(1, min(7, retentionDays))
        if let store = box.configure(
            directory: directory,
            enabled: enabled,
            retentionDays: clampedDays,
            privacyMode: privacyMode
        ) {
            Task.detached(priority: .utility) {
                await store.configure(enabled: enabled, retentionDays: clampedDays)
            }
        }
    }

    @MainActor
    static func configure(from settings: BrowserSettings) {
        configure(
            enabled: settings.appLogsEnabled,
            retentionDays: settings.appLogRetentionDays,
            privacyMode: settings.appLogPrivacy
        )
    }

    static func record(
        category: AppLogCategory,
        level: AppLogLevel = .info,
        event: String,
        message: String = "",
        metadata: [String: String] = [:],
        function: String = #function,
        file: String = #fileID
    ) {
        let snap = box.snapshot()
        guard snap.enabled, let store = snap.store else { return }
        let fileLeaf = (file as NSString).lastPathComponent
        let entry = AppLogRecord(
            sessionID: snap.sessionID,
            level: level,
            category: category,
            event: event,
            sourceFunction: function,
            sourceFile: fileLeaf,
            message: message,
            metadata: metadata
        )
        Task.detached(priority: .utility) {
            await store.record(entry)
        }
    }

    static func flush() async {
        guard let store = box.currentStore() else { return }
        await store.flush()
    }

    @discardableResult
    static func sweepExpired(now: Date = Date()) async -> (removedFiles: Int, reclaimedBytes: UInt64) {
        guard let store = box.currentStore() else { return (0, 0) }
        return await store.sweepExpired(now: now)
    }

    static func clearAll() async {
        guard let store = box.currentStore() else { return }
        await store.clearAll()
    }

    static func recentEntries(
        limit: Int = 500,
        category: AppLogCategory? = nil,
        minimumLevel: AppLogLevel = .debug,
        query: String = ""
    ) async -> [AppLogRecord] {
        guard let store = box.currentStore() else { return [] }
        return await store.recentEntries(limit: limit, category: category, minimumLevel: minimumLevel, query: query)
    }

    static func storageBytes() async -> UInt64 {
        guard let store = box.currentStore() else { return 0 }
        return await store.storageBytes()
    }

    static func exportText(
        privacy: AppLogPrivacyMode? = nil,
        limit: Int = 500,
        maxBytes: Int = 256 * 1024
    ) async -> String {
        let snap = box.snapshot()
        guard let store = snap.store else { return "" }
        return await store.exportText(privacy: privacy ?? snap.privacyMode, limit: limit, maxBytes: maxBytes)
    }

    static func recentBreadcrumbsForCrash(
        before: Date? = nil,
        limit: Int = 40,
        maxBytes: Int = 3_500,
        privacy: AppLogPrivacyMode? = nil
    ) async -> String {
        let snap = box.snapshot()
        guard let store = snap.store else { return "" }
        return await store.recentBreadcrumbsForCrash(
            before: before,
            limit: limit,
            maxBytes: maxBytes,
            privacy: privacy ?? snap.privacyMode
        )
    }
}
