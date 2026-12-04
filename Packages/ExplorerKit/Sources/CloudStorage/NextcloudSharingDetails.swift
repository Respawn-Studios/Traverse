import ExplorerCore
import Foundation

/// Properties of one selected DAV object. The request does not ask for
/// recipient records, passwords, share or lock tokens, or URLs.
@_spi(ApplicationOwnership)
public struct NextcloudSharingDetails: Sendable, Equatable, CustomReflectable {
    public enum Kind: Int, Sendable, CaseIterable {
        case person = 0, group = 1, link = 3, email = 4, federated = 6, circle = 7,
             guest = 8, remoteGroup = 9, talk = 10, deck = 12, scienceMesh = 15, other = 255
    }

    public enum Location: String, Sendable {
        case account = "", received = "shared", group, external, externalSession = "external-session"
    }

    public enum AccountShares: Sendable, Equatable {
        case unavailable
        case reported(total: Int, publicLinks: Int, expiringLinks: Int?)
    }

    public enum FileLock: Sendable, Equatable {
        public enum OwnerKind: String, Sendable {
            case person = "0", app = "1", webDAV = "2"
        }

        public enum Expiration: Sendable, Equatable {
            case at(Date)
            case noExpiry
        }

        case unlocked
        case locked(kind: OwnerKind?, displayName: String?, createdAt: Date? = nil, expiration: Expiration? = nil)
    }

    public struct SharePermissions: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let read = Self(rawValue: 1)
        public static let update = Self(rawValue: 2)
        public static let create = Self(rawValue: 4)
        public static let delete = Self(rawValue: 8)
        public static let share = Self(rawValue: 16)
    }

    public let owner: String?
    public let location: Location?
    /// An empty confirmed value is distinct from an unavailable property.
    public let kinds: [Kind]?
    public let sharePermissions: SharePermissions?
    /// System tags visible to the connected account for this selected item.
    public let systemTags: [String]?
    public let fileLock: FileLock?
    public internal(set) var accountShares: AccountShares? = nil
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// These offers last for the current selection. A share address is returned
/// only after its exact entry is selected and checked again.
@_spi(ApplicationOwnership)
public struct ClassicPublicLinkChoices: Sendable, CustomReflectable {
    struct Link: Sendable, Equatable, CustomReflectable {
        let share: Int64
        let address: URL
        let label: String?
        let expiration: String?
        var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public struct Entry: Identifiable, Sendable, CustomReflectable {
        public let id = UUID()
        public var name: String? { link.label }
        public var expiration: String? { link.expiration }
        let link: Link
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let entries: [Entry]
    public let hasMore: Bool
    let pageID: UUID
    let itemID: UUID
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    init(_ links: [Link], pageID: UUID, itemID: UUID) {
        self.pageID = pageID
        self.itemID = itemID
        entries = links.prefix(8).map { Entry(link: $0) }
        hasMore = links.count > entries.count
    }
}

struct ClassicPublicLinksReply: Decodable {
    struct OCS: Decodable {
        struct Metadata: Decodable {
            let status: String
            let statuscode: Int
        }
        struct Share: Decodable {
            let id: String
            let path: String
            let fileID: Int64
            let creator: String
            let owner: String?
            let type: Int
            let itemType: String?
            let permissions: Int?
            let token: String?
            let url: String?
            let label: String?
            let name: String?
            let expiration: String?

            private enum CodingKeys: String, CodingKey {
                case id, path, permissions, token, url, label, name, expiration
                case fileID = "file_source", creator = "uid_owner", owner = "uid_file_owner"
                case type = "share_type", itemType = "item_type"
            }
        }
        let meta: Metadata
        let data: [Share]
    }

    let ocs: OCS

