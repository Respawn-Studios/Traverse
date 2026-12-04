import ExplorerCore
import Foundation

struct SeafileRevision: Decodable, Equatable, Sendable {
    enum CodingKeys: String, CodingKey {
        case commit = "commit_id", object = "rev_file_id", renamedFrom = "rev_renamed_old_path"
        case size, path, time = "ctime"
    }
    let commit: String
    let object: String
    let renamedFrom: String?
    let size: Int64
    let path: String
    let time: String

    var timestamp: Date? {
        guard time.utf8.count <= 64 else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(time))
            ?? (try? Date.ISO8601FormatStyle().parse(time))
    }
}

@_spi(ApplicationOwnership)
public struct SeafilePriorVersion: Identifiable, Sendable, CustomReflectable {
    public let id = UUID()
    public let timestamp: Date
    let revision: SeafileRevision

    public var byteCount: Int64 { revision.size }
    public var canDownload: Bool { (0...Int64(SeafileSession.stagedDownloadSizes.upperBound)).contains(byteCount) }
    public var requiresDownloadStaging: Bool { SeafileSession.stagedDownloadSizes.contains(Int(byteCount)) }
    public var canReadText: Bool { (0...Int64(SeafileSession.maximumTextBytes)).contains(byteCount) }
    public var canCopyToNewFile: Bool { (1...Int64(SeafileUploadSelection.maximumBytes)).contains(byteCount) }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct SeafileRevisionHistory: Sendable, CustomReflectable {
    let pageID: UUID
    let item: SeafileItem
    public let versions: [SeafilePriorVersion]
    public let isIncomplete: Bool

    public var fileName: String { item.name }
    public var canCompare: Bool { item.canReadText }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

/// A checked earlier version can back a new copy without granting original Save.
@_spi(ApplicationOwnership)
public struct SeafileEarlierDraft: Sendable, CustomReflectable {
    let item: SeafileItem
    let folder: SeafileLocation
    let version: SeafilePriorVersion

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct SeafileLibraryHistory: Sendable, CustomReflectable {
    public struct Entry: Sendable, CustomReflectable {
        public let timestamp: Date
        public let summary: String
        public let labels: [String]
        public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    static let pageSize = 25
    public let libraryName: String
    public let entries: [Entry]
    public let hasEarlierEntries: Bool
    public let omittedEntries: Bool
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    static func read(_ body: Data, libraryName: String, validID: (String) -> Bool) throws -> Self {
        struct Reply: Decodable {
            struct Row: Decodable {
                enum CodingKeys: String, CodingKey { case commitID = "commit_id", time, description, tags }
                let commitID: String?
                let time: String?
                let description: String?
                let tags: [String]?
            }
            let data: [Row]
            let more: Bool
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: body) else { throw SeafileFailure.unexpectedReply }
        guard reply.data.count <= pageSize else { throw SeafileFailure.responseLimit }
        var seen: Set<String> = []
        let rows = reply.data.compactMap { row -> Entry? in
            guard let id = row.commitID, validID(id), seen.insert(id).inserted,
                  let value = row.time, value.utf8.count <= 64,
                  let timestamp = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
                    ?? (try? Date.ISO8601FormatStyle().parse(value)),
                  (0...253_402_300_799).contains(timestamp.timeIntervalSince1970),
                  (row.tags?.count ?? 0) <= 8 else { return nil }
            let labels = (row.tags ?? []).compactMap { displayText($0, maximumBytes: 64) }
            guard labels.count == (row.tags?.count ?? 0) else { return nil }
            let summary = row.description.flatMap { displayText($0, maximumBytes: 384) }
            if let text = row.description, !text.isEmpty && summary == nil { return nil }
            return Entry(timestamp: timestamp, summary: summary ?? "Library updated", labels: labels)
        }
        return .init(libraryName: libraryName, entries: rows,
            hasEarlierEntries: reply.more, omittedEntries: rows.count != reply.data.count)
    }

    private static func displayText(_ text: String, maximumBytes: Int) -> String? {
        guard text.utf8.count <= maximumBytes,
              !text.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .format || CharacterSet.controlCharacters.contains($0) && !$0.properties.isWhitespace
              }) else { return nil }
        let cleaned = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return cleaned.isEmpty ? nil : cleaned
    }
}
