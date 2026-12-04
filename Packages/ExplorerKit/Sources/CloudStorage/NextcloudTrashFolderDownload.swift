import FileOperations
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation

struct NextcloudTrashTreeEntry: Equatable, Sendable {
    let path: [String]
    let isFolder: Bool
    let byteCount: Int64?
    let fileID: String
    let instanceID: String
    let version: String?
    let name: String?
    let location: String?
    let deleted: String?

    func identifies(_ selected: NextcloudTrashEntry) -> Bool {
        isFolder && path == [selected.leaf] && fileID == selected.fileID && instanceID == selected.instanceID
            && name == selected.name && location == selected.originalLocation
            && deleted == String(Int64(selected.deletedAt.timeIntervalSince1970))
            && selected.tag.map { $0.value == version } != false
    }
}

struct NextcloudTrashTreeListing: Sendable {
    let root: NextcloudTrashTreeEntry
    let children: [NextcloudTrashTreeEntry]
}

struct NextcloudTrashFolderDownloadSnapshot: Equatable, Sendable {
    let selected: NextcloudTrashEntry
    let folders: [NextcloudTrashTreeEntry]
    let files: [NextcloudTrashTreeEntry]
    let manifest: DownloadTreeManifest
}

extension WebDAVClient {
    func captureNextcloudTrashFolder(_ selected: NextcloudTrashEntry) async throws -> NextcloudTrashFolderDownloadSnapshot {
        guard selected.canDownloadFolderCopy else { throw WebDAVFailure.folderDownloadUnavailable }
        try await checkNextcloudTrashItem(selected)
        let root = try await nextcloudTrashTree([selected.leaf], includesChildren: true)
        guard root.root.identifies(selected) else { throw WebDAVFailure.changed }
        let maximumFolders = CloudFolderDownloadProducer.maximumFolders
        let maximumFiles = CloudFolderDownloadProducer.maximumFiles
        let maximumDepth = CloudFolderDownloadProducer.maximumDepth
        let maximumBytes = Int64(CloudDownloadProducer.maximumBufferedBytes)

        var nodes: [DownloadTreeManifest.Node] = []
        var folders: [NextcloudTrashTreeEntry] = []
        var files: [NextcloudTrashTreeEntry] = []
        var fileIDs = Set<String>(), instanceIDs = Set<String>(), bytes: Int64 = 0
        func insert(_ item: NextcloudTrashTreeEntry) throws {
            guard fileIDs.insert(item.fileID).inserted, instanceIDs.insert(item.instanceID).inserted else {
                throw WebDAVFailure.folderDownloadUnavailable
            }
        }
        func capture(_ listing: NextcloudTrashTreeListing, beneath relative: [Data]) async throws {
            try Task.checkCancellation()
            let folder = listing.root
            guard folder.isFolder, relative.count <= maximumDepth, folders.count <= maximumFolders,
                  listing.children.count <= maximumFiles + maximumFolders - nodes.count + 1,
                  relative.count < maximumDepth || listing.children.isEmpty else { throw WebDAVFailure.folderDownloadUnavailable }
            try insert(folder)
            folders.append(folder)
            nodes.append(.init(components: relative, size: nil))
            let ordered = listing.children.sorted { ($0.path.last ?? "").utf8.lexicographicallyPrecedes(($1.path.last ?? "").utf8) }
            for child in ordered {
                guard child.path.dropLast().elementsEqual(folder.path), let leaf = child.path.last?.removingPercentEncoding,
                      !leaf.contains("\\"), DownloadTreeManifest.localName(Data(leaf.utf8)) != nil else {
                    throw WebDAVFailure.folderDownloadUnavailable
                }
                let components = relative + [Data(leaf.utf8)]
                if child.isFolder {
                    let branch = try await nextcloudTrashTree(child.path, includesChildren: true)
                    guard branch.root == child else { throw WebDAVFailure.changed }
                    try await capture(branch, beneath: components)
                } else {
                    guard files.count < maximumFiles, let count = child.byteCount,
                          (0...Int64(WebDAVSession.maximumNextcloudTrashCopyBytes)).contains(count) else {
                        throw WebDAVFailure.folderDownloadUnavailable
                    }
                    guard count <= maximumBytes - bytes else {
                        throw WebDAVFailure.folderDownloadSizeLimit(maximumMiB: Int(maximumBytes >> 20))
                    }
                    try insert(child)
                    bytes += count
                    nodes.append(.init(components: components, size: UInt64(count)))
                    files.append(child)
                }
            }
        }
        try await capture(root, beneath: [])
        try await checkNextcloudTrashItem(selected)
        guard try await nextcloudTrashTree(root.root.path, includesChildren: false).root == root.root,
              let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw WebDAVFailure.changed }
        return .init(selected: selected, folders: folders, files: files, manifest: manifest)
    }
}
