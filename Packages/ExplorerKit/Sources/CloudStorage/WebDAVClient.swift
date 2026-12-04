import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import ExplorerCore
import Foundation

/// The opaque WebDAV validator can guard a read or write only when strong.
struct WebDAVETag: Equatable, Sendable {
    let value: String
    var isStrong: Bool { !value.hasPrefix("W/") }

    init?(_ text: String) {
        let opaque = text.hasPrefix("W/") ? text.dropFirst(2) : text[...]
        guard (2...512).contains(opaque.utf8.count), opaque.first == "\"", opaque.last == "\"",
              opaque.dropFirst().dropLast().utf8.allSatisfy({ $0 == 33 || (35...126).contains($0) }) else {
            return nil
        }
        value = text
    }
}

enum WebDAVFileVersionBinding: Equatable, Sendable { case fileID, pathAndStrongTag }

struct StandardWebDAVRootWitness: Equatable, Sendable {
    let collection: URL
    let principal: String
    let resourceID: Data
    let canBind: Bool

    var account: Data { Self.account(for: principal) }

    static func account(for principal: String) -> Data {
        Data(SHA256.hash(data: Data(("Traverse Custom WebDAV folders v1\0" + principal).utf8)))
    }
}

struct WebDAVResource: Equatable, Sendable {
    let path: [String]
    let isFolder: Bool
    let byteCount: Int64?
    let modifiedAt: Date?
    let etag: WebDAVETag?
    let fileID: String?
    let instanceFileID: String?
    let permissions: String?
    let quotaAvailable: Int64?
    let quotaUsed: Int64?
    let isFavorite: Bool?

    var name: String { path.last?.removingPercentEncoding ?? "" }
    var isIdentifiedUnsharedFolder: Bool {
        isFolder && fileID != nil && instanceFileID != nil && permissions.map { !$0.contains("S") && !$0.contains("M") } == true
    }
    var canExportUnsharedFile: Bool {
        !isFolder && fileID != nil && instanceFileID != nil
            && permissions.map { $0.contains("G") && !$0.contains("S") && !$0.contains("M") } == true
    }
    var canCreateChildFolder: Bool {
        isFolder && fileID != nil && permissions.map { $0.contains("K") && !$0.contains("S") && !$0.contains("M") } == true
    }
    var canCreateChildFile: Bool { isIdentifiedUnsharedFolder && permissions?.contains("C") == true }
    func identifiesUnsharedFile(on provider: WebDAVProvider) -> Bool {
        switch provider {
        case .nextcloud: canExportUnsharedFile
        case .ownCloudServer:
            !isFolder && fileID != nil && instanceFileID != nil
                && permissions.map { !$0.contains("S") && !$0.contains("M") } == true
        default: false
        }
    }
    func canRenameFile(on provider: WebDAVProvider) -> Bool {
        identifiesUnsharedFile(on: provider) && permissions?.contains("N") == true && etag?.isStrong == true
            && byteCount.map { $0 >= 0 } == true
    }

    func canMoveFile(on provider: WebDAVProvider) -> Bool {
        identifiesUnsharedFile(on: provider) && etag?.isStrong == true && byteCount.map { $0 >= 0 } == true
            && permissions.map { $0.contains("V") && $0.contains("D") } == true
    }

    var canEditNextcloudTags: Bool {
        canExportUnsharedFile && nextcloudBrowserFileID != nil && permissions?.contains("W") == true
            && etag?.isStrong == true && byteCount.map { $0 >= 0 } == true
    }

    var canSetFavorite: Bool { fileID != nil && etag?.isStrong == true && isFavorite != nil }
    private var classicNumericFileID: String? {
        guard let fileID, let number = Int64(fileID), number > 0, String(number) == fileID,
              instanceFileID != nil else { return nil }
        return fileID
    }
    var nextcloudBrowserFileID: String? { permissions?.contains("G") == true ? classicNumericFileID : nil }

    func publicLinkFileID(on provider: WebDAVProvider) -> Int64? {
        guard !isFolder else { return nil }
        switch provider {
        case .nextcloud: return nextcloudBrowserFileID.flatMap(Int64.init)
        case .ownCloudServer:
            guard identifiesUnsharedFile(on: provider), permissions?.isEmpty == false, etag?.isStrong == true,
                  byteCount.map({ $0 >= 0 }) == true
            else { return nil }
            return classicNumericFileID.flatMap(Int64.init)
        default: return nil
        }
    }

    var spaceBrowserFileID: String? {
        guard let fileID, fileID == instanceFileID, isFolder || etag?.isStrong == true && byteCount != nil else { return nil }
        let fields = fileID.split(separator: "!", omittingEmptySubsequences: false)
        guard fields.count == 2, !fields[0].isEmpty, let node = UUID(uuidString: String(fields[1])),
              node.uuidString.lowercased() == fields[1] else { return nil }
        return fileID
    }

    static func fileID(_ id: String, belongsToSpace space: String) -> Bool {
        let prefix = space + "!"
        guard id.hasPrefix(prefix), let node = UUID(uuidString: String(id.dropFirst(prefix.count))) else { return false }
        return prefix + node.uuidString.lowercased() == id
    }

    func matchesFavoriteTarget(_ other: Self) -> Bool {
        canSetFavorite && other.canSetFavorite && path == other.path && isFolder == other.isFolder
            && fileID == other.fileID && instanceFileID == other.instanceFileID && etag == other.etag && byteCount == other.byteCount
    }

    static func validFileID(_ id: String) -> Bool {
        (1...192).contains(id.utf8.count) && id.utf8.allSatisfy { (33...126).contains($0) }
    }

    func matchesFolder(_ other: Self) -> Bool {
        matchesCollectionPath(other)
            && fileID != nil && fileID == other.fileID && instanceFileID == other.instanceFileID
    }

    func matchesCollectionPath(_ other: Self) -> Bool { isFolder && other.isFolder && path == other.path }

    func canReadFile(upTo limit: Int, binding: WebDAVFileVersionBinding = .fileID) -> Bool {
        !isFolder && byteCount.map { (0...Int64(limit)).contains($0) } == true
            && (binding == .pathAndStrongTag || fileID != nil) && etag?.isStrong == true
    }

    func matchesFileVersion(_ other: Self, binding: WebDAVFileVersionBinding = .fileID) -> Bool {
        path == other.path && !isFolder && !other.isFolder
            && (binding == .pathAndStrongTag || fileID != nil) && fileID == other.fileID && etag?.isStrong == true && etag == other.etag
            && (instanceFileID == nil || instanceFileID == other.instanceFileID)
            && byteCount != nil && byteCount == other.byteCount
    }

    private var canBrowseClassicVersions: Bool {
        guard !isFolder, classicNumericFileID != nil, etag?.isStrong == true, byteCount != nil, let permissions,
              !permissions.isEmpty else { return false }
        return !permissions.contains("S") && !permissions.contains("M")
    }

    var spaceVersionNodeID: String? {
        guard !isFolder, etag?.isStrong == true, byteCount != nil, let permissions,
              !permissions.contains("S"), !permissions.contains("M"), let fileID, fileID == instanceFileID else { return nil }
        let parts = fileID.split(separator: "!", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, UUID(uuidString: String(parts[1])) != nil else { return nil }
        return String(parts[1])
    }

    func canBrowseVersions(on provider: WebDAVProvider) -> Bool {
        switch provider {
        case .nextcloud: canBrowseClassicVersions && nextcloudBrowserFileID != nil
        case .ownCloudServer: canBrowseClassicVersions && modifiedAt != nil
        case .openCloud: spaceVersionNodeID != nil
        case .ownCloudInfiniteScale: spaceVersionNodeID != nil && permissions.map { $0.contains("R") && !$0.contains("X") } == true
        case .pydioCells, .standard, .koofr, .hetznerStorageBox, .pCloud, .kDrive, .synology, .fastmail: false
        }
    }
}

struct WebDAVListing: Sendable {
    let subject: WebDAVResource
    let children: [WebDAVResource]
    let isIncomplete: Bool
}

struct NextcloudTag: Equatable, Sendable {
    let id: String
    let name: String
    var isAssignable = false

    static func validID(_ id: String) -> Bool {
        guard let number = Int64(id), number > 0 else { return false }
        return String(number) == id
    }
}

private enum WebDAVTagReport: Equatable { case assigned, catalog, relations, definition }

struct NextcloudTrashEntry: Equatable, Sendable {
    let name: String
    let isFolder: Bool
    let byteCount: Int64?
    let deletedAt: Date
    let originalLocation: String?
    let leaf: String
    let fileID: String?
    let instanceID: String?
    let tag: WebDAVETag?

    var browserFileID: String? {
        guard !isFolder, instanceID != nil, let fileID, NextcloudTag.validID(fileID),
              let number = Int64(fileID), number <= 9_007_199_254_740_991 else { return nil }
        return fileID
    }

    var canDownloadCopy: Bool {
        !isFolder && fileID != nil && instanceID != nil
            && byteCount.map { (0...Int64(WebDAVSession.maximumNextcloudTrashCopyBytes)).contains($0) } == true
    }

    var canDownloadStagedCopy: Bool {
        !isFolder && fileID != nil && instanceID != nil
            && byteCount.flatMap(Int.init(exactly:)).map(WebDAVStagedDownloadKind.trashFile.bytes.contains) == true
    }

    var canDownloadFolderCopy: Bool {
        isFolder && fileID != nil && instanceID != nil
            && DownloadTreeManifest.localName(Data(name.utf8)) != nil && !name.contains("\\")
    }

    var formerParent: [String]? {
        formerTrashParent(originalLocation, named: name)
    }
}

struct WebDAVTrashSummary: Sendable {
    let leaf: String
    let name: String
    let isFolder: Bool
    let byteCount: Int64?
    let deletedAt: Date
    let originalLocation: String?
    let ownCloudRestore: OwnCloudTrashFile?

    var formerParent: [String]? { formerTrashParent(originalLocation, named: name) }

    func matchesListedEntry(_ other: Self) -> Bool {
        guard let originalLocation, let otherLocation = other.originalLocation else { return false }
        return leaf.utf8.elementsEqual(other.leaf.utf8) && name.utf8.elementsEqual(other.name.utf8)
            && originalLocation.utf8.elementsEqual(otherLocation.utf8) && deletedAt == other.deletedAt
            && isFolder == other.isFolder && byteCount == other.byteCount
    }
}

private func formerTrashParent(_ originalLocation: String?, named name: String) -> [String]? {
    guard let originalLocation else { return nil }
    let path = originalLocation.hasPrefix("/") ? originalLocation.dropFirst() : originalLocation[...]
    let parts = path.split(separator: "/", omittingEmptySubsequences: false)
    guard let originalName = parts.last, originalName.utf8.elementsEqual(name.utf8) else { return nil }
    let parent = parts.dropLast().compactMap { WebDAVServer.wireSegment(String($0)) }
    return parent.count == parts.count - 1 && WebDAVFolderIntent.supportsParent(parent) ? parent : nil
}

private enum WebDAVTrashSummaryProfile: Equatable {
    case openCloud, ownCloudServer
}

private enum WebDAVVersionProfile: Equatable, Sendable {
    case nextcloud
    case ownCloudServer
    case openCloud(nodeID: String)

    var filtersEarlierRevisions: Bool {
        switch self {
        case .nextcloud, .ownCloudServer: true
        case .openCloud: false
        }
    }
}

private struct WebDAVVersionRoute: Sendable {
    let path: [String]
    let profile: WebDAVVersionProfile

    var properties: String {
        switch profile {
        case .nextcloud: "<nc:version-label/>"
        case .ownCloudServer, .openCloud: "<d:getlastmodified/>"
        }
    }
}

struct WebDAVClient: Sendable {
    private static let nextcloudSearchArbiter = ["remote.php", "dav"]
    private static let maximumSearchResults = 100

    let server: WebDAVServer
    let credential: WebDAVCredential
    let userID: String
    let http: any WebDAVHTTP
    let fileVersionBinding: WebDAVFileVersionBinding
    private let filesRoot: [String]
    var personalSpaceBinding: Data? {
        guard filesRoot.dropLast().last == "spaces" else { return nil }
        return Data(SHA256.hash(data: Data(filesRoot.joined(separator: "/").utf8)))
    }

    func folderDownloadScope(for provider: WebDAVProvider) -> WebDAVUnsharedExport? {
        if provider.usesClassicFileAPIs {
            guard filesRoot == Self.nextcloudSearchArbiter + ["files", userID] else { return nil }
            return provider == .nextcloud ? .classic : .ownCloudServer
        }
        guard spaceDAVBase(for: provider) != nil, let space = spaceIdentity else { return nil }
        return .space(provider: provider, spaceID: space.id, rootID: space.root)
    }

    private func spaceDAVBase(for provider: WebDAVProvider) -> [String]? {
        guard provider.usesPersonalSpace, filesRoot.dropLast().last == "spaces" else { return nil }
        let base = Array(filesRoot.dropLast(2))
        return base == ["dav"] || (provider == .openCloud && base == ["remote.php", "dav"]) ? base : nil
    }

    private var spaceIdentity: (id: String, root: String)? {
        guard filesRoot.dropLast().last == "spaces",
              let id = filesRoot.last?.removingPercentEncoding, !id.contains("!"),
              let suffix = id.split(separator: "$", omittingEmptySubsequences: false).last,
              let uuid = UUID(uuidString: String(suffix)), suffix == uuid.uuidString.lowercased() else { return nil }
        return (id, id + "!" + String(suffix))
    }

    func stagedDownloadScope(for provider: WebDAVProvider) -> WebDAVUnsharedExport? {
        guard fileVersionBinding == .fileID else { return nil }
        return folderDownloadScope(for: provider)
    }

    func projectDownloadScope(for provider: WebDAVProvider, route: PersonalSpaceProjectRoute) -> WebDAVUnsharedExport? {
        guard filesRoot == route.path,
              stagedDownloadScope(for: provider) == .space(provider: provider, spaceID: route.driveID, rootID: route.rootFileID)
        else { return nil }
        return .project(provider: provider, route: route)
    }

    func checkProjectDownloadScope(_ scope: WebDAVUnsharedExport) async throws {
        guard case .project(let provider, let route) = scope else { return }
        guard projectDownloadScope(for: provider, route: route) == scope,
              try await personalSpaceProjects(provider: provider).routes.contains(route) else { throw WebDAVFailure.changed }
        let root = try await inspect([], collection: true)
        guard route.identifiesRoot(root), scope.admitsFolder(root) else { throw WebDAVFailure.changed }
    }

    init(server: WebDAVServer, credential: WebDAVCredential, userID: String, http: any WebDAVHTTP,
         personalSpaceRoot: [String]? = nil, fileVersionBinding: WebDAVFileVersionBinding = .fileID) {
        self.server = server
        self.credential = credential
        self.userID = userID
        self.http = http
        self.fileVersionBinding = fileVersionBinding
        filesRoot = fileVersionBinding == .pathAndStrongTag ? [] : (personalSpaceRoot ?? ["remote.php", "dav", "files", userID])
    }

    private struct Profile: Decodable {
        struct OCS: Decodable {
            struct Metadata: Decodable { let status: String; let statuscode: Int }
            struct User: Decodable { let id: String }
            let meta: Metadata
            let data: User
        }
        let ocs: OCS
    }

    static func connect(to server: WebDAVServer, credential: WebDAVCredential, http: any WebDAVHTTP) async throws -> Self {
        let url = try server.endpoint(["ocs", "v1.php", "cloud", "user"], query: [.init(name: "format", value: "json")])
        var request = URLRequest(url: url)
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try credential.authorize(&request)
        let response = try await http.send(request, reading: [200], limit: 256 << 10)
        guard response.status == 200 else { throw WebDAVFailure.status(response.status) }
        guard let profile = (try? JSONDecoder().decode(Profile.self, from: response.body))?.ocs,
              profile.meta.status == "ok", profile.meta.statuscode == 100,
              let id = WebDAVServer.wireSegment(profile.data.id) else { throw WebDAVFailure.unexpectedReply }
        try Task.checkCancellation()
        return .init(server: server, credential: credential, userID: id, http: http)
    }

    static func connectStandard(to server: WebDAVServer, credential: WebDAVCredential,
                                observingAccount: Bool, http: any WebDAVHTTP) async throws -> Self {
        let sessionOnly = Self(server: server, credential: credential, userID: "", http: http, fileVersionBinding: .pathAndStrongTag)
        guard observingAccount, let binding = try await sessionOnly.standardPrincipal() else { return sessionOnly }
        return .init(server: server, credential: credential, userID: binding, http: http, fileVersionBinding: .pathAndStrongTag)
    }

    func standardPrincipal() async throws -> String? {
        guard fileVersionBinding == .pathAndStrongTag else { throw WebDAVFailure.changed }
        let collection = try server.endpoint([], collection: true)
        var request = URLRequest(url: collection)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = Data("""
            <d:propfind xmlns:d="DAV:"><d:prop><d:current-user-principal/></d:prop></d:propfind>
            """.utf8)
        try credential.authorize(&request)
        let response = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
        if [403, 404, 405, 501].contains(response.status) { return nil }
        guard response.status == 207 else { throw WebDAVFailure.status(response.status) }
        guard let principal = try WebDAVMultistatus.decodeCurrentPrincipal(response.body, on: server) else { return nil }
        return Self.principalBinding(principal, at: collection)
    }

