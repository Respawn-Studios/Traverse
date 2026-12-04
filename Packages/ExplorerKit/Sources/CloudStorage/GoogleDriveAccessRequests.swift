import Foundation

/// One bounded page of outstanding access requests on the selected item.
@_spi(ApplicationOwnership)
public struct GoogleDriveAccessRequests: Sendable, CustomReflectable {
    public struct Entry: Sendable {
        public struct Role: Sendable, Equatable {
            public enum Kind: String, Sendable { case writer, commenter, reader }
            public let kind: Kind
            public let isPublishedView: Bool
        }

        public let requester: String?
        public let recipient: String?
        public let createdAt: Date?
        public let roles: [Role]
    }

    public let entries: [Entry]
    public let isPartial: Bool
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    static let pageSize = 16
    static let maximumBytes = 32 << 10
    static let fields = "accessProposals(fileId,proposalId,requesterEmailAddress,recipientEmailAddress,rolesAndViews(role,view),createTime),nextPageToken"

    private struct Reply: Decodable {
        let accessProposals: [Proposal]?
        let nextPageToken: String?
    }

    private struct Proposal: Decodable {
        struct RoleAndView: Decodable {
            let role: String?
            let view: String?

            var reported: Entry.Role? {
                guard let role, let kind = Entry.Role.Kind(rawValue: role), view == nil || view == "published" else { return nil }
                return .init(kind: kind, isPublishedView: view == "published")
            }
        }

        let fileId: String
        let proposalId: String
        let requesterEmailAddress: String?
        let recipientEmailAddress: String?
        let rolesAndViews: [RoleAndView]?
        let createTime: String?

        var entry: Entry? {
            guard let rolesAndViews, (1...8).contains(rolesAndViews.count) else { return nil }
            let roles = rolesAndViews.compactMap(\.reported)
            guard roles.count == rolesAndViews.count else { return nil }
            let date = createTime.flatMap { value in
                value.utf8.count <= 64
                    ? try? Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")).parse(value) : nil
            }
            return .init(requester: Self.address(requesterEmailAddress), recipient: Self.address(recipientEmailAddress),
                         createdAt: date, roles: roles)
        }

        private static func address(_ value: String?) -> String? {
            guard let value, (3...254).contains(value.utf8.count), value.utf8.allSatisfy({ (33...126).contains($0) }),
                  value.split(separator: "@", omittingEmptySubsequences: false).count == 2,
                  value.first != "@", value.last != "@" else { return nil }
            return value
        }
    }

    static func decode(_ bytes: Data, fileID: String) throws -> Self {
        guard bytes.count <= maximumBytes else { throw GoogleDriveFailure.responseLimit }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: bytes) else {
            throw GoogleDriveFailure.accessRequestsUnavailable
        }
        let proposals = reply.accessProposals ?? []
        if reply.accessProposals == nil, reply.nextPageToken == nil {
            guard let object = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any], object.isEmpty else {
                throw GoogleDriveFailure.accessRequestsUnavailable
            }
        }
        var seen = Set<String>(), entries: [Entry] = []
        var partial = reply.nextPageToken != nil || proposals.count > pageSize
        for proposal in proposals.prefix(pageSize) {
            try Task.checkCancellation()
            guard proposal.fileId == fileID, (1...256).contains(proposal.proposalId.utf8.count),
                  proposal.proposalId.utf8.allSatisfy({ (33...126).contains($0) }), seen.insert(proposal.proposalId).inserted else {
                throw GoogleDriveFailure.accessRequestsUnavailable
            }
            if let entry = proposal.entry { entries.append(entry) }
            else { partial = true }
        }
        return .init(entries: entries, isPartial: partial)
    }
}
