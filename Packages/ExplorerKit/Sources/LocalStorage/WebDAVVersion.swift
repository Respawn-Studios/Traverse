import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public struct WebDAVVersion: Identifiable, Sendable, Equatable, CustomReflectable {
    public let id: String
    public let timestamp: Date
    public let label: String?
    public let byteCount: Int64?
    let etag: String?
    var labelPropertyIsReadable = false

    public var canReadText: Bool { canRead(upTo: WebDAVSession.maximumTextBytes) }
    public var canDownload: Bool { canRead(upTo: WebDAVSession.maximumDownloadBytes) }
    public var canCopyOnServer: Bool { canRead(upTo: CloudUploadGroupReport.maximumFileBytes) }

    func streamTag(for scope: WebDAVUnsharedExport) -> String? {
        guard let etag, canRead(upTo: WebDAVSession.maximumStagedDownloadBytes), !canDownload else { return nil }
        if WebDAVETag(etag)?.isStrong == true { return etag }
        guard scope == .classic, etag == id, !id.isEmpty, id.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return etag
    }

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    func canRead(upTo maximum: Int) -> Bool {
        etag != nil && byteCount.map { (0...Int64(maximum)).contains($0) } == true
    }

    func matchesContents(of current: Self) -> Bool {
        id == current.id && etag != nil && etag == current.etag && byteCount != nil && byteCount == current.byteCount
    }
}

@_spi(ApplicationOwnership)
public struct WebDAVVersionHistory: Sendable, CustomReflectable {
    public let fileName: String
    public let versions: [WebDAVVersion]
    public let isIncomplete: Bool
    public let canCompare: Bool
    let labelBefore: Date?
    let stagedDownloadScope: WebDAVUnsharedExport?
    let itemID: UUID
    let pageID: UUID

    public func canDownload(_ version: WebDAVVersion, stagingAvailable: Bool) -> Bool {
        version.canDownload || stagingAvailable && stagedDownloadScope.flatMap { version.streamTag(for: $0) } != nil
    }

    public func canLabel(_ version: WebDAVVersion) -> Bool {
        !isIncomplete && labelBefore.map { version.timestamp < $0 } == true
            && version.canRead(upTo: .max) && version.labelPropertyIsReadable && versions.contains(version)
    }

    public func canRestoreText(_ version: WebDAVVersion) -> Bool {
        !isIncomplete && canCompare && version.canReadText && versions.contains(version)
    }

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct WebDAVVersionComparison: Sendable {
    public let saved: TextDocumentValue
    public let current: TextDocumentValue
}
