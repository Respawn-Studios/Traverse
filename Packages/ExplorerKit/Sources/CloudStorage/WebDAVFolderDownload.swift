import ExplorerCore
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
import Foundation

enum WebDAVUnsharedExport: Equatable, Sendable {
    case classic
    case ownCloudServer
    case space(provider: WebDAVProvider, spaceID: String, rootID: String)
    case project(provider: WebDAVProvider, route: PersonalSpaceProjectRoute)

    var provider: WebDAVProvider {
        switch self {
        case .classic: .nextcloud
        case .ownCloudServer: .ownCloudServer
        case .space(let provider, _, _), .project(let provider, _): provider
        }
    }

    func admitsFolder(_ folder: WebDAVResource) -> Bool {
        guard folder.isIdentifiedUnsharedFolder else { return false }
        return admitsSpaceMember(folder)
    }

    func admitsFile(_ file: WebDAVResource) -> Bool {
        guard !file.isFolder else { return false }
        switch self {
        case .classic: return file.canExportUnsharedFile
        case .ownCloudServer:
            return file.fileID != nil && file.instanceFileID != nil && file.permissions.map {
                !$0.isEmpty && !$0.contains(where: { "SMX".contains($0) })
            } == true
        case .space, .project: return admitsSpaceMember(file)
        }
    }

    private func admitsSpaceMember(_ node: WebDAVResource) -> Bool {
        switch self {
        case .space(let provider, let spaceID, let rootID):
            return Self.admitsSpaceMember(node, spaceID: spaceID, rootID: rootID, requiresRead: provider == .ownCloudInfiniteScale)
        case .project(_, let route):
            return Self.admitsSpaceMember(node, spaceID: route.driveID, rootID: route.rootFileID, requiresRead: true)
        default: return true
        }
    }

    private static func admitsSpaceMember(_ node: WebDAVResource, spaceID: String, rootID: String, requiresRead: Bool) -> Bool {
        guard let id = node.fileID, id == node.instanceFileID, let permissions = node.permissions,
              !permissions.isEmpty, !permissions.contains(where: { "SMX".contains($0) }),
              !requiresRead || permissions.contains("R") else { return false }
        if node.path.isEmpty { return id == rootID }
        let parts = id.split(separator: "!", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].utf8.elementsEqual(spaceID.utf8),
              let uuid = UUID(uuidString: String(parts[1])) else { return false }
        return parts[1] == uuid.uuidString.lowercased() && id != rootID
    }
}

enum WebDAVFolderReadScope: Equatable, Sendable {
    case unshared(WebDAVUnsharedExport)
    case standard

    var unshared: WebDAVUnsharedExport? {
        if case .unshared(let scope) = self { return scope }
        return nil
    }

    var fileBinding: WebDAVFileVersionBinding { self == .standard ? .pathAndStrongTag : .fileID }

    func admitsFolder(_ folder: WebDAVResource) -> Bool { unshared?.admitsFolder(folder) ?? folder.isFolder }
    func admitsFile(_ file: WebDAVResource) -> Bool { unshared?.admitsFile(file) ?? !file.isFolder }

    func matchesFolder(_ expected: WebDAVResource, _ observed: WebDAVResource) -> Bool {
        if self == .standard { return expected.matchesCollectionPath(observed) }
        return expected.matchesFolder(observed)
    }
}

/// Captures the displayed collection and its bounded file inventory. This is
/// metadata until a user chooses a checked local receiver.
@_spi(ApplicationOwnership)
public struct WebDAVFolderDownload: Sendable, CustomReflectable {
    enum Contents: Sendable {
        case live(WebDAVFolderDownloadSnapshot)
        case trash(NextcloudTrashFolderDownloadSnapshot)
    }
    let pageID: UUID
    let itemID: UUID
    let contents: Contents

    public var name: String {
        switch contents {
        case .live(let snapshot): snapshot.folder.name
        case .trash(let snapshot): snapshot.selected.name
        }
    }
    private var manifest: DownloadTreeManifest {
        switch contents {
        case .live(let snapshot): snapshot.manifest
        case .trash(let snapshot): snapshot.manifest
        }
    }
    public var fileCount: Int { manifest.files }
    public var folderCount: Int { manifest.folders }
    public var logicalBytes: Int64 { Int64(manifest.logicalBytes) }
    public var requiresStaging: Bool { manifest.logicalBytes > CloudDownloadProducer.maximumBufferedBytes }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

struct WebDAVFolderDownloadSnapshot: Sendable {
    let scope: WebDAVFolderReadScope
    let ancestors: [WebDAVResource]
    let collections: [WebDAVResource]
    let files: [WebDAVResource]
    let manifest: DownloadTreeManifest
    var folder: WebDAVResource { collections[0] }

