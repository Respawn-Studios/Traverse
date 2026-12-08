import Foundation

/// Provider-agnostic storage quota summary for consistent footer and inspector
/// presentation across cloud providers (Google Drive, OneDrive, Dropbox, WebDAV,
/// Seafile, Koofr, pCloud, kDrive, etc.).
public struct CloudStorageQuota: Equatable, Hashable, Sendable {
    public let usedBytes: Int64
    public let totalBytes: Int64?
    public let availableBytes: Int64?

    public init?(usedBytes: Int64?, totalBytes: Int64? = nil, availableBytes: Int64? = nil) {
        let clampedUsed = usedBytes.map { max(0, $0) }
        let clampedTotal = totalBytes.flatMap { $0 > 0 ? $0 : nil }
        let clampedAvailable = availableBytes.map { max(0, $0) }

        if let used = clampedUsed {
            self.usedBytes = used
            if let total = clampedTotal {
                self.totalBytes = total
                self.availableBytes = clampedAvailable ?? max(0, total - used)
            } else if let avail = clampedAvailable {
                let (sum, overflow) = used.addingReportingOverflow(avail)
                self.totalBytes = overflow ? nil : (sum > 0 ? sum : nil)
                self.availableBytes = avail
            } else {
                self.totalBytes = nil
                self.availableBytes = nil
            }
        } else if let total = clampedTotal, let avail = clampedAvailable {
            self.usedBytes = max(0, total - avail)
            self.totalBytes = total
            self.availableBytes = avail
        } else {
            return nil
        }
    }

    /// Fraction of total quota used, clamped to `0...1`, or `nil` when total quota is unknown.
    public var usageFraction: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }

    /// True when total quota is known and usage is at or above 90%.
    public var isLowSpace: Bool {
        guard let usageFraction else { return false }
        return usageFraction >= 0.90
    }

    /// Concise, localized human-readable summary suitable for browser status bars and tooltips.
    public var formattedSummary: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        let usedText = formatter.string(fromByteCount: usedBytes)
        if let totalBytes, totalBytes > 0 {
            let totalText = formatter.string(fromByteCount: totalBytes)
            return "\(usedText) of \(totalText) used"
        }
        if let availableBytes {
            let freeText = formatter.string(fromByteCount: availableBytes)
            return "\(usedText) used · \(freeText) free"
        }
        return "\(usedText) used"
    }
}