    private static func principalBinding(_ principal: String, at collection: URL) -> String {
        SHA256.hash(data: Data(["Traverse WebDAV current principal v1", collection.absoluteString, principal]
            .joined(separator: "\0").utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func standardRootFolderWitness() async throws -> StandardWebDAVRootWitness? {
        guard fileVersionBinding == .pathAndStrongTag, credential.appCredential != nil else { throw WebDAVFailure.changed }
        let collection = try server.endpoint([], collection: true)
        var request = URLRequest(url: collection, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = Data("""
            <d:propfind xmlns:d="DAV:"><d:prop>
            <d:resourcetype/><d:current-user-principal/><d:resource-id/><d:current-user-privilege-set/>
            </d:prop></d:propfind>
            """.utf8)
        try credential.authorize(&request)
        let response = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
        if [403, 404, 405, 501].contains(response.status) { return nil }
        guard response.status == 207 else { throw WebDAVFailure.status(response.status) }
        guard let properties = try WebDAVMultistatus.decodeStandardRoot(response.body, on: server) else { return nil }
        let principal = Self.principalBinding(properties.principal, at: collection)
        guard userID.isEmpty || userID == principal else { throw WebDAVFailure.reconnectAccountChanged }
        return .init(collection: collection, principal: principal, resourceID: Data(SHA256.hash(data: Data(properties.resourceID.utf8))), canBind: properties.canBind)
    }

    func checkStandardPrincipal() async throws {
        guard fileVersionBinding == .pathAndStrongTag, !userID.isEmpty else { return }
        guard try await standardPrincipal() == userID else { throw WebDAVFailure.reconnectAccountChanged }
    }

    func list(_ folder: [String]) async throws -> WebDAVListing {
        guard let listing = try await properties(of: folder, collection: true, children: true), listing.subject.isFolder else {
            throw WebDAVFailure.changed
        }
        return listing
    }

    func listFavorites() async throws -> WebDAVListing {
        guard fileVersionBinding == .fileID else { throw WebDAVFailure.changed }
        let root = try await inspect([], collection: true)
        guard root.isFolder, root.fileID != nil else { throw WebDAVFailure.changed }
        var request = URLRequest(url: try server.endpoint(filesRoot, collection: true))
        request.httpMethod = "REPORT"
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.favoritesReport.utf8)
        try credential.authorize(&request)
        let response = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumBytes)
        guard response.status == 207 else { throw WebDAVFailure.status(response.status) }
        let result = try WebDAVMultistatus.decodeFavorites(response.body, on: server, filesRoot: filesRoot)
        let after = try await inspect([], collection: true)
        guard root.matchesFolder(after) else { throw WebDAVFailure.changed }
        return .init(subject: after, children: result.rows, isIncomplete: result.isIncomplete)
    }

    func assignedTags() async throws -> (tags: [NextcloudTag], isIncomplete: Bool) {
        try await tagProperties(at: Self.nextcloudSearchArbiter + ["systemtags-assigned"], for: .assigned)
    }

    func editableTags(on target: WebDAVResource, in parent: WebDAVResource) async throws -> [(NextcloudTag, assigned: Bool)] {
        let fileID = try await checkTagFile(target, in: parent)
        let arbiter = Self.nextcloudSearchArbiter
        let catalog = try await tagProperties(at: arbiter + ["systemtags"], for: .catalog)
        let assigned = try await tagProperties(at: arbiter + ["systemtags-relations", "files", fileID], for: .relations)
        guard !catalog.isIncomplete, !assigned.isIncomplete, try await checkTagFile(target, in: parent) == fileID
        else { throw WebDAVFailure.tagsUnavailable }
        let membership = Set(assigned.tags.map(\.id))
        return catalog.tags.filter(\.isAssignable).map { ($0, assigned: membership.contains($0.id)) }
    }

    func changeTag(_ chosen: NextcloudTag, assigned: Bool, on target: WebDAVResource, in parent: WebDAVResource,
                   confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudTagChangeOutcome {
        guard chosen.isAssignable, NextcloudTag.validID(chosen.id), await current() else { throw WebDAVFailure.changed }
        let fileID = try await checkTagFile(target, in: parent)
        let arbiter = Self.nextcloudSearchArbiter
        let definition = try await tagProperties(at: arbiter + ["systemtags", chosen.id], for: .definition)
        guard let tag = definition.tags.first, tag == chosen, tag.name.utf8.elementsEqual(chosen.name.utf8)
        else { throw WebDAVFailure.changed }
        let folder = arbiter + ["systemtags-relations", "files", fileID]
        let before = try await tagProperties(at: folder, for: .relations)
        guard !before.isIncomplete, before.tags.contains(where: { $0.id == chosen.id }) == assigned,
              try await checkTagFile(target, in: parent) == fileID, await current() else { throw WebDAVFailure.changed }
        var request = URLRequest(url: try server.endpoint(folder + [chosen.id]))
        request.httpMethod = assigned ? "DELETE" : "PUT"
        request.setValue("*", forHTTPHeaderField: assigned ? "If-Match" : "If-None-Match")
        try credential.authorize(&request)
        try Task.checkCancellation()
        do {
            let result = try await http.send(request, reading: [], limit: 0)
            if result.status == 412 { return .changed }
            guard result.status == (assigned ? 204 : 201) else { return .needsRefresh }
            let after = try await tagProperties(at: folder, for: .relations)
            guard !after.isIncomplete, after.tags.contains(where: { $0.id == chosen.id }) != assigned else { return .needsRefresh }
            if !assigned, !after.tags.contains(where: { $0 == chosen && $0.name.utf8.elementsEqual(chosen.name.utf8) }) {
                return .needsRefresh
            }
            return try await checkTagFile(target, in: parent) == fileID ? .updated : .needsRefresh
        } catch { return .needsRefresh }
    }

    private func checkTagFile(_ target: WebDAVResource, in parent: WebDAVResource) async throws -> String {
        guard target.canEditNextcloudTags, let fileID = target.nextcloudBrowserFileID, parent.isIdentifiedUnsharedFolder,
              target.path.dropLast().elementsEqual(parent.path) else { throw WebDAVFailure.changed }
        let folder = try await inspect(parent.path, collection: true)
        guard parent.matchesFolder(folder), folder.isIdentifiedUnsharedFolder else { throw WebDAVFailure.changed }
        let file = try await inspect(target.path, collection: false)
        guard target.matchesFileVersion(file), file.canEditNextcloudTags else { throw WebDAVFailure.changed }
        return fileID
    }

    private func tagProperties(at route: [String], for kind: WebDAVTagReport) async throws -> (tags: [NextcloudTag], isIncomplete: Bool) {
        let arbiter = Self.nextcloudSearchArbiter
        guard filesRoot == arbiter + ["files", userID] else { throw WebDAVFailure.tagsUnavailable }
        let collection = kind != .definition
        var request = URLRequest(url: try server.endpoint(route, collection: collection))
        request.httpMethod = "PROPFIND"
        request.setValue(collection ? "1" : "0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        let permissions = kind == .assigned ? "" : "<oc:user-assignable/><oc:can-assign/>"
        request.httpBody = Data("""
            <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns"><d:prop>
            <d:resourcetype/><oc:id/><oc:display-name/><oc:user-visible/>\(permissions)
            </d:prop></d:propfind>
            """.utf8)
        try credential.authorize(&request)
        let reply = try await http.send(request, reading: [207], limit: 256 << 10)
        if [404, 405, 501].contains(reply.status) { throw WebDAVFailure.tagsUnavailable }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        return try WebDAVMultistatus.decodeTags(reply.body, on: server, at: route, kind: kind)
    }

    func taggedFiles(_ tag: NextcloudTag, id: String, instanceID: String) async throws -> WebDAVListing {
        guard NextcloudTag.validID(tag.id), filesRoot == Self.nextcloudSearchArbiter + ["files", userID] else {
            throw WebDAVFailure.tagsUnavailable
        }
        _ = try await inspectSearchFolder([], id: id, instanceID: instanceID)
        guard try await assignedTags().tags.contains(tag) else { throw WebDAVFailure.changed }
        var request = URLRequest(url: try server.endpoint(filesRoot, collection: true))
        request.httpMethod = "REPORT"
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data("""
            <oc:filter-files xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">
            <oc:filter-rules><oc:systemtag>\(tag.id)</oc:systemtag></oc:filter-rules>
            <d:prop>\(Self.listedProperties)<nc:system-tags/></d:prop>
            <d:limit><d:nresults>\(Self.maximumSearchResults + 1)</d:nresults></d:limit></oc:filter-files>
            """.utf8)
        try credential.authorize(&request)
        let reply = try await http.send(request, reading: [207], limit: 1 << 20)
        if [400, 404, 405, 412, 501].contains(reply.status) { throw WebDAVFailure.tagsUnavailable }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        let results = try WebDAVMultistatus.decodeTaggedFiles(reply.body, on: server, filesRoot: filesRoot, tag: tag,
            limit: Self.maximumSearchResults)
        let after = try await inspectSearchFolder([], id: id, instanceID: instanceID)
        return .init(subject: after, children: results.rows, isIncomplete: results.isIncomplete)
    }

    static func filenameQuery(_ text: String) -> String? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard WebDAVServer.validCredential(query, limit: 128),
              !query.unicodeScalars.contains(where: { $0.value == 0xfffe || $0.value == 0xffff }) else { return nil }
        return query
    }

    static func spaceFilenameQuery(_ text: String) -> String? {
        guard let query = filenameQuery(text), !query.contains(where: { "*?\"\\".contains($0) }) else { return nil }
        return query
    }

    func matchesSpaceResource(_ resource: WebDAVResource) -> Bool {
        guard let space = spaceIdentity, let id = resource.spaceBrowserFileID else { return false }
        return resource.path.isEmpty ? id == space.root : WebDAVResource.fileID(id, belongsToSpace: space.id)
    }

    static func supportsSpaceNameSearch(on provider: WebDAVProvider, project: Bool) -> Bool {
        provider == .openCloud || provider == .ownCloudInfiniteScale && !project
    }

    func searchSpaceNames(_ query: String, on provider: WebDAVProvider, id: String, instanceID: String,
                          project: WebDAVUnsharedExport?) async throws -> WebDAVListing {
        guard Self.supportsSpaceNameSearch(on: provider, project: project != nil),
              Self.spaceFilenameQuery(query) == query, spaceDAVBase(for: provider) != nil,
              provider == .openCloud || credential.appCredential != nil,
              let space = spaceIdentity, id == space.root, instanceID == space.root else { throw WebDAVFailure.searchUnavailable }
        if let project {
            guard case .project(.openCloud, _) = project else { throw WebDAVFailure.changed }
            try await checkProjectDownloadScope(project)
        }
        _ = try await inspectSearchFolder([], id: id, instanceID: instanceID)
        let target = try server.endpoint(filesRoot, collection: true)
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "REPORT"
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.setValue("infinity", forHTTPHeaderField: "Depth")
        let value = query.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let limit = Self.maximumSearchResults
        request.httpBody = Data("""
            <oc:search-files xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
              <d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/><oc:fileid/><oc:name/></d:prop>
              <oc:search><oc:pattern>name:&quot;*\(value)*&quot;</oc:pattern><oc:limit>\(limit)</oc:limit></oc:search>
            </oc:search-files>
            """.utf8)
        if provider == .openCloud { try credential.authorizeOpenCloudNameReport(&request, at: target) }
        else { try credential.authorize(&request) }
        let reply = try await http.send(request, reading: [207], limit: 1 << 20)
        if [400, 404, 405, 422, 501].contains(reply.status) { throw WebDAVFailure.searchUnavailable }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        let report = try WebDAVMultistatus.decodeSpaceNameSearch(reply.body, on: server, at: filesRoot, space: space.id)
        let matches = report.rows.filter { $0.name.range(of: query, options: [.caseInsensitive, .literal]) != nil }
        if let project { try await checkProjectDownloadScope(project) }
        let after = try await inspectSearchFolder([], id: id, instanceID: instanceID)
        let partial = Self.isPartialNameReport(reply.contentRange, rowCount: report.rows.count, limit: limit)
        return .init(subject: after, children: Array(matches.prefix(limit)),
            isIncomplete: report.isIncomplete || partial || matches.count != report.rows.count)
    }

    private static func isPartialNameReport(_ range: String?, rowCount: Int, limit: Int) -> Bool {
        if rowCount >= limit { return true }
        guard let range else { return false }
        let prefix = "rows 0-\(rowCount - 1)/"
        guard rowCount > 0, range.hasPrefix(prefix), let total = Int(range.dropFirst(prefix.count)), total >= rowCount else { return true }
        return total > rowCount
    }

    func inspectSearchFolder(_ folder: [String], id: String, instanceID: String) async throws -> WebDAVResource {
        let observed = try await inspect(folder, collection: true)
        guard observed.isFolder, observed.fileID == id, observed.instanceFileID == instanceID else {
            throw WebDAVFailure.changed
        }
        return observed
    }

    func searchOwnCloudNames(_ query: String, id: String, instanceID: String) async throws -> WebDAVListing {
        guard Self.filenameQuery(query) == query, credential.appCredential != nil,
              !userID.isEmpty, filesRoot == Self.nextcloudSearchArbiter + ["files", userID]
        else { throw WebDAVFailure.searchUnavailable }
        func checkedRoot() async throws -> WebDAVResource {
            let root = try await inspectSearchFolder([], id: id, instanceID: instanceID)
            guard root.isIdentifiedUnsharedFolder else { throw WebDAVFailure.changed }
            return root
        }
        _ = try await checkedRoot()
        let limit = Self.maximumSearchResults
        let literal = query.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        var request = URLRequest(url: try server.endpoint(filesRoot, collection: true), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "REPORT"
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data("""
            <oc:search-files xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
              \(Self.listedProperties)
              <oc:search><oc:pattern>\(literal)</oc:pattern><oc:limit>\(limit)</oc:limit></oc:search>
            </oc:search-files>
            """.utf8)
        try credential.authorize(&request)
        let reply = try await http.send(request, reading: [207], limit: 1 << 20)
        if [400, 404, 405, 422, 501].contains(reply.status) { throw WebDAVFailure.searchUnavailable }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        let report = try WebDAVMultistatus.decodeSearch(reply.body, on: server, at: filesRoot, rootDepth: filesRoot.count,
            arbiter: filesRoot, limit: limit)
        let scope = WebDAVUnsharedExport.ownCloudServer
        let matches = report.rows.filter {
            ($0.isFolder ? scope.admitsFolder($0) : scope.admitsFile($0))
                && $0.name.range(of: query, options: [.caseInsensitive, .literal]) != nil
        }
        guard Set(matches.compactMap(\.fileID)).count == matches.count,
              Set(matches.compactMap(\.instanceFileID)).count == matches.count else { throw WebDAVFailure.unexpectedReply }
        let after = try await checkedRoot()
        let partial = Self.isPartialNameReport(reply.contentRange, rowCount: report.rows.count, limit: limit)
        return .init(subject: after, children: Array(matches.prefix(limit)),
            isIncomplete: report.isIncomplete || partial || matches.count != report.rows.count)
    }

    enum NextcloudSearch: Sendable { case filename(String), recentFiles }

    func searchNextcloud(_ search: NextcloudSearch, in folder: [String], id: String, instanceID: String) async throws -> WebDAVListing {
        let arbiter = Self.nextcloudSearchArbiter
        guard filesRoot == arbiter + ["files", userID] else { throw WebDAVFailure.searchUnavailable }
        if case .filename(let query) = search, Self.filenameQuery(query) != query {
            throw WebDAVFailure.searchUnavailable
        }
        _ = try await inspectSearchFolder(folder, id: id, instanceID: instanceID)
        let route = filesRoot + folder
        var request = URLRequest(url: try server.endpoint(arbiter, collection: true))
        request.httpMethod = "SEARCH"
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.nextcloudSearchRequest(search, scope: "/" + route.dropFirst(arbiter.count).joined(separator: "/")).utf8)
        try credential.authorize(&request)
        let reply = try await http.send(request, reading: [207], limit: 1 << 20)
        if [400, 404, 405, 422, 501].contains(reply.status) { throw WebDAVFailure.searchUnavailable }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        let report = try WebDAVMultistatus.decodeSearch(reply.body, on: server, at: route, rootDepth: filesRoot.count,
            arbiter: arbiter, limit: Self.maximumSearchResults)
        let matches: [WebDAVResource]
        switch search {
        case .filename(let query):
            matches = report.rows.filter { $0.name.range(of: query, options: [.caseInsensitive, .literal]) != nil }
        case .recentFiles:
            matches = report.rows.filter { !$0.isFolder && $0.modifiedAt != nil && $0.fileID != nil && $0.instanceFileID != nil }
            let dates = matches.compactMap(\.modifiedAt)
            guard zip(dates, dates.dropFirst()).allSatisfy({ $0.0 >= $0.1 }) else { throw WebDAVFailure.unexpectedReply }
        }
        let after = try await inspectSearchFolder(folder, id: id, instanceID: instanceID)
        return .init(subject: after, children: Array(matches.prefix(Self.maximumSearchResults)),
            isIncomplete: report.isIncomplete || matches.count != report.rows.count)
    }

    private static func nextcloudSearchRequest(_ search: NextcloudSearch, scope: String) -> String {
        let predicate: String, sort: String
        switch search {
        case .filename(let query):
            var literal = "%"
            for scalar in query.unicodeScalars {
                switch scalar {
                case "%", "_", "\\": literal += "\\"; literal.unicodeScalars.append(scalar)
                case "&": literal += "&amp;"
                case "<": literal += "&lt;"
                case ">": literal += "&gt;"
                default: literal.unicodeScalars.append(scalar)
                }
            }
            literal += "%"
            predicate = "<d:like><d:prop><d:displayname/></d:prop><d:literal>\(literal)</d:literal></d:like>"
            sort = "<d:prop><d:displayname/></d:prop><d:ascending/>"
        case .recentFiles:
            predicate = "<d:not><d:is-collection/></d:not>"
            sort = "<d:prop><d:getlastmodified/></d:prop><d:descending/>"
        }
        return """
            <?xml version="1.0" encoding="utf-8"?>
            <d:searchrequest xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
              <d:basicsearch>
                <d:select>\(listedProperties)</d:select>
                <d:from><d:scope><d:href>\(scope)</d:href><d:depth>infinity</d:depth></d:scope></d:from>
                <d:where>\(predicate)</d:where>
                <d:orderby><d:order>\(sort)</d:order></d:orderby>
                <d:limit><d:nresults>\(maximumSearchResults + 1)</d:nresults></d:limit>
              </d:basicsearch>
            </d:searchrequest>
            """
    }

    func listTrash() async throws -> (rows: [NextcloudTrashEntry], isIncomplete: Bool) {
        let path = nextcloudTrashRoot
        let reply = try await trashProperties(at: path, includesChildren: true)
        if reply.status == 404 || reply.status == 405 { throw WebDAVFailure.trashUnavailable }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        return try WebDAVMultistatus.decodeTrash(reply.body, on: server, at: path)
    }

    func listSpaceTrash(on provider: WebDAVProvider) async throws -> (rows: [WebDAVTrashSummary], isIncomplete: Bool) {
        guard fileVersionBinding == .fileID, let base = spaceDAVBase(for: provider), let space = spaceIdentity,
              let encodedID = filesRoot.last else {
            throw WebDAVFailure.trashUnavailable
        }
        func validateSpace() async throws {
            let root = try await inspect([], collection: true)
            guard root.isFolder, root.path.isEmpty, root.fileID == space.root, root.instanceFileID == space.root else {
                throw WebDAVFailure.changed
            }
        }
        try await validateSpace()
        let path = base + ["spaces", "trash-bin", encodedID]
        let reply = try await trashProperties(at: path, includesChildren: true, payload: Self.openCloudTrashProperties)
        if [403, 404, 405].contains(reply.status) { throw WebDAVFailure.trashUnavailable }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        let report = try WebDAVMultistatus.decodeTrashSummary(reply.body, on: server, at: path, profile: .openCloud)
        try await validateSpace()
        return report
    }

    func listOwnCloudTrash() async throws -> (rows: [WebDAVTrashSummary], isIncomplete: Bool) {
        let dav = ["remote.php", "dav"]
        guard filesRoot == dav + ["files", userID], fileVersionBinding == .fileID else {
            throw WebDAVFailure.trashUnavailable
        }
        let before = try await inspect([], collection: true)
        guard before.path.isEmpty, before.isIdentifiedUnsharedFolder else { throw WebDAVFailure.changed }
        let path = dav + ["trash-bin", userID]
        let reply = try await trashProperties(at: path, includesChildren: true, payload: Self.ownCloudTrashProperties)
        if [403, 404, 405].contains(reply.status) { throw WebDAVFailure.trashUnavailable }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        let report = try WebDAVMultistatus.decodeTrashSummary(reply.body, on: server, at: path, profile: .ownCloudServer)
        let after = try await inspect([], collection: true)
        guard before.matchesFolder(after), after.isIdentifiedUnsharedFolder else { throw WebDAVFailure.changed }
        return report
    }

    func restoreOwnCloudTrashFile(_ file: OwnCloudTrashFile, to destination: [String]) async throws -> WebDAVHTTPResponse {
        let dav = ["remote.php", "dav"]
        guard fileVersionBinding == .fileID, filesRoot == dav + ["files", userID], OwnCloudTrashFile.validLeaf(file.leaf),
              file.tag.isStrong, WebDAVFolderIntent.supportsParent(file.parent), destination.dropLast().elementsEqual(file.parent),
              let child = destination.last, child.removingPercentEncoding.flatMap(WebDAVServer.wireSegment) == child
        else { throw WebDAVFailure.changed }
        let source = dav + ["trash-bin", userID, file.leaf]
        var request = URLRequest(url: try server.endpoint(source))
        request.httpMethod = "MOVE"
        request.setValue(try server.endpoint(filesRoot + destination).absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("F", forHTTPHeaderField: "Overwrite")
        request.setValue(file.tag.value, forHTTPHeaderField: "If-Match")
        try credential.authorize(&request)
        try Task.checkCancellation()
        return try await http.send(request, reading: [], limit: 0)
    }

    func readTrashCopy(_ selected: NextcloudTrashEntry,
                       confirming current: @MainActor @Sendable () -> Bool) async throws -> Data {
        guard selected.canDownloadCopy, let size = selected.byteCount else { throw WebDAVFailure.unsupportedFile }
        let path = nextcloudTrashRoot + [selected.leaf]
        return try await readCheckedTrashRepresentation(path, byteCount: size, tag: selected.tag) {
            guard await current() else { throw WebDAVFailure.changed }
            try await checkNextcloudTrashItem(selected)
            guard await current() else { throw WebDAVFailure.changed }
        }
    }

    func receiveStagedTrashCopy(_ selected: NextcloudTrashEntry, into spool: ProviderTransferSpool,
        whileCurrent current: @escaping @MainActor @Sendable () -> Bool,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?) async throws -> ProviderStagedTransferBody {
        guard selected.canDownloadStagedCopy, let size = selected.byteCount.flatMap(Int.init(exactly:)) else {
            throw WebDAVFailure.unsupportedFile
        }
        let tag = selected.tag.flatMap { $0.isStrong ? $0.value : nil }
        let request = try trashReadRequest(nextcloudTrashRoot + [selected.leaf], strongTag: tag)
        return try await receiveCheckedRepresentation(request, length: size, tag: tag, into: spool,
            whileCurrent: current, receivedBytes: receivedBytes) {
            guard await current() else { throw WebDAVFailure.changed }
            try await checkNextcloudTrashItem(selected)
            guard await current() else { throw WebDAVFailure.changed }
        }
    }

    private var nextcloudTrashRoot: [String] { ["remote.php", "dav", "trashbin", userID, "trash"] }

    func checkNextcloudTrashItem(_ selected: NextcloudTrashEntry) async throws {
        let path = nextcloudTrashRoot + [selected.leaf]
        let reply = try await trashProperties(at: path, includesChildren: false)
        guard reply.status == 207, try WebDAVMultistatus.decodeTrashItem(reply.body, on: server, at: path) == selected else {
            throw WebDAVFailure.changed
        }
    }

    func nextcloudTrashTree(_ relative: [String], includesChildren: Bool) async throws -> NextcloudTrashTreeListing {
        let root = nextcloudTrashRoot
        let path = root + relative
        let reply = try await trashProperties(at: path, includesChildren: includesChildren)
        guard reply.status == 207 else { throw WebDAVFailure.changed }
        return try WebDAVMultistatus.decodeTrashTree(reply.body, on: server, at: path, rootDepth: root.count,
            includesChildren: includesChildren)
    }

    func readNextcloudTrashTreeFile(_ file: NextcloudTrashTreeEntry, in root: NextcloudTrashEntry,
        confirming current: @MainActor @Sendable () -> Bool) async throws -> Data {
        guard root.canDownloadFolderCopy, file.path.count > 1, file.path.first == root.leaf,
              !file.isFolder, let size = file.byteCount, (0...Int64(WebDAVSession.maximumNextcloudTrashCopyBytes)).contains(size)
        else { throw WebDAVFailure.unsupportedFile }
        return try await readCheckedTrashRepresentation(nextcloudTrashRoot + file.path, byteCount: size,
            tag: file.version.flatMap(WebDAVETag.init)) {
                guard await current() else { throw WebDAVFailure.changed }
                try await checkNextcloudTrashItem(root)
                let observed = try await nextcloudTrashTree(file.path, includesChildren: false)
                guard observed.root == file, await current() else { throw WebDAVFailure.changed }
            }
    }

    private func readCheckedTrashRepresentation(_ path: [String], byteCount size: Int64, tag: WebDAVETag?,
        checking check: () async throws -> Void) async throws -> Data {
        let tag = tag.flatMap { $0.isStrong ? $0.value : nil }
        let request = try trashReadRequest(path, strongTag: tag)
        func read() async throws -> Data {
            let response = try await http.send(request, reading: [200], limit: Int(size))
            guard response.status == 200 else { throw WebDAVFailure.status(response.status) }
            guard response.body.count == size, response.contentRange == nil,
                  response.encoding.map({ $0.lowercased() == "identity" }) != false,
                  tag.map({ response.etag == $0 }) != false else { throw WebDAVFailure.changed }
            return response.body
        }
        try await check()
        let first = try await read()
        try await check()
        // Stock Trash can report an unquoted tag. Two exact checked reads
        // still establish a coherent local copy of the selected Trash entry.
        if tag == nil {
            guard try await read() == first else { throw WebDAVFailure.changed }
            try await check()
        }
        return first
    }

    private func trashReadRequest(_ path: [String], strongTag: String?) throws -> URLRequest {
        var request = URLRequest(url: try server.endpoint(path))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue(strongTag, forHTTPHeaderField: "If-Match")
        try credential.authorize(&request)
        return request
    }

    private func trashProperties(at path: [String], includesChildren: Bool,
                                 payload: String = WebDAVClient.trashProperties) async throws -> WebDAVHTTPResponse {
        var request = URLRequest(url: try server.endpoint(path, collection: includesChildren))
        request.httpMethod = "PROPFIND"
        request.setValue(includesChildren ? "1" : "0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data(payload.utf8)
        try credential.authorize(&request)
        return try await http.send(request, reading: [207],
            limit: includesChildren ? WebDAVMultistatus.maximumBytes : WebDAVMultistatus.maximumPropertyReplyBytes)
    }

    func setFavorite(_ enabled: Bool, on target: WebDAVResource,
                     confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFavoriteOutcome {
        guard fileVersionBinding == .fileID else { throw WebDAVFailure.changed }
        guard let starting = target.isFavorite, starting != enabled, let tag = target.etag, tag.isStrong else {
            throw WebDAVFailure.changed
        }
        let before = try await inspect(target.path, collection: target.isFolder)
        guard target.matchesFavoriteTarget(before), before.isFavorite == starting else { throw WebDAVFailure.changed }
        let route = filesRoot + target.path
        var request = URLRequest(url: try server.endpoint(route, collection: target.isFolder))
        request.httpMethod = "PROPPATCH"
        request.setValue(tag.value, forHTTPHeaderField: "If-Match")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.favoriteUpdate(enabled).utf8)
        try credential.authorize(&request)
        guard await current() else { throw WebDAVFailure.changed }
        try Task.checkCancellation()
        do {
            let reply = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
            if reply.status == 412 { return .changed }
            guard reply.status == 207 else { return .needsRefresh }
            try WebDAVMultistatus.checkFavoriteUpdate(reply.body, on: server, at: route, rootDepth: filesRoot.count)
            let after = try await inspect(target.path, collection: target.isFolder)
            return target.matchesFavoriteTarget(after) && after.isFavorite == enabled ? .updated : .needsRefresh
        } catch {
            return .needsRefresh
        }
    }

    func nextcloudBrowserAddress(for target: WebDAVResource, requiringFavorite: Bool) async throws -> URL {
        guard let fileID = target.nextcloudBrowserFileID else { throw WebDAVFailure.changed }
        let observed = try await inspect(target.path, collection: target.isFolder)
        guard observed.path == target.path, observed.isFolder == target.isFolder,
              observed.nextcloudBrowserFileID == fileID, observed.instanceFileID == target.instanceFileID,
              !requiringFavorite || observed.isFavorite == true else { throw WebDAVFailure.changed }
        return try server.endpoint(["index.php", "f", fileID])
    }

    func nextcloudTrashBrowserAddress(highlighting target: NextcloudTrashEntry? = nil) async throws -> URL {
        let route = ["index.php", "apps", "files", "trashbin"]
        guard let target else { return try server.endpoint(route) }
        guard let id = target.browserFileID else { throw WebDAVFailure.changed }
        try await checkNextcloudTrashItem(target)
        return try server.endpoint(route + [id])
    }

    func personalSpaceBrowserAddress(for target: WebDAVResource, in parent: WebDAVResource, provider: WebDAVProvider,
                                     project: WebDAVUnsharedExport?) async throws -> URL {
        guard spaceDAVBase(for: provider) != nil, let space = spaceIdentity,
              let fileID = target.spaceBrowserFileID, let parentID = parent.spaceBrowserFileID,
              fileID.hasPrefix(space.id + "!"), parentID.hasPrefix(space.id + "!"),
              parent.isFolder, target.path.count <= 32,
              target.path.isEmpty ? fileID == space.root : true,
              parent.path.isEmpty ? parentID == space.root : true,
              target == parent || target.path.dropLast().elementsEqual(parent.path),
              let wireID = WebDAVServer.wireSegment(fileID) else { throw WebDAVFailure.changed }
        if let project {
            guard case .project = project, project.admitsFolder(parent),
                  target.isFolder ? project.admitsFolder(target) : project.admitsFile(target) else { throw WebDAVFailure.changed }
        }
        func recheckLocation() async throws {
            if let project {
                try await checkProjectDownloadScope(project)
                if parent.path.isEmpty { return }
            }
            if project != nil || target.path != parent.path {
                let current = try await inspect(parent.path, collection: true)
                guard parent.matchesFolder(current), project?.admitsFolder(current) != false else { throw WebDAVFailure.changed }
            }
        }
        let route = ["f", wireID]
        try await recheckLocation()
        let (observed, reportedLink) = try await spaceBrowserLinkResource(at: filesRoot + target.path,
            rootDepth: filesRoot.count, isFolder: target.isFolder)
        guard (target.isFolder ? target.matchesFolder(observed) : target.matchesFileVersion(observed)),
              observed.spaceBrowserFileID == fileID else { throw WebDAVFailure.changed }
        if let project {
            guard observed.isFolder ? project.admitsFolder(observed) : project.admitsFile(observed) else { throw WebDAVFailure.changed }
        }
        try checkSpaceBrowserLink(reportedLink, route: route)
        try await recheckLocation()
        try Task.checkCancellation()
        return try server.endpoint(route)
    }

    func openCloudIncomingShareAddress(_ binding: OpenCloudIncomingShares.Item.Binding,
        confirming current: @MainActor @Sendable () -> Bool) async throws -> URL {
        guard let base = spaceDAVBase(for: .openCloud), let wireID = WebDAVServer.wireSegment(binding.file) else {
            throw WebDAVFailure.sharingUnavailable
        }
        func verifyShare() async throws {
            guard await current(), try await openCloudIncomingShares().items.contains(where: { $0.binding == binding })
            else { throw WebDAVFailure.changed }
        }
        try await verifyShare()
        guard await current() else { throw WebDAVFailure.changed }
        let mount = base + ["spaces", wireID]
        let (observed, reportedLink) = try await spaceBrowserLinkResource(at: mount, rootDepth: mount.count, isFolder: binding.isFolder)
        guard binding.matchesMount(observed) else { throw WebDAVFailure.changed }
        let route = ["f", wireID]
        try checkSpaceBrowserLink(reportedLink, route: route)
        try await verifyShare()
        try Task.checkCancellation()
        guard await current() else { throw WebDAVFailure.changed }
        return try server.endpoint(route)
    }

    private func spaceBrowserLinkResource(at path: [String], rootDepth: Int, isFolder: Bool) async throws -> (WebDAVResource, String) {
        var request = URLRequest(url: try server.endpoint(path, collection: isFolder), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = Data(Self.properties.replacingOccurrences(of: "</d:prop>", with: "<oc:privatelink/></d:prop>").utf8)
        try credential.authorize(&request)
        let reply = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        return try WebDAVMultistatus.decodeSpaceBrowserLink(reply.body, on: server, at: path, rootDepth: rootDepth)
    }

    private func checkSpaceBrowserLink(_ reportedLink: String, route: [String]) throws {
        _ = try server.flowURL(reportedLink, permitsQuery: false)
        guard try server.hrefPath(reportedLink) == route else { throw WebDAVFailure.unexpectedReply }
    }

    func inspect(_ item: [String], collection: Bool) async throws -> WebDAVResource {
        guard let listing = try await properties(of: item, collection: collection, children: false) else {
            throw WebDAVFailure.changed
        }
        return listing.subject
    }

    func inspectIfPresent(_ item: [String]) async throws -> WebDAVResource? {
        try await properties(of: item, collection: false, children: false, allowsMissing: true)?.subject
    }

    func inspectStorage(_ folder: [String]) async throws -> WebDAVResource {
        guard let listing = try await properties(of: folder, collection: true, children: false, includesQuota: true) else {
            throw WebDAVFailure.changed
        }
        return listing.subject
    }

    func inspectNextcloudSharing(_ selected: WebDAVResource) async throws -> NextcloudSharingDetails {
        let initial = try await nextcloudSharingProperties(for: selected)
        guard initial.location == .account, initial.kinds?.isEmpty == false,
              selected.permissions.map({ !$0.contains("S") && !$0.contains("M") }) == true,
              let fileID = selected.nextcloudBrowserFileID.flatMap(Int64.init) else { return initial }
        let shares = try await nextcloudAccountShares(for: selected, fileID: fileID)
        var fresh = try await nextcloudSharingProperties(for: selected)
        guard fresh.location == .account else { throw WebDAVFailure.changed }
        fresh.accountShares = fresh.kinds == initial.kinds ? shares : .unavailable
        return fresh
    }

    func nextcloudComments(for selected: WebDAVResource, in parent: WebDAVResource,
                           confirming current: @MainActor @Sendable () -> Bool) async throws -> NextcloudComments {
        guard let fileID = nextcloudFileReportID(for: selected, in: parent) else { throw WebDAVFailure.commentsUnavailable }
        try await checkNextcloudFileReportSource(selected, in: parent, fileID: fileID)
        let path = Self.nextcloudSearchArbiter + ["comments", "files", fileID]
        var request = URLRequest(url: try server.endpoint(path), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "REPORT"
        request.httpBody = NextcloudComments.requestBody
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        try credential.authorize(&request)
        guard await current() else { throw WebDAVFailure.changed }
        try Task.checkCancellation()
        let response = try await http.send(request, reading: [207], limit: NextcloudComments.maximumBytes)
        if [404, 405, 501].contains(response.status) { throw WebDAVFailure.commentsUnavailable }
        guard response.status == 207 else { throw WebDAVFailure.status(response.status) }
        let report = try NextcloudComments.decode(response.body, on: server, route: path, fileID: fileID)
        try await checkNextcloudFileReportSource(selected, in: parent, fileID: fileID)
        return report
    }

    func nextcloudItemActivity(for selected: WebDAVResource, in parent: WebDAVResource,
                               confirming current: @MainActor @Sendable () -> Bool) async throws -> NextcloudItemActivity {
        guard let fileID = nextcloudFileReportID(for: selected, in: parent) else { throw WebDAVFailure.itemActivityUnavailable }
        guard await current() else { throw WebDAVFailure.changed }
        try await checkNextcloudFileReportSource(selected, in: parent, fileID: fileID)
        let route = ["ocs", "v2.php", "apps", "activity", "api", "v2", "activity", "filter"]
        let query: [URLQueryItem] = [.init(name: "format", value: "json"), .init(name: "object_type", value: "files"),
            .init(name: "object_id", value: fileID), .init(name: "limit", value: String(NextcloudItemActivity.maximumEvents)),
            .init(name: "sort", value: "desc")]
        var request = URLRequest(url: try server.endpoint(route, query: query), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        try credential.authorize(&request)
        guard await current() else { throw WebDAVFailure.changed }
        try Task.checkCancellation()
        let reply = try await http.send(request, reading: [200, 204], limit: NextcloudItemActivity.maximumBytes)
        let report: NextcloudItemActivity = switch reply.status {
        case 200: try .decode(reply.body, for: fileID)
        case 204 where reply.body.isEmpty: .init(events: [], isPartial: false)
        case 404, 405, 501: throw WebDAVFailure.itemActivityUnavailable
        default: throw WebDAVFailure.status(reply.status)
        }
        try await checkNextcloudFileReportSource(selected, in: parent, fileID: fileID)
        guard await current() else { throw WebDAVFailure.changed }
        return report
    }

    private func nextcloudFileReportID(for selected: WebDAVResource, in parent: WebDAVResource) -> String? {
        guard fileVersionBinding == .fileID, filesRoot == Self.nextcloudSearchArbiter + ["files", userID],
              !selected.isFolder, selected.path.dropLast().elementsEqual(parent.path) else { return nil }
        return selected.nextcloudBrowserFileID
    }

    func postNextcloudComment(_ message: String, for selected: WebDAVResource, in parent: WebDAVResource,
        confirming submit: @MainActor @Sendable () -> Bool) async throws -> NextcloudComments.PostOutcome {
        guard NextcloudComments.acceptsPost(message), let fileID = nextcloudFileReportID(for: selected, in: parent),
              let actor = userID.removingPercentEncoding else { throw WebDAVFailure.commentsUnavailable }
        try await checkNextcloudFileReportSource(selected, in: parent, fileID: fileID)
        let route = Self.nextcloudSearchArbiter + ["comments", "files", fileID]
        var request = URLRequest(url: try server.endpoint(route), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "POST"
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(NextcloudComments.Draft(message: message))
        try credential.authorize(&request)
        try Task.checkCancellation()
        guard await submit() else { throw WebDAVFailure.changed }
        try Task.checkCancellation()
        let posted: WebDAVHTTPResponse
        do {
            posted = try await http.send(request, reading: [201], limit: 0)
        } catch {
            return .unconfirmed
        }
        if [400, 401, 403, 404, 405, 415, 422].contains(posted.status) { throw WebDAVFailure.status(posted.status) }
        guard posted.status == 201, posted.body.isEmpty, let location = posted.contentLocation,
              let path = try? server.hrefPath(location), path.dropLast().elementsEqual(route),
              let commentID = path.last, NextcloudTag.validID(commentID) else { return .unconfirmed }
        do {
            var verification = URLRequest(url: try server.endpoint(route + [commentID]), cachePolicy: .reloadIgnoringLocalCacheData)
            verification.httpMethod = "PROPFIND"
            verification.setValue("0", forHTTPHeaderField: "Depth")
            verification.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
            verification.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            verification.httpBody = NextcloudComments.postVerificationBody
            try credential.authorize(&verification)
            try Task.checkCancellation()
            let reply = try await http.send(verification, reading: [207], limit: 16 << 10)
            guard reply.status == 207 else { return .unconfirmed }
            try NextcloudComments.confirmPost(reply.body, on: server, route: route, fileID: fileID, commentID: commentID,
                actor: actor, message: message)
            try await checkNextcloudFileReportSource(selected, in: parent, fileID: fileID)
            return .confirmed
        } catch {
            return .unconfirmed
        }
    }

    private func checkNextcloudFileReportSource(_ selected: WebDAVResource, in parent: WebDAVResource, fileID: String) async throws {
        let container = try await inspect(parent.path, collection: true)
        guard parent.matchesFolder(container) else { throw WebDAVFailure.changed }
        let file = try await inspect(selected.path, collection: false)
        guard selected.matchesFileVersion(file), file.nextcloudBrowserFileID == fileID else { throw WebDAVFailure.changed }
    }

    func classicIncomingShares(on page: UUID, provider: WebDAVProvider) async throws -> ClassicIncomingShares {
        let rows = try await classicIncomingShareRows(on: provider)
        var items: [ClassicIncomingShares.Item] = [], shares = Set<Int64>(), targets = Set<[String]>()
        for row in rows {
            try Task.checkCancellation()
            guard let binding = row.binding(for: userID, on: provider) else { continue }
            guard shares.insert(binding.share).inserted, targets.insert(binding.path).inserted else { throw WebDAVFailure.unexpectedReply }
            items.append(.init(binding: binding))
        }
        items.sort { ($0.name, $0.containingFolder) < ($1.name, $1.containingFolder) }
        return .init(items: Array(items.prefix(100)), isIncomplete: items.count != rows.count || items.count > 100,
            page: page, provider: provider)
    }

    func listClassicIncomingMount(_ share: ClassicIncomingShares.Item.Binding,
                                   confirming current: @MainActor @Sendable () -> Bool) async throws
        -> (listing: WebDAVListing, member: WebDAVResource) {
        func requireShared() async throws {
            guard await current() else { throw WebDAVFailure.changed }
            // ownCloud's detail endpoint omits the acceptance state. Use its
            // accepted catalog again to check the selected ID and mount.
            let classic = share.provider == .ownCloudServer
            let rows = try await classicIncomingShareRows(on: share.provider, id: classic ? nil : share.share)
            let matches = classic ? rows.filter { $0.id == String(share.share) } : rows
            guard matches.count == 1, matches[0].binding(for: userID, on: share.provider) == share else { throw WebDAVFailure.changed }
        }
        try await requireShared()
        let observed = try await inspect(share.path, collection: share.isFolder)
        guard share.matchesMount(observed) else { throw WebDAVFailure.changed }
        let parent = share.isFolder ? share.path : Array(share.path.dropLast())
        let listing = try await list(parent)
        let member = share.isFolder ? listing.subject : listing.children.first(where: share.matchesMount)
        guard !listing.isIncomplete, let member, share.matchesMount(member) else { throw WebDAVFailure.changed }
        try await requireShared()
        let fresh = try await inspect(share.path, collection: share.isFolder)
        guard share.matchesMount(fresh),
              (share.isFolder ? observed.matchesFolder(member) && member.matchesFolder(fresh)
                              : observed.matchesFileVersion(member) && member.matchesFileVersion(fresh))
        else { throw WebDAVFailure.changed }
        guard await current() else { throw WebDAVFailure.changed }
        return (listing, member)
    }

    private func classicIncomingShareRows(on provider: WebDAVProvider, id: Int64? = nil) async throws -> [ClassicIncomingShareReply.OCS.Row] {
        guard provider.usesClassicFileAPIs, filesRoot == Self.nextcloudSearchArbiter + ["files", userID],
              provider != .ownCloudServer || id == nil else { throw WebDAVFailure.sharingUnavailable }
        let ownCloud = provider == .ownCloudServer
        var path = ["ocs", ownCloud ? "v1.php" : "v2.php", "apps", "files_sharing", "api", "v1", "shares"]
        var query = [URLQueryItem(name: "format", value: "json")]
        if let id { path.append(String(id)) }
        else {
            query.append(.init(name: "shared_with_me", value: "true"))
            if ownCloud { query.append(.init(name: "state", value: "accepted")) }
        }
        var request = URLRequest(url: try server.endpoint(path, query: query), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        try credential.authorize(&request)
        try Task.checkCancellation()
        let limit = id == nil ? 512 << 10 : 16 << 10
        let response = try await http.send(request, reading: [200], limit: limit)
        try Task.checkCancellation()
        if id != nil && response.status == 404 { throw WebDAVFailure.changed }
        guard response.status == 200 else { throw WebDAVFailure.status(response.status) }
        let success = ownCloud ? [100] : [100, 200]
        guard response.body.count <= limit, let reply = try? JSONDecoder().decode(ClassicIncomingShareReply.self, from: response.body),
              reply.ocs.meta.status == "ok", success.contains(reply.ocs.meta.statuscode), reply.ocs.data.count <= 500
        else { throw WebDAVFailure.sharingUnavailable }
        return reply.ocs.data
    }

    private func nextcloudAccountShares(for selected: WebDAVResource, fileID: Int64) async throws -> NextcloudSharingDetails.AccountShares {
        do {
            let (body, target) = try await classicItemShares(for: selected, on: .nextcloud)
            guard let reply = try? JSONDecoder().decode(NextcloudAccountSharesReply.self, from: body)
            else { return .unavailable }
            return reply.aggregate(fileID: fileID, path: target, encodedOwner: userID)
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            return .unavailable
        }
    }

    func classicPublicLinks(for selected: WebDAVResource, on provider: WebDAVProvider) async throws -> [ClassicPublicLinkChoices.Link] {
        guard fileVersionBinding == .fileID, filesRoot == Self.nextcloudSearchArbiter + ["files", userID],
              !selected.path.isEmpty, selected.path.count <= 32, let fileID = selected.publicLinkFileID(on: provider) else {
            throw WebDAVFailure.sharingUnavailable
        }
        let originalKinds: [NextcloudSharingDetails.Kind]?
        if provider == .nextcloud {
            let before = try await nextcloudSharingProperties(for: selected)
            guard before.location == .account, let kinds = before.kinds else { throw WebDAVFailure.sharingUnavailable }
            guard kinds.contains(.link) else { return [] }
            originalKinds = kinds
        } else {
            try await requireOwnCloudPublicLinkSource(selected)
            originalKinds = nil
        }
        let (body, path) = try await classicItemShares(for: selected, on: provider)
        guard let reply = try? JSONDecoder().decode(ClassicPublicLinksReply.self, from: body)
        else { throw WebDAVFailure.sharingUnavailable }
        let links = try reply.checkedLinks(fileID: fileID, path: path, encodedOwner: userID, installation: server, on: provider)
        if let originalKinds {
            let after = try await nextcloudSharingProperties(for: selected)
            guard after.location == .account, after.kinds == originalKinds else { throw WebDAVFailure.changed }
        } else {
            try await requireOwnCloudPublicLinkSource(selected)
        }
        return links
    }

    private func requireOwnCloudPublicLinkSource(_ selected: WebDAVResource) async throws {
        let path = filesRoot + selected.path
        var request = URLRequest(url: try server.endpoint(path), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = Data(Self.ownedLocationProperties(for: .ownCloudServer, includingModified: false).utf8)
        try credential.authorize(&request)
        try Task.checkCancellation()
        let reply = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
        try Task.checkCancellation()
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        let observed = try WebDAVMultistatus.decodeOwnCloudPublicLinkSource(reply.body, on: server, at: path,
            rootDepth: filesRoot.count, userID: userID)
        guard selected.matchesFileVersion(observed) else { throw WebDAVFailure.changed }
    }

    private func classicItemShares(for selected: WebDAVResource, on provider: WebDAVProvider) async throws -> (body: Data, target: String) {
        let segments = selected.path.compactMap { $0.removingPercentEncoding }
        guard segments.count == selected.path.count else { throw WebDAVFailure.sharingUnavailable }
        let target = "/" + segments.joined(separator: "/")
        guard target.utf8.count <= 2_048 else { throw WebDAVFailure.sharingUnavailable }
        let query = [URLQueryItem(name: "format", value: "json"), .init(name: "path", value: target),
            .init(name: "shared_with_me", value: "false"), .init(name: "reshares", value: "false"), .init(name: "subfiles", value: "false")]
        let endpoint = try server.endpoint(["ocs", provider == .ownCloudServer ? "v1.php" : "v2.php",
            "apps", "files_sharing", "api", "v1", "shares"], query: query)
        // PHP's form query parsing treats a bare plus as a space.
        guard var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { throw WebDAVFailure.sharingUnavailable }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url else { throw WebDAVFailure.sharingUnavailable }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("true", forHTTPHeaderField: "OCS-APIRequest")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        try credential.authorize(&request)
        try Task.checkCancellation()
        let response = try await http.send(request, reading: [200], limit: 128 << 10)
        try Task.checkCancellation()
        guard response.status == 200, response.body.count <= 128 << 10 else { throw WebDAVFailure.sharingUnavailable }
        return (response.body, target)
    }

    private func nextcloudSharingProperties(for selected: WebDAVResource) async throws -> NextcloudSharingDetails {
        guard selected.nextcloudBrowserFileID != nil, !selected.path.isEmpty, selected.path.count <= 32,
              fileVersionBinding == .fileID else { throw WebDAVFailure.sharingUnavailable }
        let path = filesRoot + selected.path
        var request = URLRequest(url: try server.endpoint(path, collection: selected.isFolder), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = Data(Self.sharingProperties.utf8)
        try credential.authorize(&request)
        try Task.checkCancellation()
        let response = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
        if [405, 501].contains(response.status) { throw WebDAVFailure.sharingUnavailable }
        guard response.status == 207 else { throw WebDAVFailure.status(response.status) }
        let (observed, sharing) = try WebDAVMultistatus.decodeSharing(response.body, on: server, at: path, rootDepth: filesRoot.count)
        guard observed.path == selected.path, observed.isFolder == selected.isFolder,
              observed.nextcloudBrowserFileID == selected.nextcloudBrowserFileID,
              observed.instanceFileID == selected.instanceFileID else { throw WebDAVFailure.changed }
        return sharing
    }

    func inspectOriginal(_ file: [String], on provider: WebDAVProvider) async throws -> WebDAVOriginalObservation {
        guard provider.usesClassicFileAPIs else { throw WebDAVFailure.originalSaveUnavailable }
        var request = try originalEditRequest("PROPFIND", file: file)
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = Data(Self.originalEditProperties(for: provider).utf8)
        let reply = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        return try WebDAVMultistatus.decodeOriginal(reply.body, on: server, at: filesRoot + file,
            rootDepth: filesRoot.count, userID: userID, on: provider)
    }

    func inspectOwnedClassicResource(_ path: [String], folder: Bool, on provider: WebDAVProvider,
                                     allowsMissing: Bool = false, includingModified: Bool = false) async throws -> WebDAVResource? {
        guard provider.usesClassicFileAPIs, fileVersionBinding == .fileID, !userID.isEmpty,
              filesRoot == Self.nextcloudSearchArbiter + ["files", userID],
              folder || !path.isEmpty, WebDAVFolderIntent.supportsParent(folder ? path : Array(path.dropLast())) else {
            throw WebDAVFailure.renameUnavailable
        }
        var request = URLRequest(url: try server.endpoint(filesRoot + path, collection: folder))
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        request.httpBody = Data(Self.ownedLocationProperties(for: provider, includingModified: includingModified).utf8)
        try credential.authorize(&request)
        try Task.checkCancellation()
        let reply = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
        if allowsMissing && reply.status == 404 { return nil }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        return try WebDAVMultistatus.decodeOwnedLocation(reply.body, on: server, at: filesRoot + path,
            rootDepth: filesRoot.count, userID: userID, folder: folder, on: provider)
    }

    func lockOriginal(_ file: WebDAVResource, on provider: WebDAVProvider) async throws -> WebDAVHTTPResponse {
        guard file.canUpdateOriginal(on: provider), let tag = file.etag else { throw WebDAVFailure.originalSaveUnavailable }
        var request = try originalEditRequest("LOCK", file: file.path)
        request.setValue(tag.value, forHTTPHeaderField: "If-Match")
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("Second-\(WebDAVOriginalObservation.maximumLockSeconds)", forHTTPHeaderField: "Timeout")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.originalEditLock.utf8)
        return try await http.send(request, reading: [], limit: 0)
    }

    func replaceOriginal(_ file: WebDAVResource, using token: WebDAVWriteLockToken, bytes: Data,
                         on provider: WebDAVProvider) async throws -> WebDAVHTTPResponse {
        guard file.canUpdateOriginal(on: provider), let tag = file.etag, bytes.count <= WebDAVSession.maximumTextBytes
        else { throw WebDAVFailure.originalSaveUnavailable }
        var request = try originalEditRequest("PUT", file: file.path)
        request.setValue(tag.value, forHTTPHeaderField: "If-Match")
        request.setValue("(\(token.header))", forHTTPHeaderField: "If")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = bytes
        return try await http.send(request, reading: [], limit: 0)
    }

    func unlockOriginal(_ file: [String], using token: WebDAVWriteLockToken) async throws -> Bool {
        var request = try originalEditRequest("UNLOCK", file: file)
        request.setValue(token.header, forHTTPHeaderField: "Lock-Token")
        return try await http.send(request, reading: [], limit: 0).status == 204
    }

    private func originalEditRequest(_ method: String, file: [String]) throws -> URLRequest {
        guard fileVersionBinding == .fileID, !userID.isEmpty, filesRoot == Self.nextcloudSearchArbiter + ["files", userID],
              !file.isEmpty, WebDAVFolderIntent.supportsParent(Array(file.dropLast())) else { throw WebDAVFailure.originalSaveUnavailable }
        try Task.checkCancellation()
        var request = URLRequest(url: try server.endpoint(filesRoot + file))
        request.httpMethod = method
        try credential.authorize(&request)
        return request
    }

    private func openCloudOriginalRequest(_ method: String, id: String) throws -> (URLRequest, [String]) {
        guard let base = spaceDAVBase(for: .openCloud), let space = spaceIdentity, id != space.root,
              WebDAVResource.fileID(id, belongsToSpace: space.id), let component = WebDAVServer.wireSegment(id),
              credential.appCredential != nil else { throw WebDAVFailure.originalSaveUnavailable }
        try Task.checkCancellation()
        let route = base + ["spaces", component]
        var request = URLRequest(url: try server.endpoint(route, collection: true), cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = method
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        try credential.authorize(&request)
        return (request, route)
    }

    func inspectOpenCloudOriginal(id: String) async throws -> WebDAVOriginalObservation {
        let (base, route) = try openCloudOriginalRequest("PROPFIND", id: id)
        var request = base
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.properties.replacingOccurrences(of: "</d:prop>", with: "<d:lockdiscovery/></d:prop>").utf8)
        let reply = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
        if [405, 501].contains(reply.status) { throw WebDAVFailure.originalSaveUnavailable }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        return try WebDAVMultistatus.decodeOpenCloudOriginal(reply.body, id: id, on: server, at: route)
    }

    func readOpenCloudOriginal(_ file: WebDAVResource) async throws -> Data {
        guard file.canReadOriginal(on: .openCloud), let id = file.spaceBrowserFileID,
              let tag = file.etag, let size = file.byteCount else { throw WebDAVFailure.originalSaveUnavailable }
        var (request, _) = try openCloudOriginalRequest("GET", id: id)
        request.setValue(tag.value, forHTTPHeaderField: "If-Match")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let reply = try await http.send(request, reading: [200], limit: Int(size))
        try reply.requireFullBody(tag: tag.value)
        guard Int64(reply.body.count) == size else { throw WebDAVFailure.changed }
        return reply.body
    }

    func lockOpenCloudOriginal(_ file: WebDAVResource) async throws -> WebDAVHTTPResponse {
        guard file.canUpdateOriginal(on: .openCloud), let id = file.spaceBrowserFileID, let tag = file.etag
        else { throw WebDAVFailure.originalSaveUnavailable }
        var (request, _) = try openCloudOriginalRequest("LOCK", id: id)
        request.setValue(tag.value, forHTTPHeaderField: "If-Match")
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("Second-\(WebDAVOriginalObservation.maximumLockSeconds)", forHTTPHeaderField: "Timeout")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.originalEditLock.utf8)
        return try await http.send(request, reading: [200], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
    }

    func checkOpenCloudAcquiredLock(_ reply: WebDAVHTTPResponse, token: WebDAVWriteLockToken) throws -> Int {
        try WebDAVMultistatus.decodeOpenCloudLockReply(reply.body, token: token, on: server)
    }

    func replaceOpenCloudOriginal(_ file: WebDAVResource, using token: WebDAVWriteLockToken, bytes: Data) async throws -> WebDAVHTTPResponse {
        guard file.canUpdateOriginal(on: .openCloud), let id = file.spaceBrowserFileID, let tag = file.etag,
              bytes.count <= WebDAVSession.maximumTextBytes else { throw WebDAVFailure.originalSaveUnavailable }
        var (request, _) = try openCloudOriginalRequest("PUT", id: id)
        request.setValue(tag.value, forHTTPHeaderField: "If-Match")
        request.setValue("(\(token.header))", forHTTPHeaderField: "If")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = bytes
        return try await http.send(request, reading: [], limit: 0)
    }

    func unlockOpenCloudOriginal(id: String, using token: WebDAVWriteLockToken) async throws -> Bool {
        var (request, _) = try openCloudOriginalRequest("UNLOCK", id: id)
        request.setValue(token.header, forHTTPHeaderField: "Lock-Token")
        return try await http.send(request, reading: [], limit: 0).status == 204
    }

    func folderCreationAncestors(of path: [String]) async throws -> [WebDAVResource] {
        var ancestors: [WebDAVResource] = []
        var identities: Set<String> = []
        for depth in 0..<path.count {
            let folder = try await inspect(Array(path.prefix(depth)), collection: true)
            guard folder.isIdentifiedUnsharedFolder, let id = folder.instanceFileID,
                  identities.insert(id).inserted else { throw WebDAVFailure.folderCreationUnavailable }
            ancestors.append(folder)
        }
        return ancestors
    }

    func recheckFolderCreationAncestors(_ ancestors: [WebDAVResource], in scope: WebDAVUnsharedExport? = nil) async throws {
        for expected in ancestors {
            let folder = try await inspect(expected.path, collection: true)
            guard expected.matchesFolder(folder), scope?.admitsFolder(folder) ?? folder.isIdentifiedUnsharedFolder else {
                throw WebDAVFailure.changed
            }
        }
    }

    func createEmptyFolder(_ path: [String]) async throws -> WebDAVHTTPResponse {
        guard fileVersionBinding == .fileID, credential.appCredential != nil else { throw WebDAVFailure.folderCreationUnavailable }
        var request = URLRequest(url: try server.endpoint(filesRoot + path))
        request.httpMethod = "MKCOL"
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        try credential.authorize(&request)
        try Task.checkCancellation()
        return try await http.send(request, reading: [], limit: 0)
    }

    func createStandardRootFolder(named name: String, at root: StandardWebDAVRootWitness) async throws -> WebDAVHTTPResponse {
        guard fileVersionBinding == .pathAndStrongTag, credential.appCredential != nil, root.canBind,
              root.collection == (try server.endpoint([], collection: true)), userID.isEmpty || root.principal == userID,
              WebDAVFolderIntent.validName(name), let leaf = WebDAVServer.wireSegment(name) else {
            throw WebDAVFailure.folderCreationUnavailable
        }
        var request = URLRequest(url: try server.endpoint([leaf]))
        request.httpMethod = "MKCOL"
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        try credential.authorize(&request)
        try Task.checkCancellation()
        return try await http.send(request, reading: [], limit: 0)
    }

    func createFileCopy(_ path: [String], bytes: Data) async throws -> WebDAVHTTPResponse {
        guard fileVersionBinding == .fileID, bytes.count <= NextcloudUploadSource.maximumBytes else { throw WebDAVFailure.fileCopyUnavailable }
        var request = URLRequest(url: try server.endpoint(filesRoot + path))
        request.httpMethod = "PUT"
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = bytes
        try credential.authorize(&request)
        try Task.checkCancellation()
        return try await http.send(request, reading: [], limit: 0)
    }

    func createStandardRootFile(named name: String, bytes: Data, at root: StandardWebDAVRootWitness)
        async throws -> WebDAVHTTPResponse {
        guard fileVersionBinding == .pathAndStrongTag, credential.appCredential != nil, root.canBind, root.principal == userID,
              root.collection == (try server.endpoint([], collection: true)), WebDAVFolderIntent.validName(name),
              let leaf = WebDAVServer.wireSegment(name), bytes.count <= WebDAVSession.maximumStandardRootUploadBytes
        else { throw WebDAVFailure.fileCopyUnavailable }
        var request = URLRequest(url: try server.endpoint([leaf]))
        request.httpMethod = "PUT"
        request.setValue("*", forHTTPHeaderField: "If-None-Match")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = bytes
        try credential.authorize(&request)
        try Task.checkCancellation()
        return try await http.send(request, reading: [], limit: 0)
    }

    func sendChunkedUpload(_ step: WebDAVChunkedUpload.Step, id: UUID, to path: [String],
                           byteCount: Int, via route: WebDAVChunkedUpload) async throws -> WebDAVHTTPResponse {
        guard route.allowsPublication, filesRoot == Self.nextcloudSearchArbiter + ["files", userID], !path.isEmpty,
              route.byteRange.contains(byteCount) else { throw WebDAVFailure.fileCopyUnavailable }
        let upload = chunkedUploadPath(id)
        var request: URLRequest
        switch step {
        case .start:
            request = URLRequest(url: try server.endpoint(upload))
            request.httpMethod = "MKCOL"
            request.setValue("*", forHTTPHeaderField: "If-None-Match")
        case .part(let number, let bytes):
            let size = route.chunkBytes
            guard byteCount > 0, (1...((byteCount + size - 1) / size)).contains(number),
                  bytes.count == min(size, byteCount - (number - 1) * size) else { throw WebDAVFailure.changed }
            request = URLRequest(url: try server.endpoint(upload + [String(format: "%05d", number)]))
            request.httpMethod = "PUT"
            request.setValue("*", forHTTPHeaderField: "If-None-Match")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.httpBody = bytes
        case .publish(let stagedTag):
            guard stagedTag.isStrong else { throw WebDAVFailure.changed }
            request = URLRequest(url: try server.endpoint(upload + [".file"]))
            request.httpMethod = "MOVE"
            request.setValue("F", forHTTPHeaderField: "Overwrite")
            request.setValue(try server.endpoint(filesRoot + path).absoluteString, forHTTPHeaderField: "Destination")
            request.setValue(stagedTag.value, forHTTPHeaderField: "If-Match")
        }
        // Without Destination on MKCOL and PUT, the server stages private
        // chunks instead of starting a direct write against the target item.
        request.setValue(String(byteCount), forHTTPHeaderField: "OC-Total-Length")
        try credential.authorize(&request)
        try Task.checkCancellation()
        return try await http.send(request, reading: [], limit: 0)
    }

    func checkedChunkedUploadTag(_ id: UUID, byteCount: Int, via route: WebDAVChunkedUpload) async throws -> WebDAVETag {
        guard filesRoot == Self.nextcloudSearchArbiter + ["files", userID],
              route.byteRange.contains(byteCount) else { throw WebDAVFailure.fileCopyUnavailable }
        let upload = chunkedUploadPath(id), path = upload + [".file"]
        var request = URLRequest(url: try server.endpoint(path))
        request.httpMethod = "PROPFIND"
        request.setValue("0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.standardProperties.utf8)
        try credential.authorize(&request)
        let reply = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        let listing = try WebDAVMultistatus.decode(reply.body, on: server, at: path, rootDepth: upload.count, includesChildren: false)
        let file = listing.subject
        guard !listing.isIncomplete, !file.isFolder, file.byteCount == Int64(byteCount), let tag = file.etag, tag.isStrong
        else { throw WebDAVFailure.changed }
        return tag
    }

    private func chunkedUploadPath(_ id: UUID) -> [String] {
        Self.nextcloudSearchArbiter + ["uploads", userID, "traverse-" + id.uuidString.lowercased()]
    }

    func renameFile(_ source: WebDAVResource, to path: [String], on provider: WebDAVProvider) async throws -> WebDAVHTTPResponse {
        guard source.canRenameFile(on: provider) else { throw WebDAVFailure.renameUnavailable }
        return try await transferClassicFile("MOVE", source, to: path)
    }

    func moveFile(_ source: WebDAVResource, to path: [String], on provider: WebDAVProvider) async throws -> WebDAVHTTPResponse {
        guard source.canMoveFile(on: provider), source.path.last == path.last else { throw WebDAVFailure.renameUnavailable }
        return try await transferClassicFile("MOVE", source, to: path, withinParent: false)
    }

    func duplicateFile(_ source: WebDAVResource, to path: [String], scope: WebDAVUnsharedExport,
                       withinParent: Bool = true) async throws -> WebDAVHTTPResponse {
        let maximum = scope == .ownCloudServer ? WebDAVSession.maximumOwnCloudDuplicateBytes : NextcloudUploadSource.maximumBytes
        guard scope == .classic || scope == .ownCloudServer,
              withinParent || scope == .ownCloudServer, scope.admitsFile(source), source.canReadFile(upTo: maximum) else {
            throw WebDAVFailure.unsupportedFile
        }
        return try await transferClassicFile("COPY", source, to: path, withinParent: withinParent)
    }

    private func transferClassicFile(_ method: String, _ source: WebDAVResource, to path: [String], withinParent: Bool = true) async throws -> WebDAVHTTPResponse {
        guard filesRoot == Self.nextcloudSearchArbiter + ["files", userID], let etag = source.etag, etag.isStrong,
              source.path != path, source.path.dropLast().elementsEqual(path.dropLast()) == withinParent else { throw WebDAVFailure.changed }
        var request = URLRequest(url: try server.endpoint(filesRoot + source.path))
        request.httpMethod = method
        request.setValue(try server.endpoint(filesRoot + path).absoluteString, forHTTPHeaderField: "Destination")
        request.setValue("F", forHTTPHeaderField: "Overwrite")
        request.setValue(etag.value, forHTTPHeaderField: "If-Match")
        try credential.authorize(&request)
        try Task.checkCancellation()
        return try await http.send(request, reading: [], limit: 0)
    }

    func readFile(_ selected: WebDAVResource, upTo maximum: Int, requiringFavorite: Bool = false,
                  unsharedExport: WebDAVUnsharedExport? = nil, projectParent: WebDAVResource? = nil,
                  confirming current: (@MainActor @Sendable () -> Bool)? = nil) async throws -> Data {
        guard selected.canReadFile(upTo: maximum, binding: fileVersionBinding), let expectedSize = selected.byteCount,
              let tag = selected.etag, unsharedExport?.admitsFile(selected) != false else {
            throw WebDAVFailure.unsupportedFile
        }
        func checkProject() async throws {
            guard let scope = unsharedExport, case .project = scope else { return }
            guard let parent = projectParent, scope.admitsFolder(parent),
                  selected.path.dropLast().elementsEqual(parent.path) else { throw WebDAVFailure.changed }
            try await checkProjectDownloadScope(scope)
            let compound = try await inspect(parent.path, collection: true)
            guard parent.matchesFolder(compound), scope.admitsFolder(compound) else { throw WebDAVFailure.changed }
        }
        try await checkProject()
        let before = try await inspect(selected.path, collection: false)
        guard selected.matchesFileVersion(before, binding: fileVersionBinding), !requiringFavorite || before.isFavorite == true,
              unsharedExport?.admitsFile(before) != false, await current?() != false
        else { throw WebDAVFailure.changed }
        let request = try fileReadRequest(path: selected.path, tag: tag)
        let reply = try await http.send(request, reading: [200], limit: Int(expectedSize))
        try reply.requireFullBody(tag: tag.value)
        guard Int64(reply.body.count) == expectedSize else { throw WebDAVFailure.changed }
        try await checkProject()
        let after = try await inspect(selected.path, collection: false)
        guard selected.matchesFileVersion(after, binding: fileVersionBinding), !requiringFavorite || after.isFavorite == true,
              unsharedExport?.admitsFile(after) != false, await current?() != false
        else { throw WebDAVFailure.changed }
        try Task.checkCancellation()
        return reply.body
    }

    func receiveCheckedFile(_ selected: WebDAVResource, in parent: WebDAVResource, into spool: ProviderTransferSpool,
        scope: WebDAVUnsharedExport,
        whileCurrent current: @MainActor @Sendable () -> Bool,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?, folderMember: Bool = false) async throws {
        let kind: WebDAVStagedDownloadKind = folderMember ? .folderMember : .selectedFile
        try await streamCheckedFile(selected, in: parent, scope: scope, allowedBytes: kind.bytes,
            whileCurrent: current, receivedBytes: receivedBytes) { chunk, offset in
            try await spool.append(chunk, offset: offset)
        }
    }

    /// Standard DAV identifies a representation by its checked URL, strong tag
    /// and length. Servers can omit an object ID and a principal resource.
    func receiveStandardFile(_ selected: WebDAVResource, in parent: WebDAVResource, into spool: ProviderTransferSpool,
        whileCurrent current: @MainActor @Sendable () -> Bool,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?, folderMember: Bool = false) async throws {
        let kind: WebDAVStagedDownloadKind = folderMember ? .folderMember : .selectedFile
        let bytesAllowed = kind.bytes
        guard fileVersionBinding == .pathAndStrongTag, parent.isFolder,
              selected.path.dropLast().elementsEqual(parent.path), !selected.path.isEmpty,
              selected.canReadFile(upTo: bytesAllowed.upperBound, binding: fileVersionBinding),
              let bytes = selected.byteCount, bytes >= bytesAllowed.lowerBound, let tag = selected.etag else {
            throw WebDAVFailure.unsupportedFile
        }
        func check() async throws {
            guard await current() else { throw WebDAVFailure.changed }
            try await checkStandardDownloadParent(parent, matchingTag: folderMember)
            let file = try await inspect(selected.path, collection: false)
            guard selected.matchesFileVersion(file, binding: fileVersionBinding),
                  await current() else { throw WebDAVFailure.changed }
        }
        try await check()
        var request = try fileReadRequest(path: selected.path, tag: tag)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        try await streamCurrentRepresentation(request, length: Int(bytes), tag: tag, whileCurrent: current, receivedBytes: receivedBytes) {
            try await spool.append($0, offset: $1)
        }
        try await check()
        try Task.checkCancellation()
    }

    func readStandardFolderFile(_ selected: WebDAVResource, in parent: WebDAVResource,
                                whileCurrent current: @MainActor @Sendable () -> Bool) async throws -> Data {
        guard fileVersionBinding == .pathAndStrongTag, !selected.path.isEmpty,
              selected.path.dropLast().elementsEqual(parent.path), await current() else { throw WebDAVFailure.changed }
        try await checkStandardDownloadParent(parent, matchingTag: true)
        let body = try await readFile(selected, upTo: CloudDownloadProducer.maximumBufferedBytes)
        try await checkStandardDownloadParent(parent, matchingTag: true)
        guard await current() else { throw WebDAVFailure.changed }
        return body
    }

    func readStandardRootDraft(_ file: WebDAVResource, at root: StandardWebDAVRootWitness) async throws -> Data {
        guard file.path.count == 1, try await standardRootFolderWitness() == root else { throw WebDAVFailure.changed }
        let bytes = try await readFile(file, upTo: WebDAVSession.maximumTextBytes)
        guard try await standardRootFolderWitness() == root else { throw WebDAVFailure.changed }
        return bytes
    }

    private func checkStandardDownloadParent(_ parent: WebDAVResource, matchingTag: Bool) async throws {
        try await checkStandardPrincipal()
        let directory = try await inspect(parent.path, collection: true)
        guard parent.matchesCollectionPath(directory), !matchingTag || parent.etag == directory.etag else {
            throw WebDAVFailure.changed
        }
    }

    func hashStagedFileCopy(_ selected: WebDAVResource, in parent: WebDAVResource, route: WebDAVChunkedUpload,
        whileCurrent current: @MainActor @Sendable () -> Bool = { true },
        receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil) async throws -> Data {
        let allowed = route.stagedByteRange
        guard let bytes = selected.byteCount, allowed.contains(Int(bytes)) else {
            throw WebDAVFailure.unsupportedFile
        }
        let result = ProviderStreamDigest(length: Int(bytes), changed: WebDAVFailure.changed)
        try await streamCheckedFile(selected, in: parent, scope: route.exportScope, allowedBytes: allowed,
            whileCurrent: current, receivedBytes: receivedBytes) { chunk, offset in
            try await result.append(chunk, at: offset)
        }
        return try await result.digest()
    }

    private func streamCheckedFile(_ selected: WebDAVResource, in parent: WebDAVResource, scope: WebDAVUnsharedExport,
        allowedBytes: ClosedRange<Int>,
        whileCurrent current: @MainActor @Sendable () -> Bool,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?,
        consume: @Sendable (Data, Int) async throws -> Void) async throws {
        let bound: WebDAVUnsharedExport? = if case .project(let provider, let route) = scope {
            projectDownloadScope(for: provider, route: route)
        } else {
            stagedDownloadScope(for: scope.provider)
        }
        guard scope == bound, scope.admitsFolder(parent),
              selected.path.dropLast().elementsEqual(parent.path), scope.admitsFile(selected),
              selected.canReadFile(upTo: allowedBytes.upperBound), let bytes = selected.byteCount,
              bytes >= allowedBytes.lowerBound, let tag = selected.etag else { throw WebDAVFailure.unsupportedFile }
        func check() async throws {
            try await checkProjectDownloadScope(scope)
            if case .space = scope, !parent.path.isEmpty {
                let root = try await inspect([], collection: true)
                guard scope.admitsFolder(root) else { throw WebDAVFailure.changed }
            }
            let folder = try await inspect(parent.path, collection: true)
            guard parent.matchesFolder(folder), scope.admitsFolder(folder) else { throw WebDAVFailure.changed }
            let file = try await inspect(selected.path, collection: false)
            guard selected.matchesFileVersion(file), scope.admitsFile(file), await current() else { throw WebDAVFailure.changed }
        }
        try await check()
        let request = try fileReadRequest(path: selected.path, tag: tag)
        try await streamCurrentRepresentation(request, length: Int(bytes), tag: tag, whileCurrent: current, receivedBytes: receivedBytes,
            consume: consume)
        try await check()
        try Task.checkCancellation()
    }

    private func streamCurrentRepresentation(_ request: URLRequest, length: Int, tag: WebDAVETag,
        whileCurrent current: @MainActor @Sendable () -> Bool, receivedBytes: (@Sendable (Int, Int) async -> Void)?,
        consume: @Sendable (Data, Int) async throws -> Void) async throws {
        try await http.receiveFile(request, length: length, etag: tag.value) { chunk, offset in
            try await consume(chunk, offset)
            let written = offset + chunk.count
            if written == length || (written >> 20) != (offset >> 20) {
                guard await current() else { throw WebDAVFailure.changed }
                await receivedBytes?(written, length)
            }
        }
    }

    private func fileReadRequest(path: [String], tag: WebDAVETag) throws -> URLRequest {
        var request = URLRequest(url: try server.endpoint(filesRoot + path))
        if fileVersionBinding == .pathAndStrongTag {
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        }
        request.setValue(tag.value, forHTTPHeaderField: "If-Match")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        try credential.authorize(&request)
        return request
    }

    func listVersions(of selected: WebDAVResource, on provider: WebDAVProvider) async throws
        -> (rows: [WebDAVVersion], isIncomplete: Bool) {
        let route = try versionRoute(for: selected, on: provider)
        let before = try await checkVersionSource(selected, on: provider)
        if route.profile.filtersEarlierRevisions, before.modifiedAt == nil { throw WebDAVFailure.versionHistoryUnavailable }
        let report = try await versionProperties(route)
        let after = try await checkVersionSource(selected, on: provider)
        guard route.profile.filtersEarlierRevisions else { return report }
        guard let current = before.modifiedAt, current == after.modifiedAt else { throw WebDAVFailure.changed }
        // A classic catalog can include the current file. The history view only offers earlier bytes.
        return (report.rows.filter { $0.timestamp < current },
                report.isIncomplete || report.rows.contains { $0.timestamp > current })
    }

    func inspectNextcloudVersionLabel(_ intent: NextcloudVersionLabelIntent, matching original: WebDAVResource? = nil)
        async throws -> WebDAVVersion? {
        try intent.validate()
        guard let leaf = WebDAVServer.wireSegment(intent.name),
              let parent = try await inspectOwnedClassicResource(intent.folder, folder: true, on: .nextcloud, allowsMissing: true),
              intent.matchesParent(parent),
              let file = try await inspectOwnedClassicResource(intent.folder + [leaf], folder: false, on: .nextcloud,
                allowsMissing: true, includingModified: true),
              intent.matchesOriginal(file), file.modifiedAt.map({ intent.timestamp < $0 }) == true,
              original.map({ $0.matchesFileVersion(file) && file.permissions?.contains("W") == true }) != false else { return nil }
        let route = try versionRoute(for: file, on: .nextcloud)
        let version = WebDAVVersion(id: intent.revision, timestamp: intent.timestamp, label: nil,
            byteCount: intent.byteCount, etag: intent.revisionTag)
        let versions = try await versionProperties(route, selected: version)
        guard !versions.isIncomplete, versions.rows.count == 1, let observed = versions.rows.first,
              observed.labelPropertyIsReadable, intent.matchesVersion(observed) else { return nil }
        return observed
    }

    func nextcloudVersionLabelRequest(_ label: String, for intent: NextcloudVersionLabelIntent) throws -> URLRequest {
        try intent.validate()
        guard filesRoot == Self.nextcloudSearchArbiter + ["files", userID], !userID.isEmpty,
              NextcloudVersionLabelHistory.acceptsLabel(label), NextcloudVersionLabelIntent.digest(label) == intent.after
        else { throw WebDAVFailure.versionLabelUnavailable }
        let route = Self.nextcloudSearchArbiter + ["versions", userID, "versions", intent.fileID, intent.revision]
        var request = URLRequest(url: try server.endpoint(route))
        request.httpMethod = "PROPPATCH"
        // Nextcloud's version backend returns the raw timestamp as its
        // validator on some releases. Send the checked exact representation.
        request.setValue(intent.revisionTag, forHTTPHeaderField: "If-Match")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        let escaped = label.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        request.httpBody = Data("""
            <d:propertyupdate xmlns:d="DAV:" xmlns:nc="http://nextcloud.org/ns">
              <d:set><d:prop><nc:version-label>\(escaped)</nc:version-label></d:prop></d:set>
            </d:propertyupdate>
            """.utf8)
        try credential.authorize(&request)
        return request
    }

    /// Returns false only for the conditional refusal before a property update.
    func submitNextcloudVersionLabel(_ request: URLRequest, for intent: NextcloudVersionLabelIntent) async throws -> Bool {
        let reply = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumPropertyReplyBytes)
        if reply.status == 412 { return false }
        guard reply.status == 207 else { throw WebDAVFailure.status(reply.status) }
        let route = Self.nextcloudSearchArbiter + ["versions", userID, "versions", intent.fileID, intent.revision]
        try WebDAVMultistatus.checkVersionLabelUpdate(reply.body, on: server, at: route)
        return true
    }

    func readVersion(_ version: WebDAVVersion, of selected: WebDAVResource, on provider: WebDAVProvider,
                     upTo limit: Int = WebDAVSession.maximumTextBytes, unsharedExport: WebDAVUnsharedExport? = nil) async throws -> Data {
        guard version.canRead(upTo: limit), let byteCount = version.byteCount, let etag = version.etag else {
            throw WebDAVFailure.unsupportedFile
        }
        guard unsharedExport.map({ $0.provider == provider && $0.admitsFile(selected) }) != false else {
            throw WebDAVFailure.changed
        }
        let route = try versionRoute(for: selected, on: provider)
        let before = try await checkVersionSource(selected, on: provider, requiringEarlier: version.timestamp)
        guard unsharedExport?.admitsFile(before) != false else { throw WebDAVFailure.changed }
        try await checkVersion(version, in: route)
        let request = try versionReadRequest(version, in: route, etag: etag)
        let reply = try await http.send(request, reading: [200], limit: Int(byteCount))
        guard reply.status == 200 else { throw WebDAVFailure.status(reply.status) }
        guard reply.etag == etag, reply.contentRange == nil, Int64(reply.body.count) == byteCount,
              reply.encoding.map({ $0.lowercased() == "identity" }) ?? true else { throw WebDAVFailure.changed }
        try await checkVersion(version, in: route)
        let after = try await checkVersionSource(selected, on: provider, requiringEarlier: version.timestamp)
        guard unsharedExport?.admitsFile(after) != false else { throw WebDAVFailure.changed }
        return reply.body
    }

    func receiveStagedVersion(_ version: WebDAVVersion, of selected: WebDAVResource, in parent: WebDAVResource,
        on provider: WebDAVProvider, scope: WebDAVUnsharedExport, into spool: ProviderTransferSpool,
        whileCurrent current: @MainActor @Sendable () -> Bool,
        receivedBytes: (@Sendable (Int, Int) async -> Void)?) async throws -> ProviderStagedTransferBody {
        guard stagedDownloadScope(for: provider) == scope, scope.admitsFolder(parent),
              selected.path.dropLast().elementsEqual(parent.path), scope.admitsFile(selected),
              let tag = version.streamTag(for: scope), let count = version.byteCount else { throw WebDAVFailure.unsupportedFile }
        let route = try versionRoute(for: selected, on: provider)
        let request = try versionReadRequest(version, in: route, etag: tag)

        func check() async throws {
            guard await current() else { throw WebDAVFailure.changed }
            if provider == .openCloud, !parent.path.isEmpty {
                let root = try await inspect([], collection: true)
                guard scope.admitsFolder(root) else { throw WebDAVFailure.changed }
            }
            let folder = try await inspect(parent.path, collection: true)
            guard parent.matchesFolder(folder), scope.admitsFolder(folder) else { throw WebDAVFailure.changed }
            let file = try await checkVersionSource(selected, on: provider, requiringEarlier: version.timestamp)
            try await checkVersion(version, in: route, requiringComplete: provider.usesPersonalSpace)
            guard scope.admitsFile(file), await current() else {
                throw WebDAVFailure.changed
            }
        }
        return try await receiveCheckedRepresentation(request, length: Int(count), tag: tag, into: spool,
            whileCurrent: current, receivedBytes: receivedBytes, checking: check)
    }

    private func receiveCheckedRepresentation(_ request: URLRequest, length: Int, tag: String?, into spool: ProviderTransferSpool,
        whileCurrent current: @MainActor @Sendable () -> Bool, receivedBytes: (@Sendable (Int, Int) async -> Void)?,
        checking check: () async throws -> Void) async throws -> ProviderStagedTransferBody {
        let needsSecondRead = tag.flatMap(WebDAVETag.init)?.isStrong != true
        let total = length * (needsSecondRead ? 2 : 1)
        @Sendable func report(_ offset: Int, bytes: Int, preceding: Int) async throws {
            let written = offset + bytes
            if written == length || written >> 20 != offset >> 20 {
                guard await current() else { throw WebDAVFailure.changed }
                await receivedBytes?(preceding + written, total)
            }
        }

        try await check()
        try await http.receiveFile(request, length: length, etag: tag) { chunk, offset in
            try await spool.append(chunk, offset: offset)
            try await report(offset, bytes: chunk.count, preceding: 0)
        }
        try await check()
        let staged = try await spool.seal(expectedSHA256: nil)
        if needsSecondRead {
            // An absent strong validator requires two exact, checked streams.
            let verification = ProviderStreamDigest(length: length, changed: WebDAVFailure.changed)
            try await http.receiveFile(request, length: length, etag: tag) { chunk, offset in
                try await verification.append(chunk, at: offset)
                try await report(offset, bytes: chunk.count, preceding: length)
            }
            guard try await verification.digest() == staged.digest else { throw WebDAVFailure.changed }
            try await check()
        }
        try Task.checkCancellation()
        return staged
    }

    private func versionReadRequest(_ version: WebDAVVersion, in route: WebDAVVersionRoute, etag: String) throws -> URLRequest {
        var request = URLRequest(url: try server.endpoint(route.path + [version.id]))
        if let validator = WebDAVETag(etag), validator.isStrong { request.setValue(validator.value, forHTTPHeaderField: "If-Match") }
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        try credential.authorize(&request)
        return request
    }

    func compareVersion(_ version: WebDAVVersion, to selected: WebDAVResource, on provider: WebDAVProvider, limit: Int)
        async throws -> (Data, Data) {
        guard selected.canReadFile(upTo: limit) else { throw WebDAVFailure.unsupportedFile }
        let route = try versionRoute(for: selected, on: provider)
        let saved = try await readVersion(version, of: selected, on: provider)
        let current = try await readFile(selected, upTo: limit)
        try await checkVersion(version, in: route)
        try await checkVersionSource(selected, on: provider, requiringEarlier: version.timestamp)
        return (saved, current)
    }

    private func versionRoute(for selected: WebDAVResource, on provider: WebDAVProvider) throws -> WebDAVVersionRoute {
        guard selected.canBrowseVersions(on: provider), let fileID = selected.fileID else { throw WebDAVFailure.versionHistoryUnavailable }
        switch provider {
        case .nextcloud:
            return .init(path: ["remote.php", "dav", "versions", userID, "versions", fileID], profile: .nextcloud)
        case .ownCloudServer:
            guard filesRoot == ["remote.php", "dav", "files", userID] else { throw WebDAVFailure.versionHistoryUnavailable }
            return .init(path: ["remote.php", "dav", "meta", fileID, "v"], profile: .ownCloudServer)
        case .openCloud, .ownCloudInfiniteScale:
            guard let base = spaceDAVBase(for: provider), let spaceID = filesRoot.last?.removingPercentEncoding,
                  let nodeID = selected.spaceVersionNodeID,
                  fileID.utf8.elementsEqual((spaceID + "!" + nodeID).utf8), let id = WebDAVServer.wireSegment(fileID) else {
                throw WebDAVFailure.versionHistoryUnavailable
            }
            return .init(path: base + ["meta", id, "v"], profile: .openCloud(nodeID: nodeID))
        case .pydioCells, .standard, .koofr, .hetznerStorageBox, .pCloud, .kDrive, .synology, .fastmail:
            throw WebDAVFailure.versionHistoryUnavailable
        }
    }

    @discardableResult
    private func checkVersionSource(_ selected: WebDAVResource, on provider: WebDAVProvider,
                                    requiringEarlier revision: Date? = nil) async throws -> WebDAVResource {
        let current = try await inspect(selected.path, collection: false)
        guard current.canBrowseVersions(on: provider), selected.matchesFileVersion(current), selected.instanceFileID == current.instanceFileID
        else { throw WebDAVFailure.changed }
        if provider == .ownCloudInfiniteScale {
            guard let scope = folderDownloadScope(for: provider), scope.admitsFile(current),
                  try scope.admitsFolder(await inspect([], collection: true)) else { throw WebDAVFailure.changed }
        }
        if provider == .ownCloudServer, current.modifiedAt != selected.modifiedAt { throw WebDAVFailure.changed }
        if provider.usesClassicFileAPIs, let revision, current.modifiedAt.map({ revision < $0 }) != true {
            throw WebDAVFailure.changed
        }
        return current
    }

    private func checkVersion(_ expected: WebDAVVersion, in route: WebDAVVersionRoute, requiringComplete: Bool = false) async throws {
        let snapshot = try await versionProperties(route, selected: expected)
        if requiringComplete || route.profile.filtersEarlierRevisions {
            guard !snapshot.isIncomplete else { throw WebDAVFailure.changed }
        }
        guard snapshot.rows.contains(where: expected.matchesContents(of:)) else { throw WebDAVFailure.changed }
    }

    private func versionProperties(_ route: WebDAVVersionRoute, selected: WebDAVVersion? = nil) async throws
        -> (rows: [WebDAVVersion], isIncomplete: Bool) {
        let single = route.profile == .nextcloud ? selected : nil
        let path = route.path + (single.map { [$0.id] } ?? [])
        let listing = single == nil
        var request = URLRequest(url: try server.endpoint(path, collection: listing))
        request.httpMethod = "PROPFIND"
        request.setValue(listing ? "1" : "0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.versionProperties(route.properties).utf8)
        try credential.authorize(&request)
        let response = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumBytes)
        if [404, 405, 501].contains(response.status) {
            throw selected == nil ? WebDAVFailure.versionHistoryUnavailable : WebDAVFailure.changed
        }
        guard response.status == 207 else { throw WebDAVFailure.status(response.status) }
        return try WebDAVMultistatus.decodeVersions(response.body, on: server, at: path, includesChildren: listing, profile: route.profile)
    }

    private func properties(of item: [String], collection: Bool, children: Bool, allowsMissing: Bool = false,
                            includesQuota: Bool = false) async throws -> WebDAVListing? {
        guard item.count <= 32 else { throw WebDAVFailure.responseLimit }
        let path = filesRoot + item
        var request = URLRequest(url: try server.endpoint(path, collection: collection))
        request.httpMethod = "PROPFIND"
        request.setValue(children ? "1" : "0", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("application/xml", forHTTPHeaderField: "Accept")
        let base = fileVersionBinding == .pathAndStrongTag ? Self.standardProperties : Self.properties
        let properties = includesQuota ? base.replacingOccurrences(of: "</d:prop>",
            with: "<d:quota-available-bytes/><d:quota-used-bytes/></d:prop>") : base
        if fileVersionBinding == .pathAndStrongTag {
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        }
        request.httpBody = Data(properties.utf8)
        try credential.authorize(&request)
        let response = try await http.send(request, reading: [207], limit: WebDAVMultistatus.maximumBytes)
        if allowsMissing, response.status == 404 { return nil }
        guard response.status == 207 else { throw WebDAVFailure.status(response.status) }
        try Task.checkCancellation()
        return try WebDAVMultistatus.decode(response.body, on: server, at: path, rootDepth: filesRoot.count, includesChildren: children)
    }

    private static let listedProperties = """
        <d:prop>
          <d:resourcetype/><d:getcontentlength/><d:getlastmodified/><d:getetag/>
          <oc:fileid/><oc:id/><oc:permissions/><oc:favorite/>
        </d:prop>
        """

    private static let properties = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          \(listedProperties)
        </d:propfind>
        """

    private static let standardProperties = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:">
          <d:prop><d:resourcetype/><d:getcontentlength/><d:getlastmodified/><d:getetag/></d:prop>
        </d:propfind>
        """

    private static let favoritesReport = """
        <?xml version="1.0" encoding="utf-8"?>
        <oc:filter-files xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          \(listedProperties)
          <oc:filter-rules><oc:favorite>1</oc:favorite></oc:filter-rules>
        </oc:filter-files>
        """

    private static func favoriteUpdate(_ enabled: Bool) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propertyupdate xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:set><d:prop><oc:favorite>\(enabled ? "1" : "0")</oc:favorite></d:prop></d:set>
        </d:propertyupdate>
        """
    }

    private static let sharingProperties = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns"
                    xmlns:ocs="http://open-collaboration-services.org/ns">
          <d:prop><d:resourcetype/><oc:fileid/><oc:id/><oc:permissions/>
          <oc:owner-display-name/><oc:share-types/><nc:mount-type/><ocs:share-permissions/><nc:system-tags/>
          <nc:lock/><nc:lock-owner-type/><nc:lock-owner-displayname/><nc:lock-time/><nc:lock-timeout/></d:prop>
        </d:propfind>
        """

    private static func originalEditProperties(for provider: WebDAVProvider) -> String {
        let nextcloud = provider == .nextcloud ? "<nc:mount-type/><nc:lock/><nc:lock-owner-type/><nc:lock-timeout/>" : ""
        return """
            <?xml version="1.0" encoding="utf-8"?>
            <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">
              <d:prop><d:resourcetype/><d:getetag/><d:getcontentlength/><d:lockdiscovery/>
              <oc:fileid/><oc:id/><oc:permissions/><oc:owner-id/><oc:share-types/>\(nextcloud)</d:prop>
            </d:propfind>
            """
    }

    private static func ownedLocationProperties(for provider: WebDAVProvider, includingModified: Bool) -> String {
        let mount = provider == .nextcloud ? "<nc:mount-type/>" : ""
        let modified = includingModified ? "<d:getlastmodified/>" : ""
        return """
            <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns" xmlns:nc="http://nextcloud.org/ns">
              <d:prop><d:resourcetype/><d:getetag/><d:getcontentlength/><oc:fileid/><oc:id/><oc:permissions/>
              <oc:owner-id/><oc:share-types/>\(mount)\(modified)</d:prop>
            </d:propfind>
        """
    }

    private static let originalEditLock = """
        <d:lockinfo xmlns:d="DAV:"><d:lockscope><d:exclusive/></d:lockscope>
        <d:locktype><d:write/></d:locktype><d:owner>Traverse</d:owner></d:lockinfo>
        """

    private static func versionProperties(_ additionalProperties: String) -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:nc="http://nextcloud.org/ns">
          <d:prop><d:resourcetype/><d:getcontentlength/><d:getetag/>\(additionalProperties)</d:prop>
        </d:propfind>
        """
    }

    private static let trashProperties = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:nc="http://nextcloud.org/ns" xmlns:oc="http://owncloud.org/ns">
          <d:prop><d:resourcetype/><d:getcontentlength/><d:getetag/><oc:fileid/><oc:id/><nc:trashbin-filename/>
            <nc:trashbin-original-location/><nc:trashbin-deletion-time/></d:prop>
        </d:propfind>
        """

    private static let openCloudTrashProperties = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:prop><d:resourcetype/><d:getcontentlength/><oc:trashbin-original-filename/>
            <oc:trashbin-original-location/><oc:trashbin-delete-datetime/></d:prop>
        </d:propfind>
        """

    private static let ownCloudTrashProperties = """
        <?xml version="1.0" encoding="utf-8"?>
        <d:propfind xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
          <d:prop><d:resourcetype/><d:getcontentlength/><d:getetag/><oc:trashbin-original-filename/>
            <oc:trashbin-original-location/><oc:trashbin-delete-timestamp/></d:prop>
        </d:propfind>
        """
}

/// One bounded DAV multi-status read. Namespace URIs identify fields
/// independently of the server's chosen XML prefixes.
private final class WebDAVMultistatus: NSObject, XMLParserDelegate {
    private enum Scope: Equatable {
        case subject, directChildren, currentPrincipal, favoriteDescendants, versionItem, trashCollection, trashItem, sharingSubject
        case spaceBrowserLink, standardRoot
        case propertyUpdate(Tag)
        case originalSubject, openCloudLockReply, trashSummaryCollection(WebDAVTrashSummaryProfile)
        case trashTree(includesChildren: Bool)
        case versionCollection(WebDAVVersionProfile)
        case searchDescendants(arbiter: [String])
        case spaceNameDescendants(space: String)
        case tagReport(WebDAVTagReport), taggedFiles(NextcloudTag)
        var isVersion: Bool {
            switch self { case .versionCollection, .versionItem: true; default: false }
        }
        var isSearch: Bool {
            switch self { case .searchDescendants, .spaceNameDescendants, .taggedFiles: true; default: false }
        }
        var isTrash: Bool { self == .trashCollection || self == .trashItem }
        var isTrashTree: Bool {
            if case .trashTree = self { return true }
            return false
        }
        var selectedTag: NextcloudTag? { if case .taggedFiles(let tag) = self { tag } else { nil } }
        var tagReport: WebDAVTagReport? { if case .tagReport(let kind) = self { kind } else { nil } }
    }
    static let maximumBytes = 4 << 20
    static let maximumPropertyReplyBytes = 16 << 10
    private static let maximumResponses = 2_001 // The folder itself and up to 2,000 children.
    private static let maximumElements = 64_000
    private static let maximumTextBytes = 8_192

    private struct Tag: Hashable {
        let namespace: String
        let name: String
        static let result = Self(namespace: "DAV:", name: "multistatus")
        static let response = Self(namespace: "DAV:", name: "response")
        static let propstat = Self(namespace: "DAV:", name: "propstat")
        static let prop = Self(namespace: "DAV:", name: "prop")
        static let href = Self(namespace: "DAV:", name: "href")
        static let status = Self(namespace: "DAV:", name: "status")
        static let currentPrincipal = Self(namespace: "DAV:", name: "current-user-principal")
        static let resourceID = Self(namespace: "DAV:", name: "resource-id")
        static let currentPrivileges = Self(namespace: "DAV:", name: "current-user-privilege-set")
        static let privilege = Self(namespace: "DAV:", name: "privilege")
        static let bind = Self(namespace: "DAV:", name: "bind")
        static let type = Self(namespace: "DAV:", name: "resourcetype")
        static let collection = Self(namespace: "DAV:", name: "collection")
        static let length = Self(namespace: "DAV:", name: "getcontentlength")
        static let modified = Self(namespace: "DAV:", name: "getlastmodified")
        static let etag = Self(namespace: "DAV:", name: "getetag")
        static let fileID = Self(namespace: "http://owncloud.org/ns", name: "fileid")
        static let spaceName = Self(namespace: "http://owncloud.org/ns", name: "name")
        static let instanceFileID = Self(namespace: "http://owncloud.org/ns", name: "id")
        static let permissions = Self(namespace: "http://owncloud.org/ns", name: "permissions")
        static let quotaAvailable = Self(namespace: "DAV:", name: "quota-available-bytes")
        static let quotaUsed = Self(namespace: "DAV:", name: "quota-used-bytes")
        static let favorite = Self(namespace: "http://owncloud.org/ns", name: "favorite")
        static let spaceBrowserLink = Self(namespace: "http://owncloud.org/ns", name: "privatelink")
        static let ownerName = Self(namespace: "http://owncloud.org/ns", name: "owner-display-name")
        static let shareTypes = Self(namespace: "http://owncloud.org/ns", name: "share-types")
        static let shareType = Self(namespace: "http://owncloud.org/ns", name: "share-type")
        static let mountType = Self(namespace: "http://nextcloud.org/ns", name: "mount-type")
        static let sharePermissions = Self(namespace: "http://open-collaboration-services.org/ns", name: "share-permissions")
        static let systemTags = Self(namespace: "http://nextcloud.org/ns", name: "system-tags")
        static let systemTag = Self(namespace: "http://nextcloud.org/ns", name: "system-tag")
        static let tagTitle = Self(namespace: "http://owncloud.org/ns", name: "display-name")
        static let tagVisible = Self(namespace: "http://owncloud.org/ns", name: "user-visible")
        static let tagAssignable = Self(namespace: "http://owncloud.org/ns", name: "user-assignable")
        static let canAssignTag = Self(namespace: "http://owncloud.org/ns", name: "can-assign")
        static let fileLock = Self(namespace: "http://nextcloud.org/ns", name: "lock")
        static let lockOwnerKind = Self(namespace: "http://nextcloud.org/ns", name: "lock-owner-type")
        static let lockOwnerName = Self(namespace: "http://nextcloud.org/ns", name: "lock-owner-displayname")
        static let lockTime = Self(namespace: "http://nextcloud.org/ns", name: "lock-time")
        static let lockTimeout = Self(namespace: "http://nextcloud.org/ns", name: "lock-timeout")
        static let ownerID = Self(namespace: "http://owncloud.org/ns", name: "owner-id")
        static let discovery = Self(namespace: "DAV:", name: "lockdiscovery")
        static let activeLock = Self(namespace: "DAV:", name: "activelock")
        static let token = Self(namespace: "DAV:", name: "locktoken")
        static let lockRoot = Self(namespace: "DAV:", name: "lockroot")
        static let timeout = Self(namespace: "DAV:", name: "timeout")
        static let depth = Self(namespace: "DAV:", name: "depth")
        static let lockScope = Self(namespace: "DAV:", name: "lockscope")
        static let exclusive = Self(namespace: "DAV:", name: "exclusive")
        static let lockType = Self(namespace: "DAV:", name: "locktype")
        static let write = Self(namespace: "DAV:", name: "write")
        static let versionLabel = Self(namespace: "http://nextcloud.org/ns", name: "version-label")
        static let trashName = Self(namespace: "http://nextcloud.org/ns", name: "trashbin-filename")
        static let trashLocation = Self(namespace: "http://nextcloud.org/ns", name: "trashbin-original-location")
        static let deletionTime = Self(namespace: "http://nextcloud.org/ns", name: "trashbin-deletion-time")
        static let trashFields: Set<Self> = [.type, .length, .etag, .fileID, .instanceFileID, .trashName, .trashLocation, .deletionTime]
        static let summaryTrashName = Self(namespace: "http://owncloud.org/ns", name: "trashbin-original-filename")
        static let summaryTrashLocation = Self(namespace: "http://owncloud.org/ns", name: "trashbin-original-location")
        static let openCloudDeletionTime = Self(namespace: "http://owncloud.org/ns", name: "trashbin-delete-datetime")
        static let ownCloudDeletionTime = Self(namespace: "http://owncloud.org/ns", name: "trashbin-delete-timestamp")
        static let summaryTrashFields: Set<Self> = [.type, .length, .summaryTrashName, .summaryTrashLocation]
        static let sharingFields: Set<Self> = [.ownerName, .shareTypes, .shareType, .mountType, .sharePermissions, .systemTags,
            .systemTag, .fileLock, .lockOwnerKind, .lockOwnerName, .lockTime, .lockTimeout]
        static let selected: Set<Self> = [.type, .length, .modified, .etag, .fileID, .instanceFileID, .permissions,
            .quotaAvailable, .quotaUsed, .favorite]
        static let originalFields: Set<Self> = [.ownerID, .shareTypes, .mountType, .fileLock, .lockOwnerKind, .lockTimeout,
            .discovery, .timeout, .depth]
    }

    private struct Node {
        let tag: Tag
        var text = ""
        var children = 0
        var collections = 0
        var identifierHref: String?
        var privilegeCount = 0
        var canBind = false
        var shareKinds: [UInt8] = []
        var systemTags: [String] = []
        var tagIdentifier: String?
        var hasSelectedTag = false
        var content: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private struct PropertyStatus {
        var status: Int?
        var values: [Tag: Node] = [:]
    }

    private struct Resource {
        var href: String?
        var status: Int?
        var properties: [Tag: Node] = [:]
        var encountered: Set<Tag> = []
        var versionLabelStatus: Int?
    }

    private struct OriginalLockProjection {
        var token: String?
        var root: String?
        var timeout: String?
        var depth: String?
        var exclusive = false
        var write = false

        var openCloudToken: WebDAVWriteLockToken? {
            guard exclusive, write, let token else { return nil }
            return .init(openCloudHeader: "<" + token + ">")
        }

        var shortLeaseSeconds: Int? {
            guard let timeout, timeout.hasPrefix("Second-"), let seconds = Int(timeout.dropFirst(7)),
                  (1...WebDAVOriginalObservation.maximumLockSeconds).contains(seconds),
                  timeout == "Second-\(seconds)" else { return nil }
            return seconds
        }
    }

    private let server: WebDAVServer
    private let requested: [String]
    private let rootDepth: Int
    private let scope: Scope
    private let dateFormat: DateFormatter
    private var nodes: [Node] = []
    private var responseCount = 0
    private var elementCount = 0
    private var resource: Resource?
    private var properties: PropertyStatus?
    private var seen: Set<[String]> = []
    private var parent: WebDAVResource?
    private var sharing: NextcloudSharingDetails?
    private var reportedSpaceLink: String?
    private var original: Resource?
    private var originalLock = OriginalLockProjection()
    private var lockReplyDiscovery = false
    private var principal: String?
    private var standardRoot: (principal: String, resourceID: String, canBind: Bool)?
    private var children: [WebDAVResource] = []
    private var incomplete = false
    private var propertyUpdated = false
    private var foundVersionCollection = false
    private var versions: [WebDAVVersion] = []
    private var namespaceBindings: [String: [String]] = [:]
    private var tags: [NextcloudTag] = []
    private var foundTagCollection = false
    private var foundTrashCollection = false
    private var trash: [NextcloudTrashEntry] = []
    private var trashTreeRoot: NextcloudTrashTreeEntry?
    private var trashTreeChildren: [NextcloudTrashTreeEntry] = []
    private var trashSummary: [WebDAVTrashSummary] = []
    private var failure: WebDAVFailure?

    private init(server: WebDAVServer, requested: [String], rootDepth: Int, scope: Scope) {
        self.server = server
        self.requested = requested
        self.rootDepth = rootDepth
        self.scope = scope
        dateFormat = DateFormatter()
        dateFormat.locale = Locale(identifier: "en_US_POSIX")
        dateFormat.dateFormat = scope == .trashSummaryCollection(.openCloud) ? "EEE, dd MMM yyyy HH:mm:ss Z" : "EEE, dd MMM yyyy HH:mm:ss z"
    }

    static func decode(_ data: Data, on server: WebDAVServer, at requested: [String],
                       rootDepth: Int, includesChildren: Bool) throws -> WebDAVListing {
        let results = try parse(data, on: server, at: requested, rootDepth: rootDepth,
            scope: includesChildren ? .directChildren : .subject)
        guard let selfRow = results.parent else { throw WebDAVFailure.unexpectedReply }
        return .init(subject: selfRow, children: results.children, isIncomplete: results.incomplete)
    }

    static func decodeFavorites(_ data: Data, on server: WebDAVServer, filesRoot: [String]) throws
        -> (rows: [WebDAVResource], isIncomplete: Bool) {
        let results = try parse(data, on: server, at: filesRoot, rootDepth: filesRoot.count, scope: .favoriteDescendants)
        return (results.children, results.incomplete)
    }

    static func decodeCurrentPrincipal(_ data: Data, on server: WebDAVServer) throws -> String? {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let result = try parse(data, on: server, at: [], rootDepth: 0, scope: .currentPrincipal)
        guard result.responseCount == 1 else { throw WebDAVFailure.unexpectedReply }
        return result.principal
    }

    static func decodeStandardRoot(_ data: Data, on server: WebDAVServer) throws
        -> (principal: String, resourceID: String, canBind: Bool)? {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let result = try parse(data, on: server, at: [], rootDepth: 0, scope: .standardRoot)
        guard result.responseCount == 1 else { throw WebDAVFailure.unexpectedReply }
        return result.standardRoot
    }

    static func decodeSharing(_ data: Data, on server: WebDAVServer, at requested: [String], rootDepth: Int) throws
        -> (WebDAVResource, NextcloudSharingDetails) {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let result = try parse(data, on: server, at: requested, rootDepth: rootDepth, scope: .sharingSubject)
        guard result.responseCount == 1, let resource = result.parent else { throw WebDAVFailure.unexpectedReply }
        guard let sharing = result.sharing else { throw WebDAVFailure.sharingUnavailable }
        return (resource, sharing)
    }

    static func decodeSpaceBrowserLink(_ data: Data, on server: WebDAVServer, at requested: [String], rootDepth: Int) throws
        -> (WebDAVResource, String) {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let result = try parse(data, on: server, at: requested, rootDepth: rootDepth, scope: .spaceBrowserLink)
        guard result.responseCount == 1, let resource = result.parent else { throw WebDAVFailure.unexpectedReply }
        guard let link = result.reportedSpaceLink, !link.isEmpty else { throw WebDAVFailure.browserLinkUnavailable }
        return (resource, link)
    }

    static func decodeOriginal(_ data: Data, on server: WebDAVServer, at requested: [String], rootDepth: Int,
                               userID: String, on provider: WebDAVProvider) throws -> WebDAVOriginalObservation {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let result = try parse(data, on: server, at: requested, rootDepth: rootDepth, scope: .originalSubject)
        guard provider.usesClassicFileAPIs, result.responseCount == 1, let file = result.parent, let row = result.original,
              file.canReadOriginal(on: provider), try result.belongsToUnsharedAccount(row, userID: userID, checkingNextcloudMount: provider == .nextcloud),
              let discovery = row.properties[.discovery], discovery.content.isEmpty else { throw WebDAVFailure.originalSaveUnavailable }
        let vacancyReported: Bool
        let allowedLease: Bool
        if provider == .nextcloud {
            guard let locked = row.properties[.fileLock], locked.children == 0 else { throw WebDAVFailure.originalSaveUnavailable }
            vacancyReported = ["", "0", "false"].contains(locked.content)
            allowedLease = try ["1", "true"].contains(locked.content) && result.value(.lockOwnerKind, in: row) == "2"
        } else {
            vacancyReported = true
            allowedLease = result.originalLock.depth == "0"
        }
        let lock: WebDAVOriginalObservation.Lock
        let projection = result.originalLock
        if vacancyReported, discovery.children == 0 {
            lock = .unlocked
        } else if allowedLease, discovery.children == 1,
                  projection.exclusive, projection.write, let root = projection.root,
                  matchesLockRoot(root, of: requested, on: server), let value = projection.token,
                  let token = WebDAVWriteLockToken("<" + value + ">") {
            let reportedSeconds = provider == .nextcloud ? try result.value(.lockTimeout, in: row).flatMap(Int.init)
                : WebDAVOriginalObservation.maximumLockSeconds
            let davSeconds = projection.timeout.flatMap { text in
                text.hasPrefix("Second-") ? Int(text.dropFirst(7)) : nil
            }
            let allowed = 1...WebDAVOriginalObservation.maximumLockSeconds
            let seconds: Int? = if let reportedSeconds, let davSeconds,
                                   allowed.contains(reportedSeconds), (1...reportedSeconds).contains(davSeconds) { davSeconds }
                else { nil }
            lock = .token(token, seconds: seconds)
        } else {
            lock = .other
        }
        return .init(file: file, lock: lock)
    }

    static func decodeOpenCloudOriginal(_ data: Data, id: String, on server: WebDAVServer, at route: [String]) throws
        -> WebDAVOriginalObservation {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let result = try parse(data, on: server, at: route, rootDepth: route.count, scope: .originalSubject)
        guard result.responseCount == 1, let file = result.parent, let row = result.original,
              file.canReadOriginal(on: .openCloud), file.spaceBrowserFileID == id else { throw WebDAVFailure.changed }
        let lock: WebDAVOriginalObservation.Lock
        // Stock OpenCloud omits lockdiscovery when it reports no lock. Only a
        // positive, exact token is authority for a conditional write or unlock.
        if row.properties[.discovery].map({ $0.children == 0 && $0.content.isEmpty }) ?? true {
            lock = .unlocked
        } else if let discovery = row.properties[.discovery], discovery.children == 1, discovery.content.isEmpty,
                  let observed = result.originalLock.openCloudToken {
            lock = .token(observed, seconds: result.originalLock.shortLeaseSeconds)
        } else {
            lock = .other
        }
        return .init(file: file, lock: lock)
    }

    static func decodeOpenCloudLockReply(_ data: Data, token: WebDAVWriteLockToken, on server: WebDAVServer) throws -> Int {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let result = try parse(data, on: server, at: [], rootDepth: 0, scope: .openCloudLockReply)
        let lock = result.originalLock
        guard result.lockReplyDiscovery, lock.depth == "0", lock.openCloudToken == token,
              let seconds = lock.shortLeaseSeconds else { throw WebDAVFailure.originalSaveUnavailable }
        return seconds
    }

    static func decodeOwnedLocation(_ data: Data, on server: WebDAVServer, at requested: [String], rootDepth: Int,
                                    userID: String, folder: Bool, on provider: WebDAVProvider) throws -> WebDAVResource {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let result = try parse(data, on: server, at: requested, rootDepth: rootDepth, scope: .originalSubject)
        guard result.responseCount == 1, let resource = result.parent, let row = result.original, resource.isFolder == folder,
              (folder ? resource.isIdentifiedUnsharedFolder : resource.identifiesUnsharedFile(on: provider)),
              try result.belongsToUnsharedAccount(row, userID: userID, checkingNextcloudMount: provider == .nextcloud)
        else { throw WebDAVFailure.changed }
        return resource
    }

    static func decodeOwnCloudPublicLinkSource(_ data: Data, on server: WebDAVServer, at requested: [String],
                                             rootDepth: Int, userID: String) throws -> WebDAVResource {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let result = try parse(data, on: server, at: requested, rootDepth: rootDepth, scope: .originalSubject)
        guard result.responseCount == 1, let resource = result.parent, let row = result.original,
              resource.publicLinkFileID(on: .ownCloudServer) != nil,
              try result.value(.ownerID, in: row).flatMap(WebDAVServer.wireSegment) == userID
        else { throw WebDAVFailure.changed }
        return resource
    }

    private func belongsToUnsharedAccount(_ row: Resource, userID: String, checkingNextcloudMount: Bool = true) throws -> Bool {
        guard try value(.ownerID, in: row).flatMap(WebDAVServer.wireSegment) == userID,
              let shares = row.properties[.shareTypes], shares.children == 0, shares.content.isEmpty else { return false }
        guard checkingNextcloudMount else { return true }
        return row.properties[.mountType].map { $0.children == 0 && $0.content.isEmpty } == true
    }

    private static func matchesLockRoot(_ value: String, of requested: [String], on server: WebDAVServer) -> Bool {
        guard !value.hasSuffix("/") else { return false }
        if let route = try? server.hrefPath(value) { return route == requested }
        // Nextcloud Files Lock can return a decoded absolute path here.
        // Compare it to the checked route. Never resolve it or use it for a request.
        guard value.hasPrefix("/"), !value.hasPrefix("//"), !value.contains("%"), !value.contains("?"), !value.contains("#"),
              let expected = try? server.endpoint(requested).path(percentEncoded: false) else { return false }
        return value.utf8.elementsEqual(expected.utf8)
    }

    static func decodeSearch(_ data: Data, on server: WebDAVServer, at requested: [String], rootDepth: Int,
                             arbiter: [String], limit: Int) throws -> (rows: [WebDAVResource], isIncomplete: Bool) {
        let results = try parse(data, on: server, at: requested, rootDepth: rootDepth, scope: .searchDescendants(arbiter: arbiter))
        return (results.children, results.incomplete || results.responseCount > limit)
    }

    static func decodeSpaceNameSearch(_ data: Data, on server: WebDAVServer, at requested: [String], space: String) throws
        -> (rows: [WebDAVResource], isIncomplete: Bool) {
        let result = try parse(data, on: server, at: requested, rootDepth: requested.count, scope: .spaceNameDescendants(space: space))
        guard Set(result.children.compactMap(\.fileID)).count == result.children.count else { throw WebDAVFailure.unexpectedReply }
        return (result.children, result.incomplete)
    }

    static func decodeTags(_ data: Data, on server: WebDAVServer, at route: [String], kind: WebDAVTagReport) throws
        -> (tags: [NextcloudTag], isIncomplete: Bool) {
        let report = try parse(data, on: server, at: route, rootDepth: route.count, scope: .tagReport(kind))
        guard kind == .definition ? report.tags.count == 1 : report.foundTagCollection else { throw WebDAVFailure.tagsUnavailable }
        return (report.tags.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }, report.incomplete)
    }

    static func decodeTaggedFiles(_ data: Data, on server: WebDAVServer, filesRoot: [String], tag: NextcloudTag,
                                  limit: Int) throws -> (rows: [WebDAVResource], isIncomplete: Bool) {
        let report = try parse(data, on: server, at: filesRoot, rootDepth: filesRoot.count, scope: .taggedFiles(tag))
        return (Array(report.children.prefix(limit)), report.incomplete || report.responseCount > limit)
    }

    static func checkFavoriteUpdate(_ data: Data, on server: WebDAVServer, at route: [String], rootDepth: Int) throws {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let results = try parse(data, on: server, at: route, rootDepth: rootDepth, scope: .propertyUpdate(.favorite))
        guard results.propertyUpdated else { throw WebDAVFailure.unexpectedReply }
    }

    static func checkVersionLabelUpdate(_ data: Data, on server: WebDAVServer, at route: [String]) throws {
        guard data.count <= maximumPropertyReplyBytes else { throw WebDAVFailure.responseLimit }
        let result = try parse(data, on: server, at: route, rootDepth: route.count - 1, scope: .propertyUpdate(.versionLabel))
        guard result.responseCount == 1, result.propertyUpdated, !result.incomplete else { throw WebDAVFailure.unexpectedReply }
    }

    static func decodeVersions(_ data: Data, on server: WebDAVServer, at route: [String], includesChildren: Bool,
                               profile: WebDAVVersionProfile) throws
        -> (rows: [WebDAVVersion], isIncomplete: Bool) {
        let result = try parse(data, on: server, at: route, rootDepth: route.count,
            scope: includesChildren ? .versionCollection(profile) : .versionItem)
        guard includesChildren ? result.foundVersionCollection : result.versions.count == 1 else {
            throw WebDAVFailure.unexpectedReply
        }
        let visibleLimit = 128
        let visible = result.versions.sorted { $0.timestamp > $1.timestamp }.prefix(visibleLimit)
        return (Array(visible), result.incomplete || result.versions.count > visibleLimit)
    }

    static func decodeTrash(_ data: Data, on server: WebDAVServer, at route: [String]) throws
        -> (rows: [NextcloudTrashEntry], isIncomplete: Bool) {
        let result = try parse(data, on: server, at: route, rootDepth: route.count, scope: .trashCollection)
        guard result.foundTrashCollection else { throw WebDAVFailure.trashUnavailable }
        let sorted = result.trash.sorted { $0.deletedAt > $1.deletedAt }
        return (sorted, result.incomplete)
    }

    static func decodeTrashItem(_ data: Data, on server: WebDAVServer, at route: [String]) throws -> NextcloudTrashEntry {
        let result = try parse(data, on: server, at: route, rootDepth: route.count - 1, scope: .trashItem)
        guard !result.incomplete, result.trash.count == 1, let item = result.trash.first else { throw WebDAVFailure.changed }
        return item
    }

    static func decodeTrashTree(_ data: Data, on server: WebDAVServer, at route: [String], rootDepth: Int,
                                includesChildren: Bool) throws -> NextcloudTrashTreeListing {
        let result = try parse(data, on: server, at: route, rootDepth: rootDepth, scope: .trashTree(includesChildren: includesChildren))
        guard !result.incomplete, let root = result.trashTreeRoot else { throw WebDAVFailure.changed }
        return .init(root: root, children: result.trashTreeChildren)
    }

    static func decodeTrashSummary(_ data: Data, on server: WebDAVServer, at route: [String], profile: WebDAVTrashSummaryProfile) throws
        -> (rows: [WebDAVTrashSummary], isIncomplete: Bool) {
        let result = try parse(data, on: server, at: route, rootDepth: route.count, scope: .trashSummaryCollection(profile))
        guard result.foundTrashCollection else { throw WebDAVFailure.trashUnavailable }
        return (result.trashSummary.sorted { $0.deletedAt > $1.deletedAt }, result.incomplete)
    }

    private static func parse(_ data: Data, on server: WebDAVServer, at requested: [String], rootDepth: Int,
                              scope: Scope) throws -> WebDAVMultistatus {
        let delegate = WebDAVMultistatus(server: server, requested: requested, rootDepth: rootDepth, scope: scope)
        let parsed = try WebDAVXML.parse(data, maximumBytes: maximumBytes, projecting: delegate,
                                        reportingPrefixes: scope.selectedTag != nil)
        if let failure = delegate.failure { throw failure }
        guard parsed, delegate.nodes.isEmpty else { throw WebDAVFailure.unexpectedReply }
        return delegate
    }

    func parser(_ parser: XMLParser, didStartMappingPrefix prefix: String, toURI namespaceURI: String) {
        if scope.selectedTag != nil { namespaceBindings[prefix, default: []].append(namespaceURI) }
    }

    func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
        guard namespaceBindings[prefix]?.popLast() != nil else { return }
        if namespaceBindings[prefix]?.isEmpty == true { namespaceBindings.removeValue(forKey: prefix) }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName: String?, attributes attributeDict: [String: String]) {
        elementCount += 1
        guard nodes.count < 24, elementCount <= Self.maximumElements else { return stop(parser, because: .responseLimit) }
        if Task.isCancelled { return parser.abortParsing() }
        let tag = Tag(namespace: namespaceURI ?? "", name: elementName)
        let root: Tag = scope == .openCloudLockReply ? .prop : .result
        if nodes.isEmpty && tag != root { return stop(parser) }
        if nodes.count == 1, nodes[0].tag == .result, tag == .response {
            responseCount += 1
            guard responseCount <= Self.maximumResponses else { return stop(parser, because: .responseLimit) }
            resource = Resource()
        }
        if nodes.count == 2, nodes[1].tag == .response, tag == .propstat { properties = PropertyStatus() }
        if let index = nodes.indices.last {
            nodes[index].children += 1
            if tag == .collection { nodes[index].collections += 1 }
        }
        var node = Node(tag: tag)
        if scope.selectedTag != nil, tag == .systemTag {
            let supported = attributeDict.compactMap { key, value -> String? in
                let parts = key.split(separator: ":", omittingEmptySubsequences: false)
                guard parts.count == 2, parts[1] == "id", namespaceBindings[String(parts[0])]?.last == Tag.instanceFileID.namespace,
                      NextcloudTag.validID(value) else { return nil }
                return value
            }
            if supported.count == 1 { node.tagIdentifier = supported.first }
        }
        nodes.append(node)
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard let index = nodes.indices.last else { return }
        let tag = nodes[index].tag
        guard tag == .href || tag == .status || recognizes(tag)
                || scope == .standardRoot && (tag == .bind || tag == .privilege) else { return }
        guard nodes[index].text.utf8.count + string.utf8.count <= Self.maximumTextBytes else {
            return stop(parser, because: .responseLimit)
        }
        nodes[index].text += string
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        guard let text = String(data: CDATABlock, encoding: .utf8) else { return stop(parser) }
        self.parser(parser, foundCharacters: text)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let node = nodes.popLast() else { return stop(parser) }
        let context = nodes.map(\.tag)
        if scope == .openCloudLockReply {
            let prefix: [Tag] = [.prop, .discovery, .activeLock]
            if context == [.prop], node.tag == .discovery {
                guard !lockReplyDiscovery, node.children == 1, node.content.isEmpty else { return stop(parser) }
                lockReplyDiscovery = true
            }
            if context.starts(with: prefix) {
                do { try noteOriginalLock(node, path: Array(context.dropFirst(prefix.count)) + [node.tag]) }
                catch { return stop(parser) }
            }
            return
        }
        if scope == .originalSubject {
            let prefix: [Tag] = [.result, .response, .propstat, .prop, .discovery, .activeLock]
            if context.starts(with: prefix) {
                do { try noteOriginalLock(node, path: Array(context.dropFirst(prefix.count)) + [node.tag]) }
                catch { return stop(parser) }
            }
        }
        if context == [.result, .response], node.tag == .href {
            guard resource?.href == nil, node.children == 0, !node.content.isEmpty else { return stop(parser) }
            resource?.href = node.content
        } else if context == [.result, .response], node.tag == .status {
            guard resource?.status == nil, let status = Self.status(node) else { return stop(parser) }
            resource?.status = status
        } else if context == [.result, .response, .propstat], node.tag == .status {
            guard properties?.status == nil, let status = Self.status(node) else { return stop(parser) }
            properties?.status = status
        } else if node.tag == .href,
                  (scope == .currentPrincipal || scope == .standardRoot)
                    && context == [.result, .response, .propstat, .prop, .currentPrincipal]
                    || scope == .standardRoot && context == [.result, .response, .propstat, .prop, .resourceID] {
            guard let index = nodes.indices.last, nodes[index].identifierHref == nil, node.children == 0,
                  !node.content.isEmpty else { return stop(parser) }
            nodes[index].identifierHref = node.content
        } else if scope == .standardRoot, node.tag == .bind,
                  context == [.result, .response, .propstat, .prop, .currentPrivileges, .privilege] {
            guard let index = nodes.indices.last, !nodes[index].canBind, node.children == 0, node.content.isEmpty else { return stop(parser) }
            nodes[index].canBind = true
        } else if scope == .standardRoot, node.tag == .privilege,
                  context == [.result, .response, .propstat, .prop, .currentPrivileges] {
            guard let index = nodes.indices.last, node.children == 1, node.content.isEmpty,
                  !node.canBind || !nodes[index].canBind else { return stop(parser) }
            nodes[index].privilegeCount += 1
            nodes[index].canBind = nodes[index].canBind || node.canBind
        } else if scope == .sharingSubject, context == [.result, .response, .propstat, .prop, .shareTypes], node.tag == .shareType {
            guard let index = nodes.indices.last, nodes[index].shareKinds.count < 64, node.children == 0,
                  let code = UInt8(node.content), String(code) == node.content else { return stop(parser) }
            nodes[index].shareKinds.append(code)
        } else if context == [.result, .response, .propstat, .prop, .systemTags], node.tag == .systemTag {
            if let selected = scope.selectedTag, let index = nodes.indices.last, node.children == 0,
               node.tagIdentifier == selected.id, node.text.utf8.elementsEqual(selected.name.utf8) {
                nodes[index].hasSelectedTag = true
            }
            if let index = nodes.indices.last, nodes[index].systemTags.count < 64, node.children == 0,
               scope == .sharingSubject, !node.content.isEmpty, WebDAVServer.validCredential(node.text, limit: 256) {
                nodes[index].systemTags.append(node.text)
            }
        } else if context == [.result, .response, .propstat, .prop], recognizes(node.tag) {
            guard properties?.values[node.tag] == nil else { return stop(parser) }
            properties?.values[node.tag] = node
        } else if context == [.result, .response], node.tag == .propstat {
            guard let properties, let status = properties.status else { return stop(parser) }
            for (key, value) in properties.values {
                guard resource?.encountered.insert(key).inserted == true else { return stop(parser) }
                if status == 200 { resource?.properties[key] = value }
                if scope.isVersion, key == .versionLabel { resource?.versionLabelStatus = status }
            }
            self.properties = nil
        } else if context == [.result], node.tag == .response {
            do { try noteResource() }
            catch let failure as WebDAVFailure { stop(parser, because: failure) }
            catch { stop(parser) }
            resource = nil
        }
    }

    private func noteOriginalLock(_ node: Node, path: [Tag]) throws {
        func scalar(_ stored: String?) throws -> String {
            guard stored == nil, node.children == 0, !node.content.isEmpty else { throw WebDAVFailure.unexpectedReply }
            return node.content
        }
        switch path {
        case [.token, .href]: originalLock.token = try scalar(originalLock.token)
        case [.lockRoot, .href]: originalLock.root = try scalar(originalLock.root)
        case [.timeout]: originalLock.timeout = try scalar(originalLock.timeout)
        case [.depth]: originalLock.depth = try scalar(originalLock.depth)
        case [.lockScope, .exclusive]:
            guard !originalLock.exclusive, node.children == 0, node.content.isEmpty else { throw WebDAVFailure.unexpectedReply }
            originalLock.exclusive = true
        case [.lockType, .write]:
            guard !originalLock.write, node.children == 0, node.content.isEmpty else { throw WebDAVFailure.unexpectedReply }
            originalLock.write = true
        case [.lockScope], [.lockType], [.token], [.lockRoot]:
            guard node.children == 1, node.content.isEmpty else { throw WebDAVFailure.unexpectedReply }
        default: break
        }
    }

    private func noteResource() throws {
        guard let resource, let href = resource.href else { throw WebDAVFailure.unexpectedReply }
        let fullPath = try server.hrefPath(href)
        if let kind = scope.tagReport { try noteTag(resource, at: fullPath, kind: kind); return }
        if case .searchDescendants(let arbiter) = scope, fullPath == arbiter, resource.status == 507,
           resource.encountered.isEmpty, seen.insert(fullPath).inserted {
            incomplete = true
            return
        }
        let maximumDepth = switch scope {
        case .subject, .currentPrincipal, .propertyUpdate, .versionItem, .trashItem, .sharingSubject, .originalSubject, .openCloudLockReply,
             .spaceBrowserLink, .standardRoot: 0
        case .directChildren, .versionCollection, .trashCollection, .trashSummaryCollection, .tagReport: 1
        case .trashTree(let children): children ? 1 : 0
        case .favoriteDescendants, .spaceNameDescendants, .taggedFiles: 32
        case .searchDescendants: rootDepth + 32 - requested.count
        }
        // OpenCloud's Reva response uses the exact file meta route as the
        // collection row; version children still include the /v segment.
        let isOpenCloudVersionParent: Bool
        if case .versionCollection(.openCloud) = scope {
            isOpenCloudVersionParent = fullPath == Array(requested.dropLast())
        } else { isOpenCloudVersionParent = false }
        guard isOpenCloudVersionParent || fullPath.starts(with: requested) && fullPath.count <= requested.count + maximumDepth,
              seen.insert(fullPath).inserted else { throw WebDAVFailure.unexpectedReply }
        let isParent = isOpenCloudVersionParent || fullPath == requested
        if scope == .favoriteDescendants && isParent { return }
        if let status = resource.status, status != 200 {
            if scope == .currentPrincipal, [403, 404].contains(status), resource.properties.isEmpty { return }
            if isParent { throw WebDAVFailure.status(status) }
            guard (400...499).contains(status), resource.properties.isEmpty else { throw WebDAVFailure.unexpectedReply }
            incomplete = true
            return
        }
        if scope == .currentPrincipal || scope == .standardRoot {
            if let property = resource.properties[.currentPrincipal], property.children == 1, property.content.isEmpty,
               let href = property.identifierHref { principal = server.principalPath(href) }
            if scope == .standardRoot, let principal,
               let type = resource.properties[.type], type.children == 1, type.collections == 1, type.content.isEmpty,
               let identity = resource.properties[.resourceID], identity.children == 1, identity.content.isEmpty,
               let uri = identity.identifierHref, (1...1_024).contains(uri.utf8.count),
               uri.utf8.allSatisfy({ (33...126).contains($0) }),
               let parts = URLComponents(string: uri, encodingInvalidCharacters: false), parts.scheme != nil,
               parts.user == nil, parts.password == nil {
                let privileges = resource.properties[.currentPrivileges]
                if let privileges {
                    guard privileges.children == privileges.privilegeCount, privileges.content.isEmpty else {
                        throw WebDAVFailure.unexpectedReply
                    }
                }
                // The resource ID is only an opaque equality witness. No request uses it as a URL.
                standardRoot = (principal, uri, privileges?.canBind == true)
            }
            return
        }
        if scope.isSearch && isParent { return }
        if case .propertyUpdate(let expected) = scope {
            guard resource.encountered == [expected], let property = resource.properties[expected], property.children == 0 else {
                throw WebDAVFailure.unexpectedReply
            }
            propertyUpdated = true
            return
        }
        guard let type = resource.properties[.type], type.content.isEmpty,
              type.children == 0 || type.collections == 1 else { throw WebDAVFailure.unexpectedReply }
        let isFolder = type.collections == 1
        if scope.isVersion {
            try noteVersion(resource, path: fullPath, isFolder: isFolder, isParent: isParent)
            return
        }
        if scope.isTrash {
            guard type.children == (isFolder ? 1 : 0) else { throw WebDAVFailure.unexpectedReply }
            try noteTrash(resource, path: fullPath, isFolder: isFolder, isParent: isParent)
            return
        }
        if scope.isTrashTree {
            guard type.children == (isFolder ? 1 : 0) else { throw WebDAVFailure.unexpectedReply }
            try noteTrashTree(resource, path: Array(fullPath.dropFirst(rootDepth)), isFolder: isFolder, isParent: isParent)
            return
        }
        if case .trashSummaryCollection(let profile) = scope {
            guard type.children == (isFolder ? 1 : 0) else { throw WebDAVFailure.unexpectedReply }
            try noteTrashSummary(resource, at: fullPath, isFolder: isFolder, isParent: isParent, profile: profile)
            return
        }
        guard !isParent || scope == .subject || scope == .sharingSubject || scope == .originalSubject || scope == .spaceBrowserLink || isFolder else {
            throw WebDAVFailure.changed
        }
        let rawLength = try value(.length, in: resource)
        let size = rawLength.flatMap { text in
            text.utf8.allSatisfy({ (48...57).contains($0) }) ? Int64(text) : nil
        }
        let rawTag = try value(.etag, in: resource)
        let etag = rawTag.flatMap(WebDAVETag.init)
        guard rawLength == nil || size != nil, rawTag == nil || etag != nil else { throw WebDAVFailure.unexpectedReply }
        let fileID = try value(.fileID, in: resource)
        let instanceFileID = try value(.instanceFileID, in: resource)
        let permissions = try value(.permissions, in: resource)
        guard fileID.map(WebDAVResource.validFileID) ?? true, instanceFileID.map(WebDAVResource.validFileID) ?? true,
              permissions.map({ $0.utf8.count <= 64 && $0.utf8.allSatisfy({ (65...90).contains($0) }) }) ?? true else {
            throw WebDAVFailure.unexpectedReply
        }
        let modified = try value(.modified, in: resource).flatMap { dateFormat.date(from: $0) }
        let available = try value(.quotaAvailable, in: resource).flatMap { Int64($0) }
        let used = try value(.quotaUsed, in: resource).flatMap { Int64($0) }.flatMap { $0 >= 0 ? $0 : nil }
        let favorite: Bool? = switch try value(.favorite, in: resource) {
        case "1": true
        case "0": false
        default: nil
        }
        if scope == .favoriteDescendants, favorite != true || fileID == nil {
            incomplete = true
            return
        }
        if case .spaceNameDescendants(let space) = scope {
            guard let fileID, WebDAVResource.fileID(fileID, belongsToSpace: space),
                  let leaf = fullPath.last?.removingPercentEncoding, let name = resource.properties[.spaceName], name.children == 0,
                  name.text.utf8.elementsEqual(leaf.utf8) else { throw WebDAVFailure.unexpectedReply }
        } else if scope.isSearch, fileID == nil || instanceFileID == nil {
            incomplete = true
            return
        }
        if scope.selectedTag != nil, resource.properties[.systemTags]?.hasSelectedTag != true {
            incomplete = true
            return
        }
        let result = WebDAVResource(path: Array(fullPath.dropFirst(rootDepth)), isFolder: isFolder,
            byteCount: isFolder ? nil : size, modifiedAt: modified, etag: etag, fileID: fileID,
            instanceFileID: instanceFileID, permissions: permissions, quotaAvailable: available, quotaUsed: used, isFavorite: favorite)
        if isParent {
            parent = result
            if scope == .sharingSubject { sharing = try makeSharingDetails(resource) }
            if scope == .originalSubject { original = resource }
            if scope == .spaceBrowserLink { reportedSpaceLink = try value(.spaceBrowserLink, in: resource) }
        }
        else { children.append(result) }
    }

    private func makeSharingDetails(_ row: Resource) throws -> NextcloudSharingDetails? {
        let owner = try value(.ownerName, in: row).flatMap { WebDAVServer.validCredential($0, limit: 240) ? $0 : nil }
        let mount: NextcloudSharingDetails.Location?
        if let node = row.properties[.mountType] {
            guard node.children == 0 else { throw WebDAVFailure.unexpectedReply }
            mount = .init(rawValue: node.content)
        } else { mount = nil }
        let kinds: [NextcloudSharingDetails.Kind]?
        if let report = row.properties[.shareTypes] {
            guard report.content.isEmpty, report.children == report.shareKinds.count else { throw WebDAVFailure.unexpectedReply }
            let distinct = Set(report.shareKinds.map { NextcloudSharingDetails.Kind(rawValue: Int($0)) ?? .other })
            kinds = distinct.sorted { $0.rawValue < $1.rawValue }
        } else { kinds = nil }
        let permissions = try value(.sharePermissions, in: row).flatMap { text -> NextcloudSharingDetails.SharePermissions? in
            guard let bits = UInt8(text), bits <= 31, String(bits) == text else { return nil }
            return .init(rawValue: bits)
        }
        let tags = row.properties[.systemTags].flatMap { property in
            property.content.isEmpty && property.children == property.systemTags.count ? property.systemTags : nil
        }
        let lock = fileLock(in: row)
        guard owner != nil || mount != nil || kinds != nil || permissions != nil || tags != nil || lock != nil else { return nil }
        return .init(owner: owner, location: mount, kinds: kinds, sharePermissions: permissions, systemTags: tags, fileLock: lock)
    }

    private func fileLock(in row: Resource) -> NextcloudSharingDetails.FileLock? {
        guard let property = row.properties[.fileLock], property.children == 0 else { return nil }
        let kind = row.properties[.lockOwnerKind], owner = row.properties[.lockOwnerName]
        let time = row.properties[.lockTime], timeout = row.properties[.lockTimeout]
        switch property.content {
        case "", "0", "false":
            // Sabre serializes the bundled plugin's explicit false as an empty element.
            guard [kind, owner].compactMap({ $0 }).allSatisfy({ $0.children == 0 && $0.content.isEmpty }),
                  [time, timeout].compactMap({ $0 }).allSatisfy({
                      $0.children == 0 && ($0.content.isEmpty || $0.content == "0")
                  }) else { return nil }
            return .unlocked
        case "1", "true":
            let ownerKind = kind.flatMap { $0.children == 0 ? NextcloudSharingDetails.FileLock.OwnerKind(rawValue: $0.content) : nil }
            let displayName = owner.flatMap {
                $0.children == 0 && WebDAVServer.validCredential($0.content, limit: 240) ? $0.content : nil
            }
            let creation = lockSeconds(time).flatMap { $0 > 0 ? $0 : nil }
            let expiration: NextcloudSharingDetails.FileLock.Expiration?
            if let lifetime = lockSeconds(timeout) {
                if lifetime == 0 { expiration = .noExpiry }
                else if let creation, creation <= Self.latestLockTimestamp - lifetime {
                    expiration = .at(Date(timeIntervalSince1970: TimeInterval(creation + lifetime)))
                } else { expiration = nil }
            } else { expiration = nil }
            return .locked(kind: ownerKind, displayName: displayName,
                           createdAt: creation.map { Date(timeIntervalSince1970: TimeInterval($0)) }, expiration: expiration)
        default: return nil
        }
    }

    private static let latestLockTimestamp: Int64 = 253_402_300_799 // 9999-12-31 UTC

    private func lockSeconds(_ element: Node?) -> Int64? {
        guard let element, element.children == 0, let integer = Int64(element.content),
              (0...Self.latestLockTimestamp).contains(integer), String(integer) == element.content else { return nil }
        return integer
    }

    private func recognizes(_ tag: Tag) -> Bool {
        if scope == .currentPrincipal { return tag == .currentPrincipal }
        if scope == .standardRoot { return [.type, .currentPrincipal, .resourceID, .currentPrivileges].contains(tag) }
        if scope.isTrash || scope.isTrashTree { return Tag.trashFields.contains(tag) }
        if case .trashSummaryCollection(let profile) = scope {
            if Tag.summaryTrashFields.contains(tag) { return true }
            return profile == .openCloud ? tag == .openCloudDeletionTime : tag == .ownCloudDeletionTime || tag == .etag
        }
        if scope == .sharingSubject { return Tag.selected.contains(tag) || Tag.sharingFields.contains(tag) }
        if scope == .spaceBrowserLink { return Tag.selected.contains(tag) || tag == .spaceBrowserLink }
        if case .spaceNameDescendants = scope { return [.type, .length, .modified, .fileID, .spaceName].contains(tag) }
        if scope == .originalSubject || scope == .openCloudLockReply { return Tag.selected.contains(tag) || Tag.originalFields.contains(tag) }
        if let kind = scope.tagReport {
            return [.type, .instanceFileID, .tagTitle, .tagVisible].contains(tag)
                || kind != .assigned && [.tagAssignable, .canAssignTag].contains(tag)
        }
        if scope.selectedTag != nil { return Tag.selected.contains(tag) || tag == .systemTags || tag == .systemTag }
        return scope == .propertyUpdate(.versionLabel) || Tag.selected.contains(tag) || scope.isVersion && tag == .versionLabel
    }

    private func noteTag(_ row: Resource, at path: [String], kind: WebDAVTagReport) throws {
        let isRoot = kind != .definition && path == requested
        let canonical = kind == .assigned ? Array(requested.dropLast()) + ["systemtags"] : requested
        let isTag = kind == .definition ? path == requested : path.count == canonical.count + 1 && path.starts(with: canonical)
        guard isRoot || isTag,
              seen.insert(path).inserted else { throw WebDAVFailure.unexpectedReply }
        let requiresCollection = isRoot || kind == .assigned
        guard row.status == nil || row.status == 200, let type = row.properties[.type],
              type.content.isEmpty, type.children == type.collections, type.collections <= 1,
              !requiresCollection || type.collections == 1
        else { throw WebDAVFailure.tagsUnavailable }
        if isRoot { foundTagCollection = true; return }
        let visibility = try value(.tagVisible, in: row)
        guard kind == .relations || visibility == "true" else { return }
        guard let id = try value(.instanceFileID, in: row), id == path.last, NextcloudTag.validID(id) else {
            throw WebDAVFailure.unexpectedReply
        }
        guard tags.count < 128 else { incomplete = true; return }
        if visibility != "true" {
            tags.append(.init(id: id, name: ""))
            return
        }
        guard let name = row.properties[.tagTitle], name.children == 0, !name.content.isEmpty,
              WebDAVServer.validCredential(name.text, limit: 256) else { throw WebDAVFailure.unexpectedReply }
        let assignable = try value(.tagAssignable, in: row) == "true"
        let canAssign = try value(.canAssignTag, in: row) == "true"
        tags.append(.init(id: id, name: name.text, isAssignable: assignable && canAssign))
    }

    private func noteTrash(_ row: Resource, path: [String], isFolder: Bool, isParent: Bool) throws {
        if scope == .trashCollection && isParent {
            guard isFolder else { throw WebDAVFailure.trashUnavailable }
            foundTrashCollection = true
            return
        }
        guard let name = try value(.trashName, in: row), let stamp = try value(.deletionTime, in: row),
              let seconds = Int64(stamp), (1...253_402_300_799).contains(seconds), String(seconds) == stamp,
              let expected = WebDAVServer.wireSegment(name + ".d" + stamp), expected == path.last else {
            incomplete = true
            return
        }
        let original = try value(.trashLocation, in: row).flatMap {
            WebDAVServer.validCredential($0, limit: 1_024) ? $0 : nil
        }
        let size = try value(.length, in: row).flatMap { text -> Int64? in
            guard text.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return Int64(text)
        }
        let fileID = try value(.fileID, in: row).flatMap { WebDAVResource.validFileID($0) ? $0 : nil }
        let instanceID = try value(.instanceFileID, in: row).flatMap { WebDAVResource.validFileID($0) ? $0 : nil }
        let tag = try value(.etag, in: row).flatMap(WebDAVETag.init)
        trash.append(.init(name: name, isFolder: isFolder, byteCount: isFolder ? nil : size,
            deletedAt: Date(timeIntervalSince1970: TimeInterval(seconds)), originalLocation: original,
            leaf: expected, fileID: fileID, instanceID: instanceID, tag: tag))
    }

    private func noteTrashTree(_ row: Resource, path: [String], isFolder: Bool, isParent: Bool) throws {
        guard !path.isEmpty, let fileID = try value(.fileID, in: row), WebDAVResource.validFileID(fileID),
              let instanceID = try value(.instanceFileID, in: row), WebDAVResource.validFileID(instanceID) else {
            throw WebDAVFailure.folderDownloadUnavailable
        }
        let version = try value(.etag, in: row)
        guard version.map({ WebDAVServer.validCredential($0, limit: 512) }) != false else { throw WebDAVFailure.unexpectedReply }
        let bytes = try value(.length, in: row).flatMap { text in
            text.utf8.allSatisfy { (48...57).contains($0) } ? Int64(text) : nil
        }
        if !isFolder, bytes == nil { throw WebDAVFailure.folderDownloadUnavailable }
        let item = NextcloudTrashTreeEntry(path: path, isFolder: isFolder, byteCount: isFolder ? nil : bytes, fileID: fileID,
            instanceID: instanceID, version: version, name: try value(.trashName, in: row),
            location: try value(.trashLocation, in: row), deleted: try value(.deletionTime, in: row))
        if isParent { trashTreeRoot = item }
        else {
            guard trashTreeChildren.count < CloudFolderDownloadProducer.maximumFiles + CloudFolderDownloadProducer.maximumFolders else {
                throw WebDAVFailure.folderDownloadUnavailable
            }
            trashTreeChildren.append(item)
        }
    }

    private func noteTrashSummary(_ row: Resource, at path: [String], isFolder: Bool, isParent: Bool,
                                  profile: WebDAVTrashSummaryProfile) throws {
        if isParent {
            guard isFolder else { throw WebDAVFailure.trashUnavailable }
            foundTrashCollection = true
            return
        }
        guard let leaf = path.last, let name = try value(.summaryTrashName, in: row), WebDAVServer.wireSegment(name) != nil,
              let timestamp = try summaryDeletionDate(row, leaf: leaf, profile: profile) else {
            incomplete = true
            return
        }
        let location = try value(.summaryTrashLocation, in: row).flatMap { WebDAVServer.validCredential($0, limit: 1_024) ? $0 : nil }
        let size = try value(.length, in: row).flatMap { Int64($0) }.flatMap { $0 >= 0 ? $0 : nil }
        let restore: OwnCloudTrashFile? = if profile == .ownCloudServer, !isFolder {
            .init(leaf: leaf, name: name, originalLocation: location, bytes: size, date: timestamp,
                tag: try value(.etag, in: row).flatMap(WebDAVETag.init))
        } else { nil }
        trashSummary.append(.init(leaf: leaf, name: name, isFolder: isFolder, byteCount: isFolder ? nil : size,
            deletedAt: timestamp, originalLocation: location, ownCloudRestore: restore))
    }

    private func summaryDeletionDate(_ row: Resource, leaf: String, profile: WebDAVTrashSummaryProfile) throws -> Date? {
        switch profile {
        case .openCloud:
            guard let id = UUID(uuidString: leaf), id.uuidString.lowercased() == leaf.lowercased() else { return nil }
            return try value(.openCloudDeletionTime, in: row).flatMap(dateFormat.date(from:))
        case .ownCloudServer:
            guard let id = UInt64(leaf), id > 0, String(id) == leaf,
                  let raw = try value(.ownCloudDeletionTime, in: row), let seconds = Int64(raw),
                  (1...Self.latestLockTimestamp).contains(seconds), String(seconds) == raw else { return nil }
            return Date(timeIntervalSince1970: TimeInterval(seconds))
        }
    }

    private func noteVersion(_ row: Resource, path: [String], isFolder: Bool, isParent: Bool) throws {
        if case .versionCollection = scope, isParent {
            guard isFolder, !foundVersionCollection else { throw WebDAVFailure.versionHistoryUnavailable }
            foundVersionCollection = true
            return
        }
        guard !isFolder, let revision = path.last else {
            incomplete = true
            return
        }
        let size = try value(.length, in: row).flatMap { Int64($0) }.flatMap { $0 >= 0 ? $0 : nil }
        let offered = try value(.etag, in: row)
        if case .versionCollection(.openCloud(let nodeID)) = scope {
            let prefix = nodeID + ".REV."
            guard let key = revision.removingPercentEncoding, key.utf8.starts(with: prefix.utf8),
                  key.dropFirst(prefix.count).range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,9})?Z$"#,
                      options: .regularExpression) != nil,
                  let timestamp = try value(.modified, in: row).flatMap({ dateFormat.date(from: $0) }) else {
                incomplete = true
                return
            }
            let etag = offered.flatMap(WebDAVETag.init).flatMap { $0.isStrong ? $0.value : nil }
            versions.append(.init(id: revision, timestamp: timestamp, label: nil, byteCount: size, etag: etag))
            return
        }
        guard let seconds = Int64(revision), String(seconds) == revision, (1...253_402_300_799).contains(seconds) else {
            incomplete = true
            return
        }
        let timestamp = Date(timeIntervalSince1970: TimeInterval(seconds))
        if case .versionCollection(.ownCloudServer) = scope {
            guard try value(.modified, in: row).flatMap({ dateFormat.date(from: $0) }) == timestamp else {
                incomplete = true
                return
            }
            let tag = offered.flatMap(WebDAVETag.init).flatMap { $0.isStrong ? $0.value : nil }
            versions.append(.init(id: revision, timestamp: timestamp, label: nil, byteCount: size, etag: tag))
            return
        }
        let tag = offered == revision || offered == "\"\(revision)\"" ? offered : nil
        let label = try value(.versionLabel, in: row).flatMap {
            WebDAVServer.validCredential($0, limit: 256) ? $0 : nil
        }
        let labelIsReadable = row.versionLabelStatus == 404
            || row.versionLabelStatus == 200 && row.properties[.versionLabel]?.text == (label ?? "")
        versions.append(.init(id: revision, timestamp: timestamp,
            label: label, byteCount: size, etag: tag, labelPropertyIsReadable: labelIsReadable))
    }

    private func value(_ tag: Tag, in resource: Resource) throws -> String? {
        guard let node = resource.properties[tag] else { return nil }
        guard node.children == 0 else { throw WebDAVFailure.unexpectedReply }
        return node.content.isEmpty ? nil : node.content
    }

    private static func status(_ node: Node) -> Int? {
        guard node.children == 0 else { return nil }
        let parts = node.content.split(whereSeparator: \.isWhitespace)
        guard parts.count >= 2, parts[0] == "HTTP/1.1" || parts[0] == "HTTP/1.0" || parts[0] == "HTTP/2",
              parts[1].utf8.count == 3, let code = Int(parts[1]), (100...599).contains(code) else { return nil }
        return code
    }

    private func stop(_ parser: XMLParser, because failure: WebDAVFailure = .unexpectedReply) {
        self.failure = failure
        parser.abortParsing()
    }
}