    func matches(_ other: Self) -> Bool {
        scope == other.scope && ancestors.count == other.ancestors.count
            && zip(ancestors, other.ancestors).allSatisfy { scope.matchesFolder($0, $1) }
            && collections.count == other.collections.count
            && zip(collections, other.collections).allSatisfy { scope.matchesFolder($0, $1) && $0.etag == $1.etag }
            && manifest == other.manifest && files.count == other.files.count
            && zip(files, other.files).allSatisfy { $0.matchesFileVersion($1, binding: scope.fileBinding) }
    }
}

extension WebDAVFolderPage {
    public func canDownloadFolder(_ item: WebDAVItem) -> Bool {
        downloadFolderResources(for: item) != nil || trashFolderDownload(for: item) != nil
    }

    func trashFolderDownload(for item: WebDAVItem) -> NextcloudTrashEntry? {
        guard folder.provider == .nextcloud, folder.isTrash, !isIncomplete else { return nil }
        return items.first { $0.id == item.id }?.downloadableTrashFolder
    }

    func downloadFolderResources(for item: WebDAVItem) -> (parent: WebDAVResource, folder: WebDAVResource)? {
        guard folder.provider.supportsCheckedFolderDownload, folder.isFiles, !isIncomplete, folder.path.count <= 8,
              let parent = observedFolder, parent.isFolder,
              let selected = items.first(where: { $0.id == item.id })?.resource, selected.isFolder,
              selected.path.dropLast().elementsEqual(parent.path),
              DownloadTreeManifest.localName(Data(selected.name.utf8)) != nil, !selected.name.contains("\\")
        else { return nil }
        if isProjectSpace {
            guard let scope = personalFolderScope, scope.admitsFolder(parent), scope.admitsFolder(selected) else { return nil }
        } else if !folder.provider.usesStandardDAV && (!parent.isIdentifiedUnsharedFolder || !selected.isIdentifiedUnsharedFolder) {
            return nil
        }
        return (parent, selected)
    }
}

extension WebDAVClient {
    func listCheckedStandardChild(_ child: WebDAVResource, in parent: WebDAVResource,
                                  confirming current: @MainActor @Sendable () -> Bool) async throws -> WebDAVListing {
        guard fileVersionBinding == .pathAndStrongTag, parent.path.count <= 8, !child.path.isEmpty,
              child.path.dropLast().elementsEqual(parent.path), await current() else { throw WebDAVFailure.changed }
        try await checkStandardPrincipal()
        let ancestors = try await checkedFolderTrail(to: parent, scope: .standard)
        guard ancestors.last?.etag == parent.etag, await current() else { throw WebDAVFailure.changed }
        let listing = try await list(child.path)
        guard child.matchesCollectionPath(listing.subject), child.etag == listing.subject.etag, !listing.isIncomplete
        else { throw WebDAVFailure.changed }
        let observed = try await checkedFolderTrail(to: child, scope: .standard)
        guard observed.count == ancestors.count + 1, observed.last?.etag == child.etag,
              zip(ancestors, observed).allSatisfy({ $0.matchesCollectionPath($1) && $0.etag == $1.etag })
        else { throw WebDAVFailure.changed }
        try await checkStandardPrincipal()
        guard await current() else { throw WebDAVFailure.changed }
        return listing
    }

    func checkedFolderTrail(to parent: WebDAVResource, scope: WebDAVFolderReadScope) async throws -> [WebDAVResource] {
        try await checkedFolderTrail(at: parent.path, scope: scope) { scope.matchesFolder(parent, $0) }
    }

    func checkedFolderTrail(at path: [String], scope: WebDAVFolderReadScope,
                            matchingParent: @Sendable (WebDAVResource) -> Bool) async throws -> [WebDAVResource] {
        var trail = [WebDAVResource]()
        for depth in 0...path.count {
            let node = try await inspect(Array(path.prefix(depth)), collection: true)
            guard scope.admitsFolder(node) else { throw WebDAVFailure.folderDownloadUnavailable }
            trail.append(node)
        }
        guard let containing = trail.last, matchingParent(containing) else { throw WebDAVFailure.changed }
        guard scope == .standard || Set(trail.compactMap(\.fileID)).count == trail.count
        else { throw WebDAVFailure.folderDownloadUnavailable }
        return trail
    }

