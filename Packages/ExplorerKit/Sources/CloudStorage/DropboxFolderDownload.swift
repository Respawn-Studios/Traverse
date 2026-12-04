import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation

@_spi(ApplicationOwnership)
public struct DropboxFolderDownload: Sendable, CustomReflectable {
    let pageID: UUID
    let itemID: UUID
    let snapshot: DropboxFolderDownloadSnapshot

    public var name: String { snapshot.folders[0].name }
    public var fileCount: Int { snapshot.manifest.files }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct DropboxFolderDuplicate: Sendable, CustomReflectable {
    let pageID: UUID
    let itemID: UUID
    let snapshot: DropboxFolderDownloadSnapshot
    let files: [CloudUploadGroup.File<DropboxFolderDownloadSnapshot.File>]

    public var name: String { snapshot.folders[0].name }
    public var fileNames: [String] { files.map(\.name) }
    public var byteCount: Int { Int(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct DropboxFolderDownloadSnapshot: Sendable {
    struct File: Sendable {
        let entry: DropboxEntry
        let parent: DropboxFolderLocation

        func matches(_ other: Self) -> Bool {
            parent == other.parent && entry.matchesFileVersion(other.entry)
        }
    }

    let manifest: DownloadTreeManifest
    let folders: [DropboxFolderLocation]
    let files: [File]

    func matches(_ other: Self) -> Bool {
        manifest == other.manifest && folders == other.folders && files.count == other.files.count
            && zip(files, other.files).allSatisfy { $0.matches($1) }
    }
}

extension DropboxClient {
    func recheckFlatFolder(_ original: DropboxFolderDownloadSnapshot, before deadline: ContinuousClock.Instant,
                           confirming current: @MainActor @Sendable () -> Bool) async throws {
        try Task.checkCancellation()
        guard let folder = original.folders.first, await current(), ContinuousClock.now < deadline else { throw DropboxFailure.changed }
        let fresh = try await captureFolderDownload(folder, deadline: deadline, flat: true)
        guard original.matches(fresh), await current(), ContinuousClock.now < deadline else { throw DropboxFailure.changed }
    }

    func captureFolderDownload(_ source: DropboxFolderLocation, deadline: ContinuousClock.Instant = .now + .seconds(60),
                               flat: Bool = false)
        async throws -> DropboxFolderDownloadSnapshot {
        try Task.checkCancellation()
        guard source.nameSearch == nil, let root = source.segments.last else { throw DropboxFailure.folderDownloadUnavailable }
        let limits = CloudFolderDownloadProducer.self
        var nodes: [DownloadTreeManifest.Node] = []
        var folders: [DropboxFolderLocation] = []
        var files: [DropboxFolderDownloadSnapshot.File] = []
        var knownIDs: Set<String> = [root.fileID]
        var remainingBytes = Int64(DropboxSession.maximumDownloadBytes)

        func capture(_ folder: DropboxFolderLocation, at relative: [Data]) async throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw DropboxFailure.unavailable }
            guard relative.count <= limits.maximumDepth, folders.count <= limits.maximumFolders
            else { throw DropboxFailure.folderDownloadUnavailable }
            let listing = try await list(folder, forFolderDownload: true)
            guard !listing.isIncomplete, listing.items.count <= limits.maximumFiles + limits.maximumFolders,
                  relative.count < limits.maximumDepth || listing.items.isEmpty else { throw DropboxFailure.folderDownloadUnavailable }
            folders.append(folder)
            nodes.append(.init(components: relative, size: nil))
            for row in listing.items.sorted(by: { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }) {
                let name = Data(row.name.utf8)
                guard DownloadTreeManifest.localName(name) != nil, !row.entry.hasSharingOrLock,
                      knownIDs.insert(row.entry.id).inserted else { throw DropboxFailure.folderDownloadUnavailable }
                let components = relative + [name]
                if let child = row.folder {
                    guard !flat else { throw DropboxFailure.folderPaneCopyUnavailable }
                    try await capture(child, at: components)
                } else {
                    guard files.count < limits.maximumFiles, row.entry.hasExplicitSharedMembers == false,
                          let size = row.byteCount, row.entry.canReadFile(upTo: Int(remainingBytes))
                    else { throw DropboxFailure.folderDownloadUnavailable }
                    remainingBytes -= size
                    nodes.append(.init(components: components, size: UInt64(size)))
                    files.append(.init(entry: row.entry, parent: folder))
                }
            }
        }

        try await capture(source, at: [])
        guard ContinuousClock.now < deadline else { throw DropboxFailure.unavailable }
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw DropboxFailure.folderDownloadUnavailable }
        return .init(manifest: manifest, folders: folders, files: files)
    }
}
