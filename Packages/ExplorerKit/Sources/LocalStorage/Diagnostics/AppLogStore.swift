import Foundation

public enum AppLogLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case debug
    case info
    case notice
    case warning
    case error
    case fault

    public var severity: Int {
        switch self {
        case .debug: 0
        case .info: 1
        case .notice: 2
        case .warning: 3
        case .error: 4
        case .fault: 5
        }
    }

    public var displayName: String {
        switch self {
        case .debug: "Debug"
        case .info: "Info"
        case .notice: "Notice"
        case .warning: "Warning"
        case .error: "Error"
        case .fault: "Fault"
        }
    }

    public static func < (lhs: AppLogLevel, rhs: AppLogLevel) -> Bool {
        lhs.severity < rhs.severity
    }
}

public enum AppLogCategory: String, Codable, Sendable, CaseIterable, Identifiable {
    case lifecycle
    case navigation
    case ui
    case window
    case splitPane
    case tabs
    case fileOp
    case cloud
    case network
    case search
    case tags
    case editor
    case theme
    case settings
    case drives
    case storage
    case updates
    case crash

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .lifecycle: "Lifecycle"
        case .navigation: "Navigation"
        case .ui: "UI"
        case .window: "Window"
        case .splitPane: "Split Pane"
        case .tabs: "Tabs"
        case .fileOp: "File Ops"
        case .cloud: "Cloud"
        case .network: "Network"
        case .search: "Search"
        case .tags: "Tags"
        case .editor: "Editor"
        case .theme: "Theme"
        case .settings: "Settings"
        case .drives: "Drives"
        case .storage: "Storage"
        case .updates: "Updates"
        case .crash: "Crash"
        }
    }
}

public enum AppLogPrivacyMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case strict
    case balanced
    case none

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .strict: "Strict (Recommended)"
        case .balanced: "Balanced"
        case .none: "Off (Local Only)"
        }
    }

    public var summary: String {
        switch self {
        case .strict: "Masks your macOS username, home path, remote hosts, emails, IPs, and personal file names."
        case .balanced: "Masks your macOS username, home path, remote hosts, emails, and IPs while keeping folder and file names."
        case .none: "Keeps full local details on this Mac. Review carefully before sharing."
        }
    }
}

public struct AppLogRecord: Codable, Sendable, Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let sessionID: UUID
    public let level: AppLogLevel
    public let category: AppLogCategory
    public let event: String
    public let sourceFunction: String
    public let sourceFile: String
    public let message: String
    public let metadata: [String: String]

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        sessionID: UUID,
        level: AppLogLevel,
        category: AppLogCategory,
        event: String,
        sourceFunction: String,
        sourceFile: String,
        message: String,
        metadata: [String: String] = [:]
    ) {
        self.id = id
        self.timestamp = timestamp
        self.sessionID = sessionID
        self.level = level
        self.category = category
        self.event = event
        self.sourceFunction = sourceFunction
        self.sourceFile = sourceFile
        self.message = message
        self.metadata = metadata
    }
}

/// Deterministic privacy redactor for local operational logs and crash breadcrumbs.
public struct AppLogRedactor: Sendable {
    public let username: String
    public let fullUserName: String
    public let homeDirectoryPath: String

    public init(
        username: String = NSUserName(),
        fullUserName: String = NSFullUserName(),
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        self.username = username
        self.fullUserName = fullUserName
        self.homeDirectoryPath = homeDirectoryPath
    }

