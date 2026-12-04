import CryptoKit
import ExplorerCore
import Foundation

struct WebDAVFolderIntent: PrivateProviderIntent {
    static let maximumParentDepth = 8
    let version: Int
    let id: UUID
    let account: Data
    let parentID: String
    let parentInstanceID: String?
    private let parentPath: [String]?
    let name: String

    private enum CodingKeys: String, CodingKey { case version, id, account, parentID, parentInstanceID, parentPath, name }
    static let maximumBytes = 8_192
    var recordName: String { "folder-" + id.uuidString + ".json" }
    var route: [String] { parentPath ?? [] }

    static func accountBinding(_ client: WebDAVClient, provider: WebDAVProvider) throws -> Data {
        let components = ["Traverse WebDAV folders v1", provider.rawValue,
                          try client.server.endpoint([]).absoluteString, client.userID]
        return Data(SHA256.hash(data: Data(components.joined(separator: "\0").utf8)))
    }

    static func validName(_ name: String) -> Bool {
        (1...255).contains(name.utf8.count) && name == name.trimmingCharacters(in: .whitespacesAndNewlines)
            && WebDAVServer.wireSegment(name) != nil
    }

    static func supportsParent(_ path: [String]) -> Bool {
        path.count <= maximumParentDepth && path.reduce(0, { $0 + $1.utf8.count }) <= 4_096
    }

    static func matchesName(_ first: String, _ second: String) -> Bool {
        first.compare(second, options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")) == .orderedSame
    }

    init(account: Data, parentID: String, parentInstanceID: String?, parentPath: [String], name: String) {
        version = parentPath.isEmpty ? 1 : 2
        id = UUID()
        self.account = account
        self.parentID = parentID
        self.parentInstanceID = parentInstanceID
        self.parentPath = parentPath.isEmpty ? nil : parentPath
        self.name = name
    }

    init(from decoder: any Decoder) throws {
        let record = try decoder.container(keyedBy: CodingKeys.self)
        version = try record.decode(Int.self, forKey: .version)
        id = try record.decode(UUID.self, forKey: .id)
        account = try record.decode(Data.self, forKey: .account)
        parentID = try record.decode(String.self, forKey: .parentID)
        parentInstanceID = try record.decodeIfPresent(String.self, forKey: .parentInstanceID)
        parentPath = try record.decodeIfPresent([String].self, forKey: .parentPath)
        name = try record.decode(String.self, forKey: .name)
    }

    func validate() throws {
        guard account.count == 32, WebDAVResource.validFileID(parentID),
              parentInstanceID.map(WebDAVResource.validFileID) ?? true, Self.validName(name) else {
            throw WebDAVFailure.activityUnavailable
        }
        switch version {
        case 1:
            guard parentPath == nil else { throw WebDAVFailure.activityUnavailable }
        case 2:
            guard let parentPath, parentInstanceID != nil, !parentPath.isEmpty, Self.supportsParent(parentPath),
                  parentPath.allSatisfy({ segment in
                      segment.removingPercentEncoding.flatMap(WebDAVServer.wireSegment) == segment
                  }) else { throw WebDAVFailure.activityUnavailable }
        default: throw WebDAVFailure.activityUnavailable
        }
    }

    // Keep the intended name reserved across either a changed route or a
    // replaced directory at that route until the private record is reviewed.
    func overlaps(_ other: Self) -> Bool {
        guard Self.matchesName(name, other.name) else { return false }
        return route == other.route || (parentID == other.parentID && parentInstanceID == other.parentInstanceID)
    }

    func matchesParent(_ parent: WebDAVResource) -> Bool {
        parent.isFolder && parent.path == route && parent.fileID == parentID && parent.instanceFileID == parentInstanceID
    }
}

struct StandardWebDAVRootIntent: PrivateProviderIntent {
    static let maximumBytes = 4_096
    // Existing v1 folder records keep their original names and namespace.
    static let namespace = PrivateProviderRecords.Namespace(leaf: "custom-webdav-root-folders",
        marker: ".traverse-custom-webdav-root-v1", markerBytes: Data("Traverse Custom WebDAV root folders v1\n".utf8))
    let version: Int
    let id: UUID
    let account: Data
    let rootID: Data
    let name: String
    let bytes: Int?
    let digest: Data?
    var isFile: Bool { version == 2 }
    var recordName: String { (isFile ? "root-file-" : "root-folder-") + id.uuidString + ".json" }

    init(root: StandardWebDAVRootWitness, name: String, contents: Data? = nil) {
        version = contents == nil ? 1 : 2
        id = UUID()
        account = root.account
        rootID = root.resourceID
        self.name = name
        bytes = contents?.count
        digest = contents.map { Data(SHA256.hash(data: $0)) }
    }