    func checkedLinks(fileID: Int64, path: String, encodedOwner: String, installation: WebDAVServer, on provider: WebDAVProvider)
        throws -> [ClassicPublicLinkChoices.Link] {
        let acceptsStatus = ocs.meta.statuscode == 100 || provider == .nextcloud && ocs.meta.statuscode == 200
        guard provider.usesClassicFileAPIs, ocs.meta.status == "ok", acceptsStatus, ocs.data.count <= 64
        else { throw WebDAVFailure.sharingUnavailable }
        var ids = Set<Int64>(), addresses = Set<URL>(), links: [ClassicPublicLinkChoices.Link] = []
        for share in ocs.data {
            guard let id = Int64(share.id), id > 0, String(id) == share.id, ids.insert(id).inserted,
                  share.fileID == fileID, share.path.utf8.elementsEqual(path.utf8),
                  WebDAVServer.wireSegment(share.creator) == encodedOwner
            else { throw WebDAVFailure.changed }
            guard share.type == NextcloudSharingDetails.Kind.link.rawValue, share.permissions == 1 else { continue }
            guard share.owner.flatMap(WebDAVServer.wireSegment) == encodedOwner, share.itemType == "file",
                  let token = share.token, (8...64).contains(token.utf8.count),
                  token.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0)
                      || (48...57).contains($0) || $0 == 45 || $0 == 95 }),
                  let reported = share.url, let address = try? installation.flowURL(reported, permitsQuery: false),
                  try [installation.endpoint(["s", token]), installation.endpoint(["index.php", "s", token])]
                    .contains(where: { $0.absoluteString.utf8.elementsEqual(address.absoluteString.utf8) }),
                  addresses.insert(address).inserted
            else { throw WebDAVFailure.changed }
            if let expiration = share.expiration, !Self.isReportedDate(expiration) { throw WebDAVFailure.changed }
            let label = (provider == .ownCloudServer ? share.name : share.label)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let visible = label.flatMap { text in
                !text.isEmpty && text.utf8.count <= 160 && text.unicodeScalars.allSatisfy {
                    !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
                        && !CharacterSet.newlines.contains($0)
                } && !text.contains(token) && !text.contains("://") ? text : nil
            }
            links.append(.init(share: id, address: address, label: visible, expiration: share.expiration))
        }
        return links.sorted { $0.share < $1.share }
    }

    private static func isReportedDate(_ value: String) -> Bool {
        let bytes = value.utf8
        guard bytes.count == 10 || bytes.count == 19 else { return false }
        return bytes.enumerated().allSatisfy { offset, byte in
            switch offset {
            case 4, 7: byte == 45
            case 10: byte == 32
            case 13, 16: byte == 58
            default: (48...57).contains(byte)
            }
        }
    }
}

@_spi(ApplicationOwnership)
public struct ClassicIncomingShares: Sendable, CustomReflectable {
    public struct Item: Identifiable, Sendable, CustomReflectable {
        struct Binding: Hashable, Sendable {
            let provider: WebDAVProvider
            let share: Int64
            let file: Int64
            let path: [String]
            let isFolder: Bool
            let owner: String
            let permissions: UInt8

            func matchesMount(_ resource: WebDAVResource) -> Bool {
                resource.path == path && resource.isFolder == isFolder && resource.fileID == String(file)
                    && resource.instanceFileID != nil && resource.permissions?.contains("S") == true
            }
        }

        public let id = UUID()
        let binding: Binding
        public var name: String { binding.path.last?.removingPercentEncoding ?? "" }
        public var containingFolder: String {
            ([binding.provider.name] + binding.path.dropLast().compactMap(\.removingPercentEncoding)).joined(separator: " / ")
        }
        public var isFolder: Bool { binding.isFolder }
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let items: [Item]
    public let isIncomplete: Bool
    let page: UUID
    let provider: WebDAVProvider
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct ClassicIncomingShareReply: Decodable {
    struct OCS: Decodable {
        struct Row: Decodable {
            let id: String?
            let file: Int64?
            let target: String?
            let itemType: String?
            let shareType: Int?
            let permissions: UInt8?
            let hideDownload: Int?
            let recipient: String?
            let owner: String?
            let fileOwner: String?
            let state: Int?

            enum CodingKeys: String, CodingKey {
                case id, permissions, state
                case file = "file_source", target = "file_target", itemType = "item_type", shareType = "share_type"
                case hideDownload = "hide_download", recipient = "share_with", owner = "uid_owner"
                case fileOwner = "uid_file_owner"
            }

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                id = try values.decodeIfPresent(String.self, forKey: .id)
                file = try values.decodeIfPresent(Int64.self, forKey: .file)
                target = try values.decodeIfPresent(String.self, forKey: .target)
                itemType = try values.decodeIfPresent(String.self, forKey: .itemType)
                shareType = try values.decodeIfPresent(Int.self, forKey: .shareType)
                permissions = try values.decodeIfPresent(UInt8.self, forKey: .permissions)
                hideDownload = try values.decodeIfPresent(Int.self, forKey: .hideDownload)
                recipient = try values.decodeIfPresent(String.self, forKey: .recipient)
                owner = try values.decodeIfPresent(String.self, forKey: .owner)
                // These fields are admission facts on ownCloud Server only.
                // Other OCS providers may omit them or use another type.
                fileOwner = try? values.decode(String.self, forKey: .fileOwner)
                state = try? values.decode(Int.self, forKey: .state)
            }

            func binding(for account: String, on provider: WebDAVProvider) -> ClassicIncomingShares.Item.Binding? {
                guard shareType == 0, let id, let share = Int64(id), share > 0, String(share) == id,
                      let file, file > 0, let target, target.hasPrefix("/"), (2...4_096).contains(target.utf8.count),
                      let itemType, ["file", "folder"].contains(itemType), let permissions, permissions & 1 == 1,
                      recipient.flatMap(WebDAVServer.wireSegment) == account,
                      let owner = owner.flatMap(WebDAVServer.wireSegment), owner != account else { return nil }
                switch provider {
                case .nextcloud:
                    guard hideDownload == 0 else { return nil }
                case .ownCloudServer:
                    guard state == 0, fileOwner.flatMap(WebDAVServer.wireSegment) == owner,
                          hideDownload == nil || hideDownload == 0 else { return nil }
                default: return nil
                }
                let folder = itemType == "folder"
                let body = folder && target.hasSuffix("/") ? target.dropFirst().dropLast() : target.dropFirst()
                let names = body.split(separator: "/", omittingEmptySubsequences: false)
                guard (1...32).contains(names.count) else { return nil }
                let path = names.compactMap { WebDAVServer.wireSegment(String($0)) }
                guard path.count == names.count else { return nil }
                return .init(provider: provider, share: share, file: file, path: path, isFolder: folder,
                    owner: owner, permissions: permissions)
            }
        }

        let meta: NextcloudAccountSharesReply.OCS.Metadata
        let data: [Row]
    }