    public func redact(_ text: String, mode: AppLogPrivacyMode) -> String {
        guard mode != .none, !text.isEmpty else { return text }
        var output = text

        if !homeDirectoryPath.isEmpty {
            output = output.replacingOccurrences(of: homeDirectoryPath, with: "/Users/<user>")
        }

        // Replace /Users/<anyName> patterns.
        output = Self.replaceRegex(#"/Users/[^/\s:,;"')\]}]+"#, in: output, with: "/Users/<user>")

        // Replace email addresses.
        output = Self.replaceRegex(#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#, in: output, with: "<email>")

        // Replace URLs with scheme://host/... (preserve scheme only).
        output = Self.replaceRegex(#"([A-Za-z][A-Za-z0-9+.\-]*://)[^\s"'<>]+"#, in: output, with: "$1<redacted-host>")

        // Replace IPv4 addresses.
        output = Self.replaceRegex(#"\b(?:\d{1,3}\.){3}\d{1,3}\b"#, in: output, with: "<ip>")

        if mode == .strict {
            // Mask personal file/folder path segments under /Users/<user>/... or /Volumes/<vol>/...
            output = Self.redactStrictPathSegments(in: output)
        }

        // Replace exact macOS username / full name tokens if still present.
        if username.count >= 3 {
            output = output.replacingOccurrences(of: username, with: "<user>", options: .caseInsensitive)
        }
        if fullUserName.count >= 4 {
            output = output.replacingOccurrences(of: fullUserName, with: "<user>", options: .caseInsensitive)
        }

        return output
    }

    public func redact(_ record: AppLogRecord, mode: AppLogPrivacyMode) -> AppLogRecord {
        guard mode != .none else { return record }
        var cleanMeta: [String: String] = [:]
        cleanMeta.reserveCapacity(record.metadata.count)
        for (key, value) in record.metadata {
            if Self.isSecretKey(key) {
                cleanMeta[key] = "<redacted>"
            } else {
                cleanMeta[key] = redact(value, mode: mode)
            }
        }
        return AppLogRecord(
            id: record.id,
            timestamp: record.timestamp,
            sessionID: record.sessionID,
            level: record.level,
            category: record.category,
            event: redact(record.event, mode: mode),
            sourceFunction: record.sourceFunction,
            sourceFile: record.sourceFile,
            message: redact(record.message, mode: mode),
            metadata: cleanMeta
        )
    }

    private static func isSecretKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        return lower.contains("token")
            || lower.contains("secret")
            || lower.contains("password")
            || lower.contains("authorization")
            || lower.contains("cookie")
            || lower.contains("credential")
            || lower.contains("apikey")
    }

    private static func replaceRegex(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static let preservedDirectoryNames: Set<String> = [
        "Users", "<user>", "Volumes", "Applications", "Desktop", "Documents",
        "Downloads", "Library", "Pictures", "Movies", "Music", "Public", "Trash", ".Trash"
    ]

    private static func redactStrictPathSegments(in text: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: #"(?:/Users/<user>|/Volumes/[^/\s:,;"')\]}]+)(?:/[^\s:,;"')\]}]+)+"#) else {
            return text
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var result = text
        for match in matches.reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            let path = String(result[range])
            let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            var masked: [String] = []
            for (index, part) in parts.enumerated() {
                if index == 0 && (part == "Users" || part == "Volumes") {
                    masked.append(part)
                } else if index == 1 && parts[0] == "Users" {
                    masked.append("<user>")
                } else if index == 1 && parts[0] == "Volumes" {
                    masked.append("<volume>")
                } else if preservedDirectoryNames.contains(part) {
                    masked.append(part)
                } else {
                    masked.append("<item>")
                }
            }
            result.replaceSubrange(range, with: "/" + masked.joined(separator: "/"))
        }
        return result
    }
}

/// Structured rolling JSONL operational log store designed for crash tracing
/// and live diagnostics without bloating user storage.
public actor AppLogStore {
    public static let defaultRetentionDays = 3
    public static let defaultMaxTotalBytes: UInt64 = 16 * 1024 * 1024 // 16 MiB
    public static let defaultRingBufferCapacity = 1_500

    private let directory: URL
    private let maxTotalBytes: UInt64
    private let ringBufferCapacity: Int
    private let redactor: AppLogRedactor
    private var retentionDays: Int
    private var enabled: Bool

    private var ringBuffer: [AppLogRecord] = []
    private var pendingFlush: [AppLogRecord] = []
    private var hydratedFromDisk = false

    private static let filePrefix = "app-log-"
    private static let fileExtension = "jsonl"

    private let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    public init(
        directory: URL,
        retentionDays: Int = AppLogStore.defaultRetentionDays,
        maxTotalBytes: UInt64 = AppLogStore.defaultMaxTotalBytes,
        ringBufferCapacity: Int = AppLogStore.defaultRingBufferCapacity,
        enabled: Bool = true,
        redactor: AppLogRedactor = AppLogRedactor()
    ) {
        self.directory = directory
        self.retentionDays = max(1, min(7, retentionDays))
        self.maxTotalBytes = max(64 * 1024, maxTotalBytes)
        self.ringBufferCapacity = max(50, ringBufferCapacity)
        self.enabled = enabled
        self.redactor = redactor
    }

    public func configure(enabled: Bool, retentionDays: Int) {
        self.enabled = enabled
        self.retentionDays = max(1, min(7, retentionDays))
    }

    public func record(_ record: AppLogRecord) {
        guard enabled else { return }
        appendToRingBuffer(record)
        pendingFlush.append(record)
        if record.level >= .warning || pendingFlush.count >= 16 {
            flush()
        }
    }

    public func flush() {
        guard !pendingFlush.isEmpty else { return }
        let batch = pendingFlush
        pendingFlush.removeAll(keepingCapacity: true)
        writeBatchToDisk(batch)
    }

    public func recentEntries(
        limit: Int = 500,
        category: AppLogCategory? = nil,
        minimumLevel: AppLogLevel = .debug,
        query: String = ""
    ) -> [AppLogRecord] {
        hydrateIfNeeded()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = ringBuffer.filter { record in
            if let category, record.category != category { return false }
            if record.level < minimumLevel { return false }
            if !trimmed.isEmpty {
                let haystack = "\(record.category.rawValue) \(record.event) \(record.sourceFunction) \(record.message) \(record.metadata.values.joined(separator: " "))".lowercased()
                if !haystack.contains(trimmed) { return false }
            }
            return true
        }
        let capped = max(1, limit)
        if filtered.count <= capped {
            return Array(filtered.reversed())
        }
        return Array(filtered.suffix(capped).reversed())
    }

    public func clearAll() {
        ringBuffer.removeAll(keepingCapacity: false)
        pendingFlush.removeAll(keepingCapacity: false)
        hydratedFromDisk = true
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in files where Self.isLogFile(url) {
            try? fm.removeItem(at: url)
        }
    }

    @discardableResult
    public func sweepExpired(now: Date = Date()) -> (removedFiles: Int, reclaimedBytes: UInt64) {
        flush()
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
        ) else { return (0, 0) }

        let cutoffDay = Calendar(identifier: .gregorian).date(byAdding: .day, value: -retentionDays, to: now) ?? now
        let cutoffStamp = Self.dayString(for: cutoffDay)

        var removedFiles = 0
        var reclaimedBytes: UInt64 = 0
        var retained: [(url: URL, day: String, bytes: UInt64)] = []

        for url in files where Self.isLogFile(url) {
            let size = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            let day = Self.extractDayString(from: url) ?? ""
            if !day.isEmpty && day < cutoffStamp {
                if (try? fm.removeItem(at: url)) != nil {
                    removedFiles += 1
                    reclaimedBytes += size
                }
            } else {
                retained.append((url, day, size))
            }
        }

        // Enforce rolling maxTotalBytes cap (delete oldest daily files first).
        retained.sort { $0.day < $1.day }
        var totalBytes = retained.reduce(UInt64(0)) { $0 + $1.bytes }
        var index = 0
        while totalBytes > maxTotalBytes && index < retained.count {
            let candidate = retained[index]
            index += 1
            if (try? fm.removeItem(at: candidate.url)) != nil {
                removedFiles += 1
                reclaimedBytes += candidate.bytes
                totalBytes = totalBytes >= candidate.bytes ? totalBytes - candidate.bytes : 0
            }
        }

        return (removedFiles, reclaimedBytes)
    }

    public func storageBytes() -> UInt64 {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        return files.reduce(UInt64(0)) { acc, url in
            guard Self.isLogFile(url) else { return acc }
            let size = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            return acc + size
        }
    }

    public func exportText(
        privacy: AppLogPrivacyMode = .strict,
        limit: Int = 500,
        maxBytes: Int = 256 * 1024
    ) -> String {
        hydrateIfNeeded()
        let slice = Array(ringBuffer.suffix(max(1, limit)))
        return formatRecords(slice, privacy: privacy, maxBytes: maxBytes)
    }

    /// Returns compact, redacted breadcrumbs captured prior to a crash (including
    /// records persisted by previous sessions on disk), strictly bounded by `maxBytes`.
    public func recentBreadcrumbsForCrash(
        before: Date? = nil,
        limit: Int = 40,
        maxBytes: Int = 3_500,
        privacy: AppLogPrivacyMode = .strict
    ) -> String {
        hydrateIfNeeded()
        let eligible: [AppLogRecord]
        if let before {
            // Allow a small 5-second clock skew tolerance around crash capture timestamp.
            let ceiling = before.addingTimeInterval(5)
            eligible = ringBuffer.filter { $0.timestamp <= ceiling }
        } else {
            eligible = ringBuffer
        }
        let slice = Array(eligible.suffix(max(1, limit)))
        return formatRecords(slice, privacy: privacy, maxBytes: maxBytes)
    }

    // MARK: - Private Helpers

    private func appendToRingBuffer(_ record: AppLogRecord) {
        ringBuffer.append(record)
        if ringBuffer.count > ringBufferCapacity {
            ringBuffer.removeFirst(ringBuffer.count - ringBufferCapacity)
        }
    }

    private func hydrateIfNeeded() {
        guard !hydratedFromDisk else { return }
        hydratedFromDisk = true
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let logFiles = files.filter(Self.isLogFile).sorted { $0.lastPathComponent < $1.lastPathComponent }
        var loaded: [AppLogRecord] = []
        for url in logFiles {
            guard let data = try? Data(contentsOf: url), !data.isEmpty else { continue }
            for line in data.split(separator: UInt8(ascii: "\n")) {
                guard !line.isEmpty else { continue }
                if let record = try? decoder.decode(AppLogRecord.self, from: Data(line)) {
                    loaded.append(record)
                }
            }
        }
        if !loaded.isEmpty {
            let combined = loaded + ringBuffer
            // Deduplicate by UUID while preserving chronological order.
            var seen = Set<UUID>()
            var unique: [AppLogRecord] = []
            unique.reserveCapacity(min(combined.count, ringBufferCapacity))
            for item in combined where seen.insert(item.id).inserted {
                unique.append(item)
            }
            unique.sort { $0.timestamp < $1.timestamp }
            ringBuffer = Array(unique.suffix(ringBufferCapacity))
        }
    }

    private func writeBatchToDisk(_ batch: [AppLogRecord]) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        // Group by UTC day file.
        var grouped: [String: Data] = [:]
        for record in batch {
            guard var encoded = try? encoder.encode(record) else { continue }
            encoded.append(UInt8(ascii: "\n"))
            let day = Self.dayString(for: record.timestamp)
            grouped[day, default: Data()].append(encoded)
        }

        for (day, payload) in grouped {
            let fileURL = directory.appendingPathComponent("\(Self.filePrefix)\(day).\(Self.fileExtension)", isDirectory: false)
            if !fm.fileExists(atPath: fileURL.path) {
                fm.createFile(atPath: fileURL.path, contents: payload, attributes: [.posixPermissions: 0o600])
            } else if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: payload)
            }
        }
    }

    private func formatRecords(_ records: [AppLogRecord], privacy: AppLogPrivacyMode, maxBytes: Int) -> String {
        guard !records.isEmpty else { return "" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withTime, .withFractionalSeconds, .withDashSeparatorInDate, .withColonSeparatorInTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        // Format newest-first budget accumulation, then output chronologically.
        var lines: [String] = []
        var usedBytes = 0
        for record in records.reversed() {
            let cleaned = redactor.redact(record, mode: privacy)
            let stamp = formatter.string(from: cleaned.timestamp)
            let fn = cleaned.sourceFunction.isEmpty ? "" : " (\(cleaned.sourceFunction))"
            let metaText: String
            if cleaned.metadata.isEmpty {
                metaText = ""
            } else {
                let pairs = cleaned.metadata.keys.sorted().map { "\($0)=\(cleaned.metadata[$0] ?? "")" }
                metaText = " {" + pairs.joined(separator: ", ") + "}"
            }
            let msg = cleaned.message.isEmpty ? "" : ": \(cleaned.message)"
            let line = "[\(stamp)] [\(cleaned.category.rawValue)/\(cleaned.level.rawValue)] \(cleaned.event)\(fn)\(msg)\(metaText)"
            let lineBytes = line.utf8.count + 1
            if usedBytes + lineBytes > maxBytes {
                break
            }
            lines.append(line)
            usedBytes += lineBytes
        }
        return lines.reversed().joined(separator: "\n")
    }

    private static func isLogFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasPrefix(filePrefix) && name.hasSuffix("." + fileExtension)
    }

    private static func dayString(for date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 1970, comps.month ?? 1, comps.day ?? 1)
    }

    private static func extractDayString(from url: URL) -> String? {
        let name = url.lastPathComponent
        guard name.hasPrefix(filePrefix), name.hasSuffix("." + fileExtension) else { return nil }
        let start = name.index(name.startIndex, offsetBy: filePrefix.count)
        let end = name.index(name.endIndex, offsetBy: -(fileExtension.count + 1))
        guard start < end else { return nil }
        return String(name[start..<end])
    }
}