    func validate() throws {
        guard account.count == 32, rootID.count == 32, WebDAVFolderIntent.validName(name) else {
            throw WebDAVFailure.activityUnavailable
        }
        switch (version, bytes, digest) {
        case (1, nil, nil): break
        case (2, let size?, let hash?) where (0...WebDAVSession.maximumStandardRootUploadBytes).contains(size)
            && hash.count == 32: break
        default: throw WebDAVFailure.activityUnavailable
        }
    }

    func overlaps(_ other: Self) -> Bool { WebDAVFolderIntent.matchesName(name, other.name) }

    func matchesRoot(_ root: StandardWebDAVRootWitness) -> Bool {
        root.account == account && root.resourceID == rootID
    }

    func matchesContents(_ data: Data) -> Bool {
        data.count == bytes && Data(SHA256.hash(data: data)) == digest
    }
}

@_spi(ApplicationOwnership)
public struct WebDAVFolderReview: Identifiable, Sendable, CustomReflectable {
    enum Record: Sendable {
        case folder(WebDAVFolderIntent)
        case standardRoot(StandardWebDAVRootIntent)
    }
    let record: Record
    public var id: UUID {
        switch record { case .folder(let intent): intent.id; case .standardRoot(let intent): intent.id }
    }
    public var name: String {
        switch record { case .folder(let intent): intent.name; case .standardRoot(let intent): intent.name }
    }
    public var displayName: String {
        guard case .folder(let intent) = record else { return name }
        return (intent.route.compactMap(\.removingPercentEncoding) + [name]).joined(separator: " / ")
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum WebDAVFolderReviewState: Sendable, Equatable {
    case folderVisible, fileVisible, nameVacant, parentNotOpen
}

@_spi(ApplicationOwnership)
public enum WebDAVFolderCreationOutcome: Sendable, Equatable {
    case created
    case createdWithLocalRecord
    case acceptedByServer(localRecordRetained: Bool)
    case nameInUse
    case refusedWithLocalRecord
    case needsReview

    public var canRefreshFolder: Bool {
        switch self {
        case .created, .createdWithLocalRecord, .acceptedByServer: true
        case .nameInUse, .refusedWithLocalRecord, .needsReview: false
        }
    }
}

@_spi(ApplicationOwnership)
public struct WebDAVFolderHistory: Sendable {
    typealias Reservation = ProviderRecordReservation<WebDAVFolderIntent>
    typealias StandardRootReservation = ProviderRecordReservation<StandardWebDAVRootIntent>

    private static let namespace = PrivateProviderRecords.Namespace(leaf: "webdav-folder-records",
        marker: ".traverse-webdav-folder-v1", markerBytes: Data("Traverse WebDAV folder records v1\n".utf8))
    private let records: ProviderIntentJournal<WebDAVFolderIntent, WebDAVFailure>
    private let standardRoots: ProviderIntentJournal<StandardWebDAVRootIntent, WebDAVFailure>

    public init(stateDirectory: URL) {
        records = .init(stateDirectory: stateDirectory, namespace: Self.namespace,
            overlapping: .folderNeedsReview, unavailable: .activityUnavailable)
        standardRoots = .init(stateDirectory: stateDirectory, namespace: StandardWebDAVRootIntent.namespace,
            overlapping: .folderNeedsReview, unavailable: .activityUnavailable)
    }

    func add(_ intent: WebDAVFolderIntent) async throws -> Reservation { try await records.add(intent) }

    func pending(account: Data) async throws -> [WebDAVFolderReview] {
        try await records.pending(account: account, allowingMissingState: false).map { .init(record: .folder($0)) }
    }

    func reserve(_ review: WebDAVFolderReview) async throws -> Reservation {
        guard case .folder(let intent) = review.record else { throw WebDAVFailure.activityUnavailable }
        return try await records.reserve(intent)
    }

    func retire(_ reservation: Reservation) async throws { try await records.retire(reservation) }

    func addStandardRoot(_ intent: StandardWebDAVRootIntent) async throws -> StandardRootReservation {
        guard !intent.isFile else { throw WebDAVFailure.activityUnavailable }
        return try await standardRoots.add(intent)
    }

    func pendingStandardRoots(account: Data) async throws -> [WebDAVFolderReview] {
        try await standardRoots.pending(account: account, allowingMissingState: false)
            .filter { !$0.isFile }.map { .init(record: .standardRoot($0)) }
    }

    func reserveStandardRoot(_ intent: StandardWebDAVRootIntent) async throws -> StandardRootReservation {
        guard !intent.isFile else { throw WebDAVFailure.activityUnavailable }
        return try await standardRoots.reserve(intent)
    }

    func retireStandardRoot(_ reservation: StandardRootReservation) async throws {
        try await standardRoots.retire(reservation)
    }
}