    let ocs: OCS
}

/// Retains only the fields needed to bind and count the selected item's own shares.
/// Nextcloud's reply can also contain live links, credentials and recipient data.
struct NextcloudAccountSharesReply: Decodable {
    struct OCS: Decodable {
        struct Metadata: Decodable { let status: String; let statuscode: Int }
        struct Share: Decodable {
            let id: String
            let fileID: Int64
            let type: Int
            let path: String
            let owner: String
            let expires: Bool?

            private enum CodingKeys: String, CodingKey {
                case id, path, expiration
                case fileID = "file_source", type = "share_type", owner = "uid_owner"
            }

            init(from decoder: any Decoder) throws {
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                id = try fields.decode(String.self, forKey: .id)
                fileID = try fields.decode(Int64.self, forKey: .fileID)
                type = try fields.decode(Int.self, forKey: .type)
                path = try fields.decode(String.self, forKey: .path)
                owner = try fields.decode(String.self, forKey: .owner)
                if fields.contains(.expiration), try fields.decodeNil(forKey: .expiration) { expires = false }
                else if let value = try? fields.decode(String.self, forKey: .expiration) {
                    expires = Self.hasCalendarDate(value) ? true : nil
                } else { expires = nil }
            }

            private static func hasCalendarDate(_ value: String) -> Bool {
                let bytes = value.utf8
                guard bytes.count == 10 || bytes.count == 19 else { return false }
                return bytes.enumerated().allSatisfy { offset, byte in
                    switch offset {
                    case 4, 7: byte == 45
                    case 10: byte == 32
                    case 13, 16: byte == 58
                    default: (48...57).contains(byte)
                    }
                }
            }
        }

        let meta: Metadata
        let data: [Share]
    }

    let ocs: OCS

    func aggregate(fileID: Int64, path: String, encodedOwner: String) -> NextcloudSharingDetails.AccountShares {
        guard ocs.meta.status == "ok", [100, 200].contains(ocs.meta.statuscode), ocs.data.count <= 64
        else { return .unavailable }
        var identities = Set<Int64>(), links = 0, expirations: Int? = 0
        for share in ocs.data {
            guard let id = Int64(share.id), id > 0, String(id) == share.id, identities.insert(id).inserted,
                  share.fileID == fileID, share.path.utf8.elementsEqual(path.utf8),
                  WebDAVServer.wireSegment(share.owner) == encodedOwner, (0...255).contains(share.type)
            else { return .unavailable }
            if share.type == NextcloudSharingDetails.Kind.link.rawValue {
                links += 1
                if let current = expirations, let expires = share.expires { expirations = current + (expires ? 1 : 0) }
                else { expirations = nil }
            }
        }
        return .reported(total: identities.count, publicLinks: links, expiringLinks: expirations)
    }
}
