import Foundation

struct OneDriveVersionMetadata: Codable, Equatable, Sendable {
    let id: String
    let lastModifiedDateTime: String?
    let size: Int64?

    static func validID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id != "." && id != ".." && id.lowercased() != "current"
            && id.utf8.allSatisfy { NativeOAuthPKCE.isUnreserved($0) || $0 == 33 }
    }

    var timestamp: Date? {
        guard let value = lastModifiedDateTime, value.utf8.count <= 64 else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
    }

    func supportsRestore(upTo maximumBytes: Int) -> Bool {
        Self.validID(id) && timestamp != nil
            && size.map { (1...Int64(maximumBytes)).contains($0) } == true
    }
}

/// Identity data is only used for rendering the live version report. The
/// content witness and the existing durable version record remain unchanged.
struct OneDriveListedVersion: Decodable, Sendable {
    let metadata: OneDriveVersionMetadata
    let modifiedBy: String?

    private enum Field: String, CodingKey { case lastModifiedBy }
    private struct Modifier: Decodable {
        struct Account: Decodable { let displayName: String? }
        let user: Account?
    }

    init(from decoder: any Decoder) throws {
        metadata = try OneDriveVersionMetadata(from: decoder)
        let fields = try decoder.container(keyedBy: Field.self)
        let user = (try? fields.decode(Modifier.self, forKey: .lastModifiedBy))?.user
        guard let name = user?.displayName?.trimmingCharacters(in: .whitespaces), (1...192).contains(name.utf8.count),
              !name.unicodeScalars.contains(where: {
                  switch $0.properties.generalCategory {
                  case .control, .format, .lineSeparator, .paragraphSeparator: true
                  default: false
                  }
              }) else { modifiedBy = nil; return }
        modifiedBy = name
    }
}

struct OneDriveVersionRestoration: Codable, Equatable, Sendable {
    enum Contents: String, Codable, Sendable { case storedFile }

    let source: OneDriveItemRevision
    let current: OneDriveVersionMetadata
    let currentSHA256: Data
    let earlier: OneDriveVersionMetadata
    let earlierSHA256: Data
    let contents: Contents?

    var recordVersion: Int { contents == nil ? 15 : 17 }
    var maximumBytes: Int { contents == nil ? OneDriveSession.maximumTextBytes : OneDriveSession.maximumVersionRestoreBytes }

    var isValid: Bool {
        source.isValid && !source.isFolder && current.supportsRestore(upTo: maximumBytes) && earlier.supportsRestore(upTo: maximumBytes)
            && current.id != earlier.id && currentSHA256.count == 32 && earlierSHA256.count == 32
            && currentSHA256 != earlierSHA256
    }
}

@_spi(ApplicationOwnership)
public struct OneDrivePriorVersion: Identifiable, Sendable, CustomReflectable {
    public let id = UUID()
    public let timestamp: Date
    public let modifiedBy: String?
    let metadata: OneDriveVersionMetadata

    public var byteCount: Int64? { metadata.size }
    public var canDownload: Bool { byteCount.map { (0...Int64(OneDriveSession.stagedDownloadSizes.upperBound)).contains($0) } == true }
    public var requiresDownloadStaging: Bool {
        byteCount.map { OneDriveSession.stagedDownloadSizes.contains(Int($0)) } == true
    }
    public var canReadText: Bool { byteCount.map { (0...Int64(OneDriveSession.maximumTextBytes)).contains($0) } == true }
    public var canCopyToNewFile: Bool { byteCount.map { (1...Int64(OneDriveUploadSelection.maximumBytes)).contains($0) } == true }
    public var canRestore: Bool { metadata.supportsRestore(upTo: OneDriveSession.maximumVersionRestoreBytes) }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct OneDriveRevisionHistory: Sendable, CustomReflectable {
    let item: OneDriveItem
    let pageID: UUID
    let currentVersion: OneDriveVersionMetadata
    public let versions: [OneDrivePriorVersion]
    public let isIncomplete: Bool

    public var fileName: String { item.name }
    public var canCompare: Bool { item.canReadText }
    public var canRestore: Bool {
        item.canRestoreEarlierVersion && currentVersion.supportsRestore(upTo: OneDriveSession.maximumVersionRestoreBytes)
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}
