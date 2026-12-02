import FileOperations
import Foundation

@_spi(ApplicationOwnership)
public struct GoogleDriveSavedVersion: Identifiable, Sendable {
    public var id: String { metadata.id }
    public var modifiedAt: Date? { GoogleDriveTimestamp.parse(metadata.modifiedTime) }
    public var byteCount: Int? { metadata.byteCount }
    public var isRetained: Bool { metadata.keepForever == true }
    public var isPublished: Bool? { metadata.published }
    public var publishesRevisionsAutomatically: Bool { metadata.published == true && metadata.publishAuto == true }
    public var publishedOutsideOrganization: Bool { metadata.published == true && metadata.publishedOutsideDomain == true }
    public var modifiedBy: String? { metadata.lastModifyingUser?.displayName }
    public let isCurrent: Bool
    public let canViewText: Bool
    public let canDownload: Bool
    public let canKeepForever: Bool
    let metadata: GoogleDriveRevisionMetadata
}

@_spi(ApplicationOwnership)
public enum GoogleDriveVersionRetention: Sendable, Equatable {
    case keptForever
    case unconfirmed
}

@_spi(ApplicationOwnership)
public struct GoogleDriveVersionHistory: Sendable {
    public var fileName: String { file.name }
    public var canCompareCurrentText: Bool { file.currentText != nil }
    public var isWorkspaceHistory: Bool { file.isWorkspaceDocument }
    public var canExportWorkspaceVersion: Bool { file.canExportWorkspaceVersion && !versions.isEmpty }
    public let versions: [GoogleDriveSavedVersion]
    public let hasMoreResults: Bool
    let file: GoogleDriveVersionFile
    let page: UUID
    let session: UUID

    public func canCopyAsNewFile(_ id: String) -> Bool {
        file.canCopyEarlierVersions && versions.contains {
            $0.id == id && file.allowsDownload(from: $0.metadata, through: GoogleDriveLocalUpload.maximumBytes)
        }
    }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveHistoricalText: Sendable {
    public let fileName: String
    public let version: GoogleDriveSavedVersion
    public let contents: TextDocumentValue
}

@_spi(ApplicationOwnership)
public struct GoogleDriveVersionComparison: Sendable {
    public let saved: GoogleDriveHistoricalText
    public let current: TextDocumentValue
}

/// A current provider file observation, separate from a revision's metadata.
/// Both must still match before and after a read of historical bytes.
struct GoogleDriveVersionFile: Equatable, Sendable {
    struct CurrentText: Equatable, Sendable {
        let bytes: Int
        let sha256: String
    }

    let id: String
    let name: String
    let mimeType: String
    let version: String
    let headRevisionID: String?
    let canDownload: Bool
    let canExportWorkspaceVersion: Bool
    let canKeepVersions: Bool
    let canCopyEarlierVersions: Bool
    let currentText: CurrentText?

    var isWorkspaceDocument: Bool { Self.supportsWorkspaceHistory(for: mimeType) }

    static func supportsWorkspaceHistory(for mimeType: String) -> Bool {
        switch mimeType {
        case "application/vnd.google-apps.document", "application/vnd.google-apps.spreadsheet",
             "application/vnd.google-apps.presentation": true
        default: false
        }
    }

    func allowsDownload(from revision: GoogleDriveRevisionMetadata, through maximumBytes: Int) -> Bool {
        guard let headRevisionID, canDownload, revision.id != headRevisionID, revision.keepForever == true,
              revision.mimeType == mimeType, revision.hasMD5,
              let size = revision.byteCount, size <= maximumBytes else { return false }
        return true
    }

    func allowsText(from revision: GoogleDriveRevisionMetadata) -> Bool {
        guard allowsDownload(from: revision, through: GoogleDriveSession.maximumTextBytes) else { return false }
        return mimeType.hasPrefix("text/") || mimeType == "application/json" || mimeType == "application/xml"
    }

    func allowsKeeping(_ revision: GoogleDriveRevisionMetadata) -> Bool {
        canKeepVersions && headRevisionID.map { $0 != revision.id } == true && revision.keepForever == false
            && revision.mimeType == mimeType && revision.byteCount != nil && revision.hasMD5
    }
}

struct GoogleDriveRevisionMetadata: Decodable, Sendable {
    static let fields = "id,mimeType,keepForever,modifiedTime,size,md5Checksum"
    static let storedHistoryFields = fields + ",lastModifyingUser(displayName)"
    static let maximumPageSize = 24
    static let maximumResponse = 32 << 10
    static let workspaceFields = "id,mimeType,modifiedTime,published,publishAuto,publishedOutsideDomain,lastModifyingUser(displayName)"
    static let maximumWorkspacePages = 3
    let id: String
    let mimeType: String?
    let keepForever: Bool?
    let modifiedTime: String?
    let size: String?
    let md5Checksum: String?
    let published: Bool?
    let publishAuto: Bool?
    let publishedOutsideDomain: Bool?
    let lastModifyingUser: User?

