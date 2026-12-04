import ExplorerCore
import Foundation

@_spi(ApplicationOwnership)
public struct DropboxPriorVersion: Identifiable, Sendable, CustomReflectable {
    public let id = UUID()
    public let timestamp: Date
    let entry: DropboxEntry

    public var byteCount: Int64? { entry.byteCount }
    public var canDownload: Bool { entry.canReadFile(upTo: DropboxSession.stagedDownloadSizes.upperBound) }
    public var requiresDownloadStaging: Bool {
        canDownload && byteCount.map { DropboxSession.stagedDownloadSizes.contains(Int($0)) } == true
    }
    public var canReadText: Bool { entry.canReadFile(upTo: DropboxSession.maximumTextBytes) }
    public var canRestore: Bool { entry.canReadFile(upTo: DropboxSession.maximumVersionRestoreBytes) }
    public var canCopyToNewFile: Bool {
        byteCount.map { $0 > 0 } == true && entry.canReadFile(upTo: DropboxUploadSelection.maximumBytes)
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct DropboxRevisionHistory: Sendable, CustomReflectable {
    let item: DropboxItem
    let pageID: UUID
    public let versions: [DropboxPriorVersion]
    public let isIncomplete: Bool

    public var fileName: String { item.name }
    public var canCompare: Bool { item.canReadText }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

extension DropboxClient {
    private static let revisionLimit = 20

    private struct Revisions: Decodable {
        let entries: [DropboxEntry.Wire]
        let is_deleted: Bool
        let has_more: Bool?
    }

    private struct RevisionArgument: Encodable {
        let path: String
        let mode = [".tag": "id"]
        let limit: Int
    }

    private func boundedRevisions(of id: String) async throws -> Revisions {
        let query = RevisionArgument(path: id, limit: Self.revisionLimit)
        let reply: Revisions = try await decode(.listRevisions, body: JSONEncoder().encode(query), maximum: 512 << 10)
        guard !reply.is_deleted, reply.entries.count <= Self.revisionLimit else { throw DropboxFailure.changed }
        return reply
    }

    func priorVersions(of current: DropboxEntry, in folder: DropboxFolderLocation)
        async throws -> (versions: [DropboxPriorVersion], isIncomplete: Bool) {
        guard current.canReadFile(upTo: .max),
              current.parent.utf8.elementsEqual((folder.segments.last?.wirePath ?? "").utf8)
        else { throw DropboxFailure.unsupportedFile }
        try await recheckFile(current, in: folder)
        let reply = try await boundedRevisions(of: current.id)
        var incomplete = reply.has_more != false
        var foundCurrent = false
        var seen = Set<String>()
        var earlier: [DropboxPriorVersion] = []
        for wire in reply.entries {
            guard wire.id == current.id, let revision = wire.rev, DropboxEntry.validRevision(revision),
                  seen.insert(revision).inserted else { throw DropboxFailure.changed }
            if revision == current.revision {
                guard let live = DropboxEntry(wire, expecting: .file), live.matchesFileVersion(current) else {
                    throw DropboxFailure.changed
                }
                foundCurrent = true
                continue
            }
            // The ID-scoped result can include versions from earlier names and
            // folders. Only offer rows still in the currently checked path.
            guard let row = DropboxEntry(wire, expecting: .file), let timestamp = row.modifiedAt,
                  row.wirePath.utf8.elementsEqual(current.wirePath.utf8), row.name.utf8.elementsEqual(current.name.utf8)
            else { incomplete = true; continue }
            earlier.append(.init(timestamp: timestamp, entry: row))
        }
        guard foundCurrent else { throw DropboxFailure.changed }
        try await recheckFile(current, in: folder)
        return (earlier, incomplete)
    }

    func recheckPriorVersion(_ version: DropboxPriorVersion, of current: DropboxEntry, in folder: DropboxFolderLocation) async throws {
        let live = try await priorVersions(of: current, in: folder)
        guard live.versions.contains(where: {
            $0.entry.matchesFileVersion(version.entry) && $0.timestamp == version.timestamp
        }) else { throw DropboxFailure.changed }
    }

    func hasMatchingEarlierUpdateRevision(_ update: DropboxContentUpdate, current: DropboxEntry,
                                          in folder: DropboxPublicationFolder?) async throws -> Bool {
        guard current.id == update.original.fileID, let headTime = current.modifiedAt else { return false }
        let reply: Revisions
        do { reply = try await boundedRevisions(of: current.id) }
        catch DropboxFailure.changed { return false }
        var seen = Set<String>()
        var onPath: [DropboxEntry] = []
        for wire in reply.entries {
            guard wire.id == current.id, let revision = wire.rev, DropboxEntry.validRevision(revision),
                  seen.insert(revision).inserted else { return false }
            if let row = DropboxEntry(wire, expecting: .file), row.wirePath.utf8.elementsEqual(current.wirePath.utf8) {
                onPath.append(row)
            }
        }
        guard onPath.contains(where: { $0.matchesFileVersion(current) && $0.modifiedAt == headTime }),
              let opened = onPath.first(where: { $0.revision == update.original.revision }),
              update.original.matches(opened, at: update.original.name, in: folder),
              let openedTime = opened.modifiedAt, openedTime < headTime else { return false }
        let matches = onPath.filter { row in
            guard let time = row.modifiedAt, openedTime < time, time < headTime else { return false }
            return update.matches(row, in: folder)
        }
        return matches.count == 1
    }
}