    func captureFolderDownload(_ folder: WebDAVResource, in parent: WebDAVResource, scope: WebDAVFolderReadScope,
                               allowingStaging: Bool, maximumSubfolderDepth: Int = CloudFolderDownloadProducer.maximumDepth)
        async throws -> WebDAVFolderDownloadSnapshot {
        guard scope.admitsFolder(parent), scope.admitsFolder(folder) else { throw WebDAVFailure.folderDownloadUnavailable }
        if scope == .standard { try await checkStandardPrincipal() }
        if let unshared = scope.unshared { try await checkProjectDownloadScope(unshared) }
        let trail = try await checkedFolderTrail(to: parent, scope: scope)
        var seen = Set(trail.compactMap(\.fileID))
        var nodes = [DownloadTreeManifest.Node]()
        var files = [WebDAVResource]()
        var collections = [WebDAVResource]()
        var bytes: Int64 = 0
        let maximumFiles = CloudFolderDownloadProducer.maximumFiles
        let maximumFolders = CloudFolderDownloadProducer.maximumFolders
        let maximumDepth = CloudFolderDownloadProducer.maximumDepth
        let maximumBytes = allowingStaging ? CloudFolderDownloadProducer.maximumStagedBytes : CloudDownloadProducer.maximumBufferedBytes

        func admitsUniqueIdentity(_ resource: WebDAVResource) -> Bool {
            if scope == .standard { return true }
            guard let id = resource.fileID else { return false }
            return seen.insert(id).inserted
        }

        func capture(_ folder: WebDAVResource, relative: [Data]) async throws {
            try Task.checkCancellation()
            guard relative.count <= maximumDepth, collections.count <= maximumFolders, scope.admitsFolder(folder),
                  admitsUniqueIdentity(folder) else { throw WebDAVFailure.folderDownloadUnavailable }
            let listing = try await list(folder.path)
            guard scope.admitsFolder(listing.subject), scope.matchesFolder(folder, listing.subject),
                  scope != .standard || folder.etag == listing.subject.etag else {
                throw WebDAVFailure.changed
            }
            guard !listing.isIncomplete, listing.children.count <= maximumFiles + maximumFolders - nodes.count,
                  relative.count < maximumDepth || listing.children.isEmpty else { throw WebDAVFailure.folderDownloadUnavailable }
            collections.append(listing.subject)
            nodes.append(.init(components: relative, size: nil))
            let children = listing.children.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
            for child in children {
                let leaf = Data(child.name.utf8)
                guard child.path.dropLast().elementsEqual(folder.path), DownloadTreeManifest.localName(leaf) != nil,
                      !child.name.contains("\\") else { throw WebDAVFailure.folderDownloadUnavailable }
                let path = relative + [leaf]
                if child.isFolder {
                    guard path.count <= maximumSubfolderDepth else { throw WebDAVFailure.folderPaneCopyUnavailable }
                    try await capture(child, relative: path)
                } else {
                    guard files.count < maximumFiles, scope.admitsFile(child),
                          child.canReadFile(upTo: Int.max, binding: scope.fileBinding),
                          let count = child.byteCount, admitsUniqueIdentity(child)
                    else { throw WebDAVFailure.folderDownloadUnavailable }
                    guard count <= Int64(maximumBytes) - bytes else {
                        throw WebDAVFailure.folderDownloadSizeLimit(maximumMiB: maximumBytes >> 20)
                    }
                    files.append(child)
                    nodes.append(.init(components: path, size: UInt64(count)))
                    bytes += count
                }
            }
        }
        try await capture(folder, relative: [])
        if let unshared = scope.unshared { try await checkProjectDownloadScope(unshared) }
        if scope == .standard { try await checkStandardPrincipal() }
        guard let manifest = try? DownloadTreeManifest(nodes: nodes) else { throw WebDAVFailure.folderDownloadUnavailable }
        return .init(scope: scope, ancestors: trail, collections: collections, files: files, manifest: manifest)
    }
}
