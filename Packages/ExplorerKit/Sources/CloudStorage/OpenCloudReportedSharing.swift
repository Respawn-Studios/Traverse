import Foundation

/// Counts from the server's permissions response at each observed location.
/// Inheritance and grants the server does not report can still affect access.
@_spi(ApplicationOwnership)
public struct OpenCloudReportedSharing: Sendable, CustomReflectable {
    public struct Grants: Sendable, Equatable {
        public var total: Int { links + usersAndGroups + other }
        public let links: Int
        public let usersAndGroups: Int
        public let other: Int
    }

    public struct Location: Sendable {
        public let name: String
        public let grants: Grants?
        public var reportedGrants: Int? { grants?.total }
    }

    static let maximumParentDepth = 8
    public let locations: [Location]
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

extension WebDAVClient {
    func inspectOpenCloudSharing(_ selected: WebDAVResource, parent: WebDAVResource) async throws -> OpenCloudReportedSharing {
        guard case .space(.openCloud, let driveID, let rootID) = folderDownloadScope(for: .openCloud),
              let drive = WebDAVServer.wireSegment(driveID), parent.isFolder, parent.path.count <= OpenCloudReportedSharing.maximumParentDepth,
              selected.path.dropLast().elementsEqual(parent.path), matchesSpaceResource(parent), matchesSpaceResource(selected)
        else { throw WebDAVFailure.sharingUnavailable }

        func checkedResources() async throws -> [WebDAVResource] {
            var resources: [WebDAVResource] = []
            for count in 0...parent.path.count {
                try Task.checkCancellation()
                let path = Array(parent.path.prefix(count))
                let folder = try await inspect(path, collection: true)
                guard folder.isFolder, folder.path == path, matchesSpaceResource(folder),
                      count != 0 || folder.fileID == rootID else { throw WebDAVFailure.changed }
                resources.append(folder)
            }
            let item = try await inspect(selected.path, collection: selected.isFolder)
            let matches = selected.isFolder ? selected.matchesFolder(item) : selected.matchesFileVersion(item)
            guard matches, matchesSpaceResource(item), resources.last.map(parent.matchesFolder) == true else { throw WebDAVFailure.changed }
            return resources + [item]
        }

        let before = try await checkedResources()
        let ids = before.compactMap(\.spaceBrowserFileID)
        guard ids.count == before.count, Set(ids).count == ids.count else { throw WebDAVFailure.changed }
        var locations: [OpenCloudReportedSharing.Location] = []
        for resource in before {
            try Task.checkCancellation()
            guard let id = resource.spaceBrowserFileID, let wireID = WebDAVServer.wireSegment(id) else { throw WebDAVFailure.changed }
            let route = ["graph", "v1beta1", "drives", drive] + (id == rootID ? ["root"] : ["items", wireID]) + ["permissions"]
            let grants = try await reportedGrants(at: route)
            locations.append(.init(name: id == rootID ? "Personal space" : resource.name, grants: grants))
        }
        let after = try await checkedResources()
        guard after.compactMap(\.spaceBrowserFileID) == ids else { throw WebDAVFailure.changed }
        return .init(locations: locations)
    }

    private func reportedGrants(at route: [String]) async throws -> OpenCloudReportedSharing.Grants? {
        let target = try server.endpoint(route, query: [.init(name: "$count", value: "true")])
        var request = URLRequest(url: target, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        try credential.authorize(&request)
        let limit = 128 << 10
        do {
            let response = try await http.send(request, reading: [200], limit: limit)
            try Task.checkCancellation()
            if response.status == 401 { throw WebDAVFailure.signInRequired }
            guard response.status == 200, response.body.count <= limit else { return nil }
            return (try? JSONDecoder().decode(OpenCloudPermissionCount.self, from: response.body))?.categorised
        } catch is CancellationError { throw CancellationError() }
        catch WebDAVFailure.signInRequired { throw WebDAVFailure.signInRequired }
        catch { return nil }
    }
}

struct OpenCloudPermissionCount: Decodable {
    private struct Grant: Decodable {
        enum Kind { case link, personOrGroup, other }
        private enum Key: String, CodingKey { case id, link, grantedToV2 }
        private struct Link: Decodable { let type: String }
        private struct Recipient: Decodable {
            struct Identity: Decodable { let id: String }
            let user: Identity?
            let group: Identity?
            var isNamed: Bool { [user, group].compactMap { $0 }.contains { WebDAVResource.validFileID($0.id) } }
        }

        let id: String
        let kind: Kind

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            id = try values.decode(String.self, forKey: .id)
            func hasValue(_ key: Key) -> Bool { values.contains(key) && (try? values.decodeNil(forKey: key)) == false }
            switch (hasValue(.link), hasValue(.grantedToV2)) {
            case (true, false):
                let link = try? values.decode(Link.self, forKey: .link)
                kind = link?.type.isEmpty == false ? .link : .other
            case (false, true):
                if let recipients = try? values.decode([Recipient].self, forKey: .grantedToV2) {
                    kind = recipients.contains(where: \.isNamed) ? .personOrGroup : .other
                } else {
                    kind = (try? values.decode(Recipient.self, forKey: .grantedToV2))?.isNamed == true ? .personOrGroup : .other
                }
            default: kind = .other
            }
        }
    }
    private let actions: [String]?
    private let count: Int?
    private let grants: [Grant]?
    private let next: String?

    private enum CodingKeys: String, CodingKey {
        case actions = "@libre.graph.permissions.actions.allowedValues"
        case count = "@odata.count"
        case grants = "value"
        case next = "@odata.nextLink"
    }

    var reportedCount: Int? { categorised?.total }

    var categorised: OpenCloudReportedSharing.Grants? {
        let ids = grants?.map(\.id) ?? []
        guard let count, (0...256).contains(count), ids.count == count, next == nil,
              actions?.contains("libre.graph/driveItem/permissions/read") == true,
              ids.allSatisfy(WebDAVResource.validFileID), Set(ids).count == count else { return nil }
        let kinds = grants?.map(\.kind) ?? []
        let links = kinds.filter { $0 == .link }.count
        let people = kinds.filter { $0 == .personOrGroup }.count
        return .init(links: links, usersAndGroups: people, other: count - links - people)
    }
}
