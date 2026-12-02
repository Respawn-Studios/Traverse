import ExplorerCore
import Foundation

@_spi(ApplicationOwnership)
public struct PersonalSpaceProjectCatalog: Sendable, CustomReflectable {
    public struct Project: Identifiable, Sendable, CustomReflectable {
        public let id: UUID
        public var name: String { route.name }
        public var shortIdentifier: String { String(route.driveID.suffix(8)) }
        let route: PersonalSpaceProjectRoute
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let projects: [Project]
    public let isIncomplete: Bool
    let pageID: UUID
    let account: WebDAVReconnectIdentity
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct OpenCloudIncomingShares: Sendable, CustomReflectable {
    public struct Item: Identifiable, Sendable, CustomReflectable {
        struct Binding: Equatable, Sendable {
            let share: String
            let file: String
            let permission: String
            let owner: String
            let roles: [String]
            let name: String
            let isFolder: Bool
            let tag: WebDAVETag
            let byteCount: Int64?

            func matchesMount(_ resource: WebDAVResource) -> Bool {
                resource.path.isEmpty && resource.fileID == file && resource.instanceFileID == file
                    && resource.isFolder == isFolder && resource.etag == tag && resource.permissions?.contains("S") == true
                    && (isFolder || resource.byteCount == byteCount)
            }
        }

        public let id = UUID()
        let binding: Binding
        public var name: String { binding.name }
        public var isFolder: Bool { binding.isFolder }
        public var byteCount: Int64? { binding.byteCount }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let items: [Item]
    public let isIncomplete: Bool
    let pageID: UUID
    let account: WebDAVReconnectIdentity
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct PersonalSpaceProjectRoute: Equatable, Sendable {
    let driveID: String
    let name: String
    let path: [String]
    let rootFileID: String

    func identifiesRoot(_ resource: WebDAVResource) -> Bool {
        resource.isFolder && resource.path.isEmpty && resource.fileID == rootFileID && resource.instanceFileID == rootFileID
    }
}

extension WebDAVClient {
    /// Only the authenticated account's advertised Personal space on the
    /// selected installation can start a Libre Graph/WebDAV session.
    static func connectPersonalSpace(on server: WebDAVServer, credential: WebDAVCredential, provider: WebDAVProvider,
                                     http: any WebDAVHTTP) async throws -> Self {
        guard provider.usesPersonalSpace else { throw WebDAVFailure.personalSpaceUnavailable }
        let account = try await spaceGraph(PersonalSpaceAccount.self, at: [], on: server, credential: credential, http: http)
        guard WebDAVResource.validFileID(account.id), let userID = WebDAVServer.wireSegment(account.id) else {
            throw WebDAVFailure.unexpectedReply
        }
        let drive = try await spaceGraph(PersonalSpaceDrive.self, at: ["drive"], on: server, credential: credential, http: http)
        guard drive.driveType == "personal", drive.owner.user.id.utf8.elementsEqual(account.id.utf8),
              WebDAVResource.validFileID(drive.id), drive.root.id.utf8.elementsEqual(drive.id.utf8),
              drive.root.deleted == nil, drive.root.remoteItem == nil,
              let spaceID = WebDAVServer.wireSegment(drive.id) else { throw WebDAVFailure.personalSpaceUnavailable }
        let address = try server.flowURL(drive.root.webDavUrl, permitsQuery: false)
        let root = try server.hrefPath(address.absoluteString)
        let stockRoute = ["dav", "spaces", spaceID]
        guard root == stockRoute || provider == .openCloud && root == ["remote.php"] + stockRoute else {
            throw WebDAVFailure.personalSpaceUnavailable
        }
        return .init(server: server, credential: credential, userID: userID, http: http, personalSpaceRoot: root)
    }

    func checkAppTokenPersonalSpace(_ expected: WebDAVUnsharedExport) async throws {
        guard case .space(let provider, _, _) = expected, credential.appCredential != nil,
              folderDownloadScope(for: provider) == expected else {
            throw WebDAVFailure.changed
        }
        let current = try await Self.connectPersonalSpace(on: server, credential: credential, provider: provider, http: http)
        guard current.userID == userID, current.personalSpaceBinding == personalSpaceBinding,
              current.folderDownloadScope(for: provider) == expected else { throw WebDAVFailure.changed }
    }

    func personalSpaceProjects(provider: WebDAVProvider) async throws -> (routes: [PersonalSpaceProjectRoute], isIncomplete: Bool) {
        guard provider.usesPersonalSpace, personalSpaceBinding != nil else { throw WebDAVFailure.projectSpacesUnavailable }
        let profile = try await Self.spaceGraph(PersonalSpaceAccount.self, at: [], on: server, credential: credential, http: http)
        guard WebDAVServer.wireSegment(profile.id) == userID else { throw WebDAVFailure.changed }
        let catalog = try await Self.spaceGraph(PersonalSpaceProjectGraph.self, at: ["drives"], on: server, credential: credential, http: http)
        guard catalog.value.count <= 256 else { throw WebDAVFailure.responseLimit }
        var routes: [PersonalSpaceProjectRoute] = [], identifiers = Set<String>()
        var incomplete = catalog.nextLink != nil
        for drive in catalog.value where drive.driveType == "project" {
            try Task.checkCancellation()
            guard let id = drive.id, WebDAVResource.validFileID(id), !id.contains("!"),
                  identifiers.insert(id).inserted else { throw WebDAVFailure.unexpectedReply }
            guard let root = drive.root, root.deleted == nil, root.remoteItem == nil else { continue }
            guard let label = drive.name, (1...180).contains(label.utf8.count),
                  !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  label == label.trimmingCharacters(in: .whitespacesAndNewlines), root.id.utf8.elementsEqual(id.utf8),
                  let node = id.split(separator: "$", omittingEmptySubsequences: false).last,
                  let uuid = UUID(uuidString: String(node)), node == uuid.uuidString.lowercased(),
                  let component = WebDAVServer.wireSegment(id),
                  let address = try? server.flowURL(root.webDavUrl, permitsQuery: false),
                  let path = try? server.hrefPath(address.absoluteString) else { incomplete = true; continue }
            let route = ["dav", "spaces", component]
            let fileID = id + "!" + String(node)
            guard (path == route || provider == .openCloud && path == ["remote.php"] + route), WebDAVResource.validFileID(fileID)
            else { incomplete = true; continue }
            routes.append(.init(driveID: id, name: label, path: path, rootFileID: fileID))
        }
        routes.sort { ($0.name, $0.driveID) < ($1.name, $1.driveID) }
        return (routes, incomplete)
    }

    func openCloudIncomingShares() async throws -> (items: [OpenCloudIncomingShares.Item], isIncomplete: Bool) {
        guard personalSpaceBinding != nil else { throw WebDAVFailure.sharingUnavailable }
        let profile = try await Self.spaceGraph(PersonalSpaceAccount.self, at: [], on: server, credential: credential, http: http)
        guard WebDAVServer.wireSegment(profile.id) == userID else { throw WebDAVFailure.changed }
        var request = URLRequest(url: try server.endpoint(["graph", "v1beta1", "me", "drive", "sharedWithMe"]),
            cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        try credential.authorize(&request)
        let limit = 512 << 10
        let reply = try await http.send(request, reading: [200], limit: limit)
        try Task.checkCancellation()
        guard reply.status == 200 else { throw WebDAVFailure.status(reply.status) }
        guard reply.body.count <= limit, let report = try? JSONDecoder().decode(OpenCloudIncomingShareGraph.self, from: reply.body),
              report.value.count <= 500 else { throw WebDAVFailure.sharingUnavailable }
        var items: [OpenCloudIncomingShares.Item] = [], identifiers = Set<String>(), files = Set<String>()
        for row in report.value {
            try Task.checkCancellation()
            guard let binding = row.binding(for: profile.id) else { continue }
            guard identifiers.insert(binding.share).inserted, files.insert(binding.file).inserted else { throw WebDAVFailure.unexpectedReply }
            items.append(.init(binding: binding))
        }
        items.sort { ($0.name, $0.binding.share) < ($1.name, $1.binding.share) }
        return (Array(items.prefix(100)), report.nextLink != nil || items.count != report.value.count || items.count > 100)
    }

    private static func spaceGraph<Value: Decodable>(_ type: Value.Type, at suffix: [String], on server: WebDAVServer,
                                credential: WebDAVCredential, http: any WebDAVHTTP) async throws -> Value {
        var request = URLRequest(url: try server.endpoint(["graph", "v1.0", "me"] + suffix))
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        try credential.authorize(&request)
        let reply = try await http.send(request, reading: [200], limit: 128 << 10)
        guard reply.status == 200 else { throw WebDAVFailure.status(reply.status) }
        guard let value = try? JSONDecoder().decode(type, from: reply.body) else { throw WebDAVFailure.unexpectedReply }
        try Task.checkCancellation()
        return value
    }
}

private struct PersonalSpaceAccount: Decodable { let id: String }

private struct PersonalSpaceDrive: Decodable {
    struct Owner: Decodable { let user: PersonalSpaceAccount }
    struct Root: Decodable {
        struct Facet: Decodable {}
        let id: String
        let webDavUrl: String
        let deleted: Facet?
        let remoteItem: Facet?
    }

    let id: String
    let driveType: String
    let owner: Owner
    let root: Root
}

private struct PersonalSpaceProjectGraph: Decodable {
    struct Drive: Decodable {
        let id: String?, name: String?, driveType: String?
        let root: PersonalSpaceDrive.Root?
    }
    let value: [Drive]
    let nextLink: String?
    private enum CodingKeys: String, CodingKey { case value, nextLink = "@odata.nextLink" }
}

private struct OpenCloudIncomingShareGraph: Decodable {
    struct Row: Decodable {
        struct Facet: Decodable {}
        struct Identity: Decodable {
            struct User: Decodable {
                let id: String?
                let kind: String?
                enum CodingKeys: String, CodingKey { case id, kind = "@libre.graph.userType" }
            }
            let user: User?
            let group: Facet?
        }
        struct Remote: Decodable {
            struct Parent: Decodable { let driveId: String?, driveType: String? }
            struct Permission: Decodable {
                struct Invitation: Decodable { let invitedBy: Identity? }
                let id: String?
                let roles: [String]?
                let expirationDateTime: String?
                let grantedToV2: Identity?
                let invitation: Invitation?
            }
            let id: String?
            let name: String?
            let eTag: String?
            let file: Facet?
            let folder: Facet?
            let size: Int64?
            let parentReference: Parent?
            let permissions: [Permission]?
        }
        let id: String?
        let name: String?
        let hidden: Bool?
        let eTag: String?
        let file: Facet?
        let folder: Facet?
        let createdBy: Identity?
        let remoteItem: Remote?
        enum CodingKeys: String, CodingKey { case id, name, eTag, file, folder, createdBy, remoteItem, hidden = "@UI.Hidden" }

        func binding(for account: String) -> OpenCloudIncomingShares.Item.Binding? {
            guard hidden == false, let remote = remoteItem, let id, WebDAVResource.validFileID(id),
                  let item = remote.id, id != item, let drive = remote.parentReference?.driveId,
                  remote.parentReference?.driveType == "personal", Self.isLocalDrive(drive),
                  WebDAVResource.fileID(item, belongsToSpace: drive), WebDAVServer.wireSegment(item) != nil,
                  let name, remote.name == name, WebDAVFolderIntent.validName(name),
                  let label = eTag, remote.eTag == label, let tag = WebDAVETag(label), tag.isStrong,
                  (file != nil) != (folder != nil), (remote.file != nil) == (file != nil), (remote.folder != nil) == (folder != nil),
                  folder != nil || remote.size.map({ $0 >= 0 }) == true, let owner = createdBy?.user?.id,
                  Self.isUUID(owner), owner != account, createdBy?.user?.kind == "Member",
                  let permissions = remote.permissions, permissions.count == 1, let permission = permissions.first,
                  let grant = permission.id, WebDAVResource.validFileID(grant), permission.expirationDateTime == nil,
                  permission.grantedToV2?.group == nil, permission.grantedToV2?.user?.id == account,
                  permission.invitation?.invitedBy?.user?.id == owner, let roles = permission.roles,
                  (1...8).contains(roles.count), roles.allSatisfy(Self.isUUID)
            else { return nil }
            return .init(share: id, file: item, permission: grant, owner: owner, roles: roles.sorted(), name: name,
                         isFolder: folder != nil, tag: tag, byteCount: folder == nil ? remote.size : nil)
        }

        private static func isUUID(_ value: String) -> Bool { UUID(uuidString: value)?.uuidString.lowercased() == value }

        private static func isLocalDrive(_ value: String) -> Bool {
            let parts = value.split(separator: "$", omittingEmptySubsequences: false)
            guard WebDAVResource.validFileID(value), (1...2).contains(parts.count),
                  let space = parts.last, isUUID(String(space)) else { return false }
            if parts.count == 1 { return true }
            return (1...96).contains(parts[0].count) && parts[0].utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
            }
        }
    }

    let value: [Row]
    let nextLink: String?
    enum CodingKeys: String, CodingKey { case value, nextLink = "@odata.nextLink" }
}
