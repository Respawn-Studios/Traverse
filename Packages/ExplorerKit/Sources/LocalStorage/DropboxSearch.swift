import ExplorerCore
import Foundation

extension DropboxClient {
    private struct NameSearch: Encodable {
        struct Options: Encodable {
            let path: String
            let max_results: Int
            let filename_only = true
        }
        let query: String
        let options: Options
    }

    private struct SearchReply: Decodable {
        struct Match: Decodable {
            struct Wrapper: Decodable {
                enum CodingKeys: String, CodingKey { case tag = ".tag", metadata }
                let tag: String
                let metadata: DropboxEntry.Wire?
            }
            let metadata: Wrapper
        }
        let matches: [Match]
        let has_more: Bool
        let cursor: String?
    }

    static func nameQuery(_ proposed: String) -> String? {
        let query = proposed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(query.utf8.count), !query.contains("/"), !query.contains("\\"),
              !query.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return query
    }

    func findNames(_ query: String, in folder: DropboxFolderLocation) async throws -> DropboxPage {
        guard folder.nameSearch == nil, folder.segments.count <= Self.maximumDepth, Self.nameQuery(query) == query
        else { throw DropboxFailure.changed }
        try await validate(folder)
        let parent = folder.segments.last?.wirePath ?? ""
        let pageLimit = 40
        let request = NameSearch(query: query, options: .init(path: folder.segments.last?.fileID ?? "", max_results: pageLimit))
        var response: SearchReply = try await decode(.searchNames, body: JSONEncoder().encode(request), maximum: 1 << 20)
        var items: [DropboxItem] = []
        var seenIDs: Set<String> = [], seenPaths: Set<String> = [], cursors: Set<String> = []
        var partial = false
        for number in 1...3 {
            try Task.checkCancellation()
            guard response.matches.count <= pageLimit else { throw DropboxFailure.responseLimit }
            for match in response.matches {
                guard match.metadata.tag == "metadata", let wire = match.metadata.metadata, let entry = DropboxEntry(wire),
                      entry.wirePath.utf8.starts(with: (parent + "/").utf8) else { partial = true; continue }
                guard entry.name.range(of: query, options: [.caseInsensitive, .literal]) != nil else { continue }
                guard !seenIDs.contains(entry.id), !seenPaths.contains(entry.wirePath) else { partial = true; continue }
                seenIDs.insert(entry.id)
                seenPaths.insert(entry.wirePath)
                items.append(.init(searchMatch: entry, access: access))
            }
            guard response.has_more else { break }
            guard number < 3 else { partial = true; break }
            guard let cursor = response.cursor, (1...4_096).contains(cursor.utf8.count),
                  cursor.utf8.allSatisfy({ (33...126).contains($0) }), cursors.insert(cursor).inserted else {
                throw DropboxFailure.unexpectedReply
            }
            response = try await decode(.continueSearch, body: JSONEncoder().encode(["cursor": cursor]), maximum: 1 << 20)
        }
        try await validate(folder)
        let trail = (0...folder.segments.count).map {
            DropboxFolderLocation(connectionID: folder.connectionID, segments: Array(folder.segments.prefix($0)))
        }
        let collection = DropboxFolderLocation(connectionID: folder.connectionID, segments: folder.segments, nameSearch: query)
        return .init(id: UUID(), path: trail + [collection], items: items, isIncomplete: partial, reconnectIdentity: reconnectIdentity,
            accountDisplayName: accountDisplayName, allowsNewItems: false, nestedUploadFolder: nil)
    }

    func openContainingFolder(for item: DropboxEntry, beneath folder: DropboxFolderLocation)
        async throws -> (page: DropboxPage, selectedID: UUID) {
        try await validate(folder)
        let prefix = (folder.segments.last?.wirePath ?? "") + "/"
        guard item.wirePath.utf8.starts(with: prefix.utf8),
              let current = try await observed(item.id), item.matchesSearchLocation(current) else { throw DropboxFailure.changed }
        var segments = folder.segments
        let components = item.parent.split(separator: "/")
        guard components.count <= Self.maximumDepth, components.count >= segments.count else { throw DropboxFailure.responseLimit }
        var path = ""
        for (index, component) in components.enumerated() {
            path += "/" + String(component)
            if index < folder.segments.count {
                guard path.utf8.elementsEqual(folder.segments[index].wirePath.utf8) else { throw DropboxFailure.changed }
            } else {
                guard let parent = try await observed(path), parent.isFolder,
                      parent.wirePath.utf8.elementsEqual(path.utf8) else { throw DropboxFailure.changed }
                segments.append(parent.segment)
            }
        }
        let target = DropboxFolderLocation(connectionID: folder.connectionID, segments: segments)
        let opened = try await list(target)
        guard let selected = opened.items.first(where: { item.matchesSearchLocation($0.entry) }) else { throw DropboxFailure.changed }
        return (opened, selected.id)
    }
}

private extension DropboxEntry {
    func matchesSearchLocation(_ other: Self) -> Bool {
        id == other.id && isFolder == other.isFolder && name.utf8.elementsEqual(other.name.utf8)
            && wirePath.utf8.elementsEqual(other.wirePath.utf8)
    }
}
