import Foundation
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage

@_spi(ApplicationOwnership)
public struct SeafileTrashReport: Sendable, CustomReflectable {
    struct FileVersion: Equatable, Sendable {
        let path: Data
        let commit: String
        let object: String
        let byteCount: Int64
        let deletedAt: Date
    }

    struct FolderVersion: Equatable, Sendable {
        let path: Data
        let commit: String
        let deletedAt: Date
    }

    public struct Item: Identifiable, Sendable, CustomReflectable {
        public let id = UUID()
        public let name: String
        public let originalFolder: String
        public let isFolder: Bool
        public let byteCount: Int64?
        public let deletedAt: Date
        let removalCommit: String?
        let version: FileVersion?
        let folderVersion: FolderVersion?
        public var canDownload: Bool { version != nil }
        public var canDownloadFolder: Bool { folderVersion != nil }
        public var canOpenFormerFolder: Bool { removalCommit != nil }
        public var canCompareText: Bool {
            version.map { (0...Int64(SeafileSession.maximumTextBytes)).contains($0.byteCount) } == true
        }
        public var canCopyToNewFile: Bool {
            version.map { (1...Int64(SeafileUploadSelection.maximumBytes)).contains($0.byteCount) } == true
        }
        public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

        func matchesFormerFolder(of other: Self) -> Bool {
            removalCommit != nil && removalCommit == other.removalCommit && deletedAt == other.deletedAt
                && name.utf8.elementsEqual(other.name.utf8) && originalFolder.utf8.elementsEqual(other.originalFolder.utf8)
                && isFolder == other.isFolder && byteCount == other.byteCount
        }
    }

    public static let maximumDays = 90
    public let libraryName: String
    public let items: [Item]
    public let isIncomplete: Bool
    let pageID: UUID
    let libraryID: String
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct SeafileTrashFolderDownload: Sendable, CustomReflectable {
    let pageID: UUID
    let libraryID: String
    let removal: SeafileTrashReport.FolderVersion
    let snapshot: SeafileTrashFolderSnapshot
    public let name: String
    public var fileCount: Int { snapshot.manifest.files }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct SeafileTrashFolderSnapshot: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let path: Data
        let object: String
        let bytes: Int64?
    }

    let manifest: DownloadTreeManifest
    let folders: [Entry]
    let files: [Entry]
}

struct SeafileCommitDirectoryReply: Decodable {
    struct Row: Decodable {
        enum Kind: String, Decodable { case directory = "dir", file }
        let name: String
        let parent: String
        let object: String
        let type: Kind
        let size: Int64?

        private enum CodingKeys: String, CodingKey {
            case name, parent = "parent_dir", object = "obj_id", type, size
        }
    }

    let entries: [Row]
    private enum CodingKeys: String, CodingKey { case entries = "dirent_list" }
}

struct SeafileTrashReply: Decodable {
    struct Row: Decodable {
        let name: String?
        let parent: String?
        let folder: Bool?
        let deleted: String?
        let bytes: Int64?
        let commit: String?
        let object: String?

        private enum CodingKeys: String, CodingKey {
            case name = "obj_name", parent = "parent_dir", folder = "is_dir", deleted = "deleted_time", bytes = "size"
            case commit = "commit_id", object = "obj_id"
        }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            name = try? values.decode(String.self, forKey: .name)
            parent = try? values.decode(String.self, forKey: .parent)
            folder = try? values.decode(Bool.self, forKey: .folder)
            deleted = try? values.decode(String.self, forKey: .deleted)
            bytes = try? values.decode(Int64.self, forKey: .bytes)
            commit = try? values.decode(String.self, forKey: .commit)
            object = try? values.decode(String.self, forKey: .object)
        }

        func item(validatingObjectID validID: (String) -> Bool) -> SeafileTrashReport.Item? {
            guard let name, WebDAVServer.wireSegment(name) != nil, let parent, let folder, let deleted,
                  deleted.utf8.count <= 64, parent.hasPrefix("/"), parent.utf8.count <= 4_096 else { return nil }
            let path = parent.dropFirst()
            let trimmed = path.hasSuffix("/") ? path.dropLast() : path
            let parts = trimmed.isEmpty ? [] : trimmed.split(separator: "/", omittingEmptySubsequences: false)
            guard (parent == "/" || !parts.isEmpty), parts.count <= 32,
                  parts.allSatisfy({ WebDAVServer.wireSegment(String($0)) != nil }),
                  let date = (try? Date.ISO8601FormatStyle().parse(deleted))
                    ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(deleted)),
                  folder || bytes.map({ $0 >= 0 }) == true else { return nil }
            let original = "/" + parts.joined(separator: "/")
            let itemPath = Data((original == "/" ? original + name : original + "/" + name).utf8)
            let version: SeafileTrashReport.FileVersion?
            if !folder, let bytes, bytes <= Int64(CloudDownloadProducer.maximumBufferedBytes),
               let commit, let object, validID(commit), validID(object) {
                version = .init(path: itemPath, commit: commit, object: object, byteCount: bytes, deletedAt: date)
            } else { version = nil }
            // Seahub's Trash folder entries have a commit but no object ID.
            // The selected directory's object is bound by the snapshot's parent.
            let folderVersion: SeafileTrashReport.FolderVersion? = if folder, let commit, validID(commit),
                DownloadTreeManifest.localName(Data(name.utf8)) != nil, itemPath.count <= 4_096 {
                .init(path: itemPath, commit: commit, deletedAt: date)
            } else { nil }
            return .init(name: name, originalFolder: original, isFolder: folder,
                byteCount: folder ? nil : bytes, deletedAt: date, removalCommit: commit.flatMap { validID($0) ? $0 : nil },
                version: version, folderVersion: folderVersion)
        }
    }

    let data: [Row]
    let more: Bool
    let scanState: String?

    private enum CodingKeys: String, CodingKey { case data, more, scanState = "scan_stat" }
}
