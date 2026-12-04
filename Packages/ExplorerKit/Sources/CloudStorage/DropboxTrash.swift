import Foundation

extension DropboxClient {
    private struct TrashArgument: Encodable {
        let path: String
        let parent_rev: String
    }

    private struct TrashReply: Decodable { let metadata: DropboxEntry.Wire }

    private struct TrashError: Decodable {
        struct Tagged: Decodable {
            enum CodingKeys: String, CodingKey { case tag = ".tag" }
            let tag: String
        }
        struct Failure: Decodable {
            enum CodingKeys: String, CodingKey { case tag = ".tag", path_lookup, path_write }
            let tag: String
            let path_lookup: Tagged?
            let path_write: Tagged?
        }
        let error: Failure

        var declined: Bool {
            error.tag == "path_lookup" && error.path_lookup?.tag == "not_found"
                || error.tag == "path_write" && error.path_write?.tag == "conflict"
        }
    }

    func submitTrash(_ intent: DropboxPublicationIntent, source: DropboxFileVersion) async throws -> Bool {
        guard allowsNewItems, intent.account == account, intent.trash == source else { throw DropboxFailure.trashUnavailable }
        let body = try JSONEncoder().encode(TrashArgument(path: source.fileID, parent_rev: source.revision))
        let reply = try await request(.trash, body: body, maximum: 256 << 10)
        if reply.status == 409, (try? JSONDecoder().decode(TrashError.self, from: reply.body))?.declined == true { return false }
        guard reply.status == 200, let wire = try? JSONDecoder().decode(TrashReply.self, from: reply.body),
              let deleted = DropboxEntry(wire.metadata, expecting: .file), deleted.revision == source.revision,
              source.matches(deleted, at: source.name) else { throw DropboxFailure.changed }
        return true
    }

    func trashState(_ source: DropboxFileVersion) async throws -> DropboxPublicationState {
        let identified = try await observed(source.fileID, checkingExplicitMembers: true)
        let named = try await observed(source.path, checkingExplicitMembers: true)
        if let identified, let named, source.matchesOriginal(identified), source.matchesOriginal(named),
           identified.matchesFileVersion(named) { return .originalFileStillVisible }
        if identified == nil, named?.id != source.fileID { return .trashSourceAbsent }
        return .locationUnconfirmed
    }
}