    struct User: Decodable, Equatable, Sendable {
        let displayName: String?
        private enum Field: String, CodingKey { case displayName }

        init(from decoder: any Decoder) {
            let values = try? decoder.container(keyedBy: Field.self)
            guard let text = (try? values?.decode(String.self, forKey: .displayName))?.trimmingCharacters(in: .whitespaces),
                  (1...192).contains(text.utf8.count), !text.unicodeScalars.contains(where: {
                      switch $0.properties.generalCategory {
                      case .control, .format, .lineSeparator, .paragraphSeparator: true
                      default: false
                      }
                  }) else { displayName = nil; return }
            displayName = text
        }
    }

    var byteCount: Int? { size.flatMap(Int.init).flatMap { $0 >= 0 ? $0 : nil } }
    var hasMD5: Bool {
        guard let md5Checksum, md5Checksum.utf8.count == 32 else { return false }
        return md5Checksum.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    func matchesRevision(_ other: Self) -> Bool {
        // Display names may change or be omitted between list and single-revision replies.
        id == other.id && mimeType == other.mimeType && keepForever == other.keepForever
            && modifiedTime == other.modifiedTime && size == other.size && md5Checksum == other.md5Checksum
            && published == other.published && publishAuto == other.publishAuto
            && publishedOutsideDomain == other.publishedOutsideDomain
    }

    var retained: Self {
        .init(id: id, mimeType: mimeType, keepForever: true, modifiedTime: modifiedTime, size: size, md5Checksum: md5Checksum,
              published: published, publishAuto: publishAuto, publishedOutsideDomain: publishedOutsideDomain, lastModifyingUser: lastModifyingUser)
    }

    struct Page: Decodable { let revisions: [GoogleDriveRevisionMetadata]?; let nextPageToken: String? }
}

struct GoogleDriveWorkspacePDFExport: Decodable {
    static let fields = "id,mimeType,modifiedTime,exportLinks"
    let id: String
    let mimeType: String?
    let modifiedTime: String?
    let exportLinks: [String: String]?

    func address(for file: GoogleDriveVersionFile, revision: GoogleDriveSavedVersion) -> URL? {
        guard id == revision.id, mimeType == file.mimeType,
              revision.metadata.modifiedTime.map({ $0 == modifiedTime }) != false,
              let link = exportLinks?["application/pdf"] else { return nil }
        return Self.checkedAddress(link, fileID: file.id, mimeType: file.mimeType, revisionID: revision.id)
    }

    /// Keep the official response's exact document and revision binding when
    /// handing off to the browser. The app does not fetch or sign this URL.
    static func checkedAddress(_ link: String, fileID: String, mimeType: String, revisionID: String) -> URL? {
        guard (1...2_048).contains(link.utf8.count), link.utf8.allSatisfy({ (33...126).contains($0) }),
              let parts = URLComponents(string: link), parts.scheme == "https", parts.host == "docs.google.com",
              parts.port == nil, parts.user == nil, parts.password == nil, parts.fragment == nil,
              let query = parts.queryItems else { return nil }
        let area: String
        let legacy: String?
        switch mimeType {
        case "application/vnd.google-apps.document":
            area = "document"; legacy = "/feeds/download/documents/export/Export"
        case "application/vnd.google-apps.spreadsheet":
            area = "spreadsheets"; legacy = "/spreadsheets/export"
        case "application/vnd.google-apps.presentation":
            area = "presentation"; legacy = nil
        default: return nil
        }
        let isLegacy = legacy == parts.percentEncodedPath
        guard isLegacy || parts.percentEncodedPath == "/\(area)/d/\(fileID)/export" else { return nil }
        let required: Set<String> = isLegacy ? ["id", "revision", "exportFormat"] : ["revision", "format"]
        guard Set(query.map(\.name)) == required, query.count == required.count,
              query.first(where: { $0.name == "revision" })?.value == revisionID,
              query.first(where: { $0.name == (isLegacy ? "exportFormat" : "format") })?.value == "pdf",
              !isLegacy || query.first(where: { $0.name == "id" })?.value == fileID else { return nil }
        return parts.url
    }
}

enum GoogleDriveTimestamp {
    static func parse(_ text: String?) -> Date? {
        guard let text, text.utf8.count <= 64 else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text))
            ?? (try? Date.ISO8601FormatStyle().parse(text))
    }
}
