import Foundation

/// The top-level comments reported for one checked Google Workspace document.
@_spi(ApplicationOwnership)
public struct GoogleDriveCommentReport: Sendable, CustomReflectable {
    public struct Entry: Sendable {
        public let author: String?
        public let createdAt: Date?
        public let resolved: Bool?
        public let text: String
    }

    public let entries: [Entry]
    public let isPartial: Bool
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    static let maximumEntries = 24
    static let maximumBytes = 64 << 10
    static let fields = "kind,comments(id,author(displayName),createdTime,resolved,deleted,content),nextPageToken"

    private struct Reply: Decodable {
        let kind: String
        let comments: [Comment]?
        let nextPageToken: String?
    }

    private struct Comment: Decodable {
        struct Author: Decodable { let displayName: String? }
        let id: String?
        let author: Author?
        let createdTime: String?
        let resolved: Bool?
        let deleted: Bool?
        let content: String?
    }

    static func decode(_ bytes: Data) throws -> Self {
        guard bytes.count <= maximumBytes else { throw GoogleDriveFailure.responseLimit }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: bytes), reply.kind == "drive#commentList" else {
            throw GoogleDriveFailure.commentsUnavailable
        }
        let comments = reply.comments ?? []
        var entries: [Entry] = [], seen = Set<String>()
        var partial = reply.nextPageToken != nil || comments.count > maximumEntries
        for comment in comments.prefix(maximumEntries) {
            try Task.checkCancellation()
            guard comment.deleted != true else { continue }
            guard let id = comment.id, (1...256).contains(id.utf8.count),
                  id.utf8.allSatisfy({ (33...126).contains($0) }), seen.insert(id).inserted,
                  let content = comment.content, let text = Self.plainText(content, allowsLines: true) else {
                partial = true
                continue
            }
            let shortened = text.count > 600
            let author = comment.author?.displayName.flatMap { name in
                (1...256).contains(name.utf8.count) ? Self.plainText(name, allowsLines: false) : nil
            }
            let created = comment.createdTime.flatMap { value in
                value.utf8.count <= 64
                    ? try? Date.ISO8601FormatStyle(includingFractionalSeconds: value.contains(".")).parse(value) : nil
            }
            entries.append(.init(author: author, createdAt: created, resolved: comment.resolved,
                                 text: shortened ? String(text.prefix(600)) + "…" : text))
            partial = partial || shortened
        }
        return .init(entries: entries, isPartial: partial)
    }

    private static func plainText(_ value: String, allowsLines: Bool) -> String? {
        let normalized = allowsLines ? value.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n") : value
        guard normalized.unicodeScalars.allSatisfy({
            if allowsLines && ($0.value == 9 || $0.value == 10) { return true }
            return !CharacterSet.controlCharacters.contains($0) && ![0x061c, 0x200e, 0x200f].contains($0.value)
                && !(0x202a...0x202e).contains($0.value) && !(0x2066...0x2069).contains($0.value)
                && (allowsLines || !CharacterSet.newlines.contains($0))
        }) else { return nil }
        let text = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
