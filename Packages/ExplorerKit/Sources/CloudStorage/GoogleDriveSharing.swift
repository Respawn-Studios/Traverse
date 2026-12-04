import Foundation

@_spi(ApplicationOwnership)
public struct GoogleDriveSharingReport: Sendable, CustomReflectable {
    public struct Entry: Sendable {
        public enum Audience: String, Sendable { case user, group, domain, anyone }
        public enum Role: String, Sendable { case owner, organizer, fileOrganizer, writer, commenter, reader }
        public enum Grant: Equatable, Sendable { case inherited, direct, mixed }
        public enum View: String, Sendable { case published, metadata }

        public let audience: Audience
        public let role: Role
        public let displayName: String?
        public let emailAddress: String?
        public let domain: String?
        public let searchable: Bool?
        public let expiresAt: Date?
        public let grant: Grant?
        public let view: View?
        public let pendingOwner: Bool
    }

    public let entries: [Entry]
    public let isIncomplete: Bool
    public let inheritedPermissionsDisabled: Bool?
    public let canCheckAccessRequests: Bool
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    static let pageSize = 24
    static let maximumBytes = 32 << 10

    private struct Reply: Decodable {
        let permissions: [Permission]
        let nextPageToken: String?
    }

    private struct Permission: Decodable {
        struct Detail: Decodable { let inherited: Bool? }
        let id: String?
        let type: String?
        let role: String?
        let displayName: String?
        let emailAddress: String?
        let domain: String?
        let allowFileDiscovery: Bool?
        let expirationTime: String?
        let permissionDetails: [Detail]?
        let deleted: Bool?
        let view: String?
        let pendingOwner: Bool?

        var entry: Entry? {
            guard let rawType = type, let rawRole = role, let type = Entry.Audience(rawValue: rawType),
                  let role = Entry.Role(rawValue: rawRole) else { return nil }
            let person = type == .user || type == .group
            let inherited = permissionDetails?.compactMap(\.inherited) ?? []
            let grant: Entry.Grant? = if !inherited.isEmpty, inherited.count == permissionDetails?.count {
                inherited.allSatisfy({ $0 }) ? .inherited : inherited.contains(true) ? .mixed : .direct
            } else { nil }
            let expiry = expirationTime.flatMap { try? Date.ISO8601FormatStyle(includingFractionalSeconds: $0.contains(".")).parse($0) }
            return .init(audience: type, role: role, displayName: person ? Self.label(displayName) : nil,
                emailAddress: person ? Self.label(emailAddress) : nil, domain: type == .domain ? Self.label(domain) : nil,
                searchable: person ? nil : allowFileDiscovery, expiresAt: expiry, grant: grant,
                view: view.flatMap(Entry.View.init(rawValue:)), pendingOwner: type == .user && pendingOwner == true)
        }

        private static func label(_ value: String?) -> String? {
            guard let value, (1...254).contains(value.utf8.count), !value.trimmingCharacters(in: .whitespaces).isEmpty,
                  value.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0)
                    && ![0x061c, 0x200e, 0x200f].contains($0.value) && !(0x202a...0x202e).contains($0.value)
                    && !(0x2066...0x2069).contains($0.value) }) else { return nil }
            return value
        }
    }

    static func decode(_ data: Data, inheritedPermissionsDisabled: Bool?, canCheckAccessRequests: Bool = false) throws -> Self {
        guard data.count <= maximumBytes else { throw GoogleDriveFailure.responseLimit }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data) else { throw GoogleDriveFailure.sharingDetailsUnavailable }
        var seen = Set<String>(), entries: [Entry] = []
        var partial = reply.nextPageToken != nil || reply.permissions.count > pageSize
        for permission in reply.permissions.prefix(pageSize) {
            guard let id = permission.id, (1...256).contains(id.utf8.count), id.utf8.allSatisfy({ (33...126).contains($0) }),
                  seen.insert(id).inserted else { throw GoogleDriveFailure.sharingDetailsUnavailable }
            if permission.deleted == true { continue }
            if let entry = permission.entry { entries.append(entry) }
            else { partial = true }
        }
        return .init(entries: entries, isIncomplete: partial, inheritedPermissionsDisabled: inheritedPermissionsDisabled,
                     canCheckAccessRequests: canCheckAccessRequests)
    }
}
