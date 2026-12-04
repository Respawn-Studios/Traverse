@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation

/// A short list of provider-reported removed names in the displayed folder.
/// A removed name is not itself proof of a downloadable or deleted file.
@_spi(ApplicationOwnership)
public struct DropboxDeletedEntries: Sendable, CustomReflectable {
    public struct Item: Identifiable, Sendable, CustomReflectable {
        public let id = UUID()
        public let name: String
        let path: String

        init?(_ wire: DropboxEntry.Wire, parent: String) {
            guard wire.tag == "deleted", wire.id == nil, let name = wire.name,
                  DownloadTreeManifest.localName(Data(name.utf8)) != nil, !name.contains("\\"),
                  let path = wire.path_lower, path.utf8.count <= 4_096,
                  path.utf8.starts(with: (parent + "/").utf8),
                  !path.utf8.dropFirst(parent.utf8.count + 1).contains(47),
                  DropboxPublicationIntent.matchesName(path, parent + "/" + name) else { return nil }
            self.name = name
            self.path = path
        }

        func matches(_ other: Self) -> Bool {
            path.utf8.elementsEqual(other.path.utf8) && name.utf8.elementsEqual(other.name.utf8)
        }

        public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
    }

    public let items: [Item]
    public let isIncomplete: Bool
    let pageID: UUID
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct DropboxDeletedVersion: Sendable, CustomReflectable {
    public let deletedAt: Date
    public var byteCount: Int64? { revision.byteCount }
    public var name: String { item.name }
    public var modifiedAt: Date? { revision.modifiedAt }
    public var canCopyToNewFile: Bool {
        byteCount.map { (1...Int64(DropboxUploadSelection.maximumBytes)).contains($0) } == true
    }
    let item: DropboxDeletedEntries.Item
    let pageID: UUID
    let revision: DropboxEntry
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

extension DropboxClient {
    func requireSameDeletion(_ version: DropboxDeletedVersion, in folder: DropboxFolderLocation,
                             confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        guard await current() else { throw DropboxFailure.changed }
        let fresh = try await inspectDeletedFile(version.item, in: folder, pageID: version.pageID)
        guard fresh.deletedAt == version.deletedAt, fresh.modifiedAt == version.modifiedAt,
              fresh.revision.matchesFileVersion(version.revision), await current() else { throw DropboxFailure.changed }
    }

    private struct DeletedMetadataArgument: Encodable {
        let path: String
        let include_deleted = true
    }

    private struct DeletedRevisionsArgument: Encodable {
        let path: String
        let mode = [".tag": "path"]
        let limit = 1
    }

    private struct DeletedRevisions: Decodable {
        let entries: [DropboxEntry.Wire]
        let is_deleted: Bool
        let server_deleted: String?
    }

    func inspectDeletedFile(_ item: DropboxDeletedEntries.Item, in folder: DropboxFolderLocation, pageID: UUID)
        async throws -> DropboxDeletedVersion {
        let parent = folder.segments.last?.wirePath ?? ""
        guard try await validate(folder) else { throw DropboxFailure.accessDenied }

        func validateRemovedName() async throws {
            let input = DeletedMetadataArgument(path: item.path)
            let wire: DropboxEntry.Wire = try await decode(.metadata, body: JSONEncoder().encode(input), maximum: 256 << 10)
            guard let actual = DropboxDeletedEntries.Item(wire, parent: parent), item.matches(actual) else { throw DropboxFailure.changed }
        }

        try await validateRemovedName()
        let input = DeletedRevisionsArgument(path: item.path)
        let reply: DeletedRevisions
        do { reply = try await decode(.listRevisions, body: JSONEncoder().encode(input), maximum: 256 << 10) }
        catch DropboxFailure.changed { throw DropboxFailure.deletedVersionUnavailable }
        // Dropbox can report is_deleted for a moved item. A positive deletion
        // time and exact old path are both required before offering a copy.
        guard reply.is_deleted, let stamp = reply.server_deleted,
              let deletedAt = (try? Date.ISO8601FormatStyle().parse(stamp))
                ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp)),
              reply.entries.count == 1, let row = reply.entries.first.flatMap({ DropboxEntry($0, expecting: .file) }),
              row.parent.utf8.elementsEqual(parent.utf8), row.wirePath.utf8.elementsEqual(item.path.utf8),
              row.name.utf8.elementsEqual(item.name.utf8), let modified = row.modifiedAt, modified <= deletedAt,
              !row.hasSharingOrLock, row.canReadFile(upTo: DropboxSession.maximumDownloadBytes)
        else { throw DropboxFailure.deletedVersionUnavailable }
        try await validateRemovedName()
        guard try await validate(folder) else { throw DropboxFailure.changed }
        return .init(deletedAt: deletedAt, item: item, pageID: pageID, revision: row)
    }
}
