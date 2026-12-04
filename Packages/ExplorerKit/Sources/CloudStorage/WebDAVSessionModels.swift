import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
import ExplorerCore
import FileOperations
import Foundation

enum ClassicDAVFormerFolder: Sendable {
    case nextcloud(NextcloudTrashEntry, path: [String])
    case ownCloud(OwnCloudTrashFile)

    var path: [String] {
        switch self {
        case .nextcloud(_, let path): path
        case .ownCloud(let entry): entry.parent
        }
    }

    func recheck(using client: WebDAVClient) async throws {
        switch self {
        case .nextcloud(let entry, _):
            try await client.checkNextcloudTrashItem(entry)
        case .ownCloud(let entry):
            let report = try await client.listOwnCloudTrash()
            guard !report.isIncomplete, report.rows.compactMap(\.ownCloudRestore).filter({
                $0 == entry && $0.name.utf8.elementsEqual(entry.name.utf8)
            }).count == 1 else { throw WebDAVFailure.changed }
        }
    }
}

@_spi(ApplicationOwnership)
public struct WebDAVItem: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let name: String
    public let folder: WebDAVFolderLocation?
    let resource: WebDAVResource?
    let versionBinding: WebDAVFileVersionBinding
    let trashed: NextcloudTrashEntry?
    let trashSummary: WebDAVTrashSummary?
    let metadataOnly: Bool
    let allowsFileDownloads: Bool
    let allowsDownloadStaging: Bool
    public var isFolder: Bool { (resource?.isFolder ?? trashed?.isFolder ?? trashSummary?.isFolder) == true }
    public var byteCount: Int64? { resource?.byteCount ?? trashed?.byteCount ?? trashSummary?.byteCount }
    public var modifiedAt: Date? { resource?.modifiedAt }
    public var deletedAt: Date? { trashed?.deletedAt ?? trashSummary?.deletedAt }
    public var originalLocation: String? { trashed?.originalLocation ?? trashSummary?.originalLocation }
    public var isFavorite: Bool? { resource?.isFavorite }
    public var canSetFavorite: Bool { !metadataOnly && resource?.canSetFavorite == true }
    public func canBrowseVersions(on provider: WebDAVProvider) -> Bool { !metadataOnly && resource?.canBrowseVersions(on: provider) == true }
    public var canOpenInNextcloud: Bool { !metadataOnly && resource?.nextcloudBrowserFileID != nil }
    public var containingFolderNames: [String] { (resource?.path ?? []).dropLast().compactMap { $0.removingPercentEncoding } }
    public var canDownload: Bool {
        !metadataOnly && allowsFileDownloads && (resource?.canReadFile(upTo: WebDAVSession.maximumDownloadBytes, binding: versionBinding) == true
            || requiresDownloadStaging)
    }
    public var requiresDownloadStaging: Bool {
        allowsFileDownloads && allowsDownloadStaging && (byteCount ?? 0) > WebDAVSession.maximumDownloadBytes
            && resource?.canReadFile(upTo: WebDAVSession.maximumSelectedFileDownloadBytes, binding: versionBinding) == true
    }
    public var canReadText: Bool { !metadataOnly && resource?.canReadFile(upTo: WebDAVSession.maximumTextBytes, binding: versionBinding) == true }
    public var canPreviewImage: Bool { canDownload && CloudRasterSnapshot.supports(name, byteCount: byteCount) }
    public var canDownloadTrashCopy: Bool { trashed?.canDownloadCopy == true || requiresTrashDownloadStaging }
    public var requiresTrashDownloadStaging: Bool { trashed?.canDownloadStagedCopy == true }
    var ownCloudRestoreSource: OwnCloudTrashFile? { trashSummary?.ownCloudRestore }
    var downloadableTrashFolder: NextcloudTrashEntry? { trashed?.canDownloadFolderCopy == true ? trashed : nil }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public func matchesDraftOriginal(_ original: Self) -> Bool {
        guard canReadText, original.canReadText, versionBinding == original.versionBinding,
              let resource, let previous = original.resource, resource.path == previous.path
        else { return false }
        if versionBinding == .fileID, let fileID = previous.fileID, let instanceID = previous.instanceFileID {
            return resource.fileID == fileID && resource.instanceFileID == instanceID
        }
        return resource.instanceFileID == previous.instanceFileID
            && resource.matchesFileVersion(previous, binding: versionBinding)
    }

    public func matchesRenamedFile(_ original: Self, named name: String, on provider: WebDAVProvider = .nextcloud) -> Bool {
        guard let resource, let before = original.resource, !metadataOnly,
              resource.identifiesUnsharedFile(on: provider), before.canRenameFile(on: provider),
              resource.name.utf8.elementsEqual(name.utf8), resource.path.dropLast().elementsEqual(before.path.dropLast()) else { return false }
        return resource.fileID == before.fileID && resource.instanceFileID == before.instanceFileID
            && resource.etag == before.etag && resource.byteCount == before.byteCount
    }

    init(_ resource: WebDAVResource, location: WebDAVFolderLocation?, versionBinding: WebDAVFileVersionBinding = .fileID,
         metadataOnly: Bool = false, allowsFileDownloads: Bool = true, allowsDownloadStaging: Bool = false) {
        id = UUID()
        name = resource.name
        folder = location
        self.resource = resource
        self.versionBinding = versionBinding
        trashed = nil
        trashSummary = nil
        self.metadataOnly = metadataOnly
        self.allowsFileDownloads = allowsFileDownloads
        self.allowsDownloadStaging = allowsDownloadStaging
    }

    init(trashed: NextcloudTrashEntry) {
        id = UUID()
        name = trashed.name
        folder = nil
        resource = nil
        versionBinding = .fileID
        self.trashed = trashed
        trashSummary = nil
        metadataOnly = true
        allowsFileDownloads = false
        allowsDownloadStaging = false
    }

    init(trashSummary: WebDAVTrashSummary) {
        id = UUID()
        name = trashSummary.name
        folder = nil
        resource = nil
        versionBinding = .fileID
        trashed = nil
        self.trashSummary = trashSummary
        metadataOnly = true
        allowsFileDownloads = false
        allowsDownloadStaging = false
    }
}

@_spi(ApplicationOwnership)
public struct NextcloudTagCatalog: Sendable, CustomReflectable {
    public struct Entry: Identifiable, Sendable, CustomReflectable {
        public let id: UUID
        public var name: String { tag.name }
        let tag: NextcloudTag
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }
    public let tags: [Entry]
    public let isIncomplete: Bool
    let page: UUID
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct NextcloudFileTagReview: Sendable, CustomReflectable {
    public struct Entry: Identifiable, Sendable, CustomReflectable {
        public let id: UUID
        public let isAssigned: Bool
        public var name: String { tag.name }
        let tag: NextcloudTag
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let fileName: String
    public let tags: [Entry]
    let offer: UUID
    let page: UUID
    let item: UUID
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum NextcloudTagChangeOutcome: Sendable, Equatable { case updated, changed, needsRefresh }

@_spi(ApplicationOwnership)
public enum WebDAVServerChanges: Equatable, Sendable {
    case readOnly, previewCheckedChanges, qualifiedWrites

    func allowsFolderAndFavoriteChanges(on provider: WebDAVProvider) -> Bool {
        provider.usesClassicFileAPIs && (self == .qualifiedWrites || self == .previewCheckedChanges && provider == .nextcloud)
    }

    func allowsFolderCreation(on provider: WebDAVProvider) -> Bool {
        allowsFolderAndFavoriteChanges(on: provider) || (self == .previewCheckedChanges && provider == .ownCloudServer)
    }

    func allowsPersonalFolderCreation(on provider: WebDAVProvider, depth: Int) -> Bool {
        self != .readOnly && provider.usesPersonalSpace && (depth == 0 || provider == .ownCloudInfiniteScale
            || provider == .openCloud && self == .qualifiedWrites && depth == 1)
    }
}

@_spi(ApplicationOwnership)
public struct WebDAVFolderPage: Identifiable, Sendable, CustomReflectable {
    struct RowIdentity: Hashable {
        let path: [String]
        let fileID: String
        let serverID: String
        let folder: Bool

        init?(_ item: WebDAVItem) {
            guard let resource = item.resource, let fileID = resource.fileID, let serverID = resource.instanceFileID else {
                return nil
            }
            path = resource.path
            self.fileID = fileID
            self.serverID = serverID
            folder = resource.isFolder
        }
    }

    public let id: UUID
    public let serverName: String
    public let path: [WebDAVFolderLocation]
    public let items: [WebDAVItem]
    public let isIncomplete: Bool
    public let reconnectIdentity: WebDAVReconnectIdentity
    public let serverChanges: WebDAVServerChanges
    public let savedNickname: String?
    let observedFolder: WebDAVResource?
    let personalFolderScope: WebDAVUnsharedExport?
    var standardRootAccount: Data? = nil
    var standardRootFolder: StandardWebDAVRootWitness? = nil
    var standardRootFileCreation = false
    public var folder: WebDAVFolderLocation { path[path.count - 1] }
    public var isProjectSpace: Bool { reconnectIdentity.isProjectSpace }
    public var canBrowseClassicIncomingShares: Bool { folder.provider.usesClassicFileAPIs && folder.isFiles }
    public var canBrowseOpenCloudIncomingShares: Bool { folder.provider == .openCloud && folder.isFiles && !isProjectSpace }
    public var canBrowseProjectSpaces: Bool { folder.provider.usesPersonalSpace && folder.isFiles && !isProjectSpace }
    public var canBrowseTrash: Bool {
        switch folder.provider {
        case .nextcloud: !folder.isTrash
        case .openCloud, .ownCloudServer: folder.isFiles
        case .ownCloudInfiniteScale: folder.isFiles && !isProjectSpace
        default: false
        }
    }

    public var canReviewOwnCloudRestores: Bool {
        folder.provider == .ownCloudServer && (folder.isTrash || folder.isRoot)
    }

    public var offersOwnCloudTrashRestore: Bool {
        folder.provider == .ownCloudServer && folder.isTrash && serverChanges != .readOnly && !isIncomplete
            && items.contains { $0.ownCloudRestoreSource != nil }
    }

    public func canRestoreOwnCloudTrashFile(_ item: WebDAVItem) -> Bool {
        ownCloudRestoreSource(for: item) != nil
    }

    public func canRestoreOwnCloudTrashFileWithDifferentName(_ item: WebDAVItem) -> Bool {
        serverChanges == .qualifiedWrites && canRestoreOwnCloudTrashFile(item)
    }

    func ownCloudRestoreSource(for item: WebDAVItem) -> OwnCloudTrashFile? {
        guard offersOwnCloudTrashRestore else { return nil }
        return items.first(where: { $0.id == item.id })?.ownCloudRestoreSource
    }
    var allowsPersonalFolderCreation: Bool {
        folder.isFiles && !isProjectSpace && serverChanges.allowsPersonalFolderCreation(on: folder.provider, depth: folder.path.count)
    }

    public var allowsFolderChanges: Bool {
        allowsPersonalFolderCreation || serverChanges.allowsFolderCreation(on: folder.provider)
    }

    public var canReviewFolderActivity: Bool { allowsFolderChanges || standardRootAccount != nil }

    public var canCreateFolder: Bool {
        if folder.provider == .standard, folder.isRoot, standardRootFolder?.canBind == true, !isIncomplete { return true }
        guard allowsFolderChanges, folder.isFiles, !isIncomplete, let observedFolder else { return false }
        let requiresIdentifiedParent = allowsPersonalFolderCreation
            || (folder.provider == .ownCloudServer && serverChanges == .previewCheckedChanges)
        if requiresIdentifiedParent, !observedFolder.isIdentifiedUnsharedFolder { return false }
        return observedFolder.canCreateChildFolder && WebDAVFolderIntent.supportsParent(observedFolder.path)
            && (folder.isRoot || observedFolder.isIdentifiedUnsharedFolder)
    }
    public var allowsFileCopies: Bool { serverChanges != .readOnly && folder.provider == .nextcloud && folder.isFiles }
    public var canCreateFileCopy: Bool {
        allowsFileCopies && !isIncomplete && observedFolder?.canCreateChildFile == true
            && WebDAVFolderIntent.supportsParent(folder.path)
    }
    var allowsOwnCloudFileChanges: Bool {
        folder.provider == .ownCloudServer && folder.isFiles && serverChanges != .readOnly
    }
    public var allowsOwnCloudUploads: Bool { allowsOwnCloudFileChanges && WebDAVChunkedUpload.ownCloudServer.allowsPublication }
    public var canUploadOwnCloudFile: Bool {
        allowsOwnCloudUploads && canReceiveOwnCloudFileCopy
    }
    public var canReceiveOwnCloudFileCopy: Bool {
        allowsOwnCloudFileChanges && !isIncomplete && observedFolder?.canCreateChildFile == true
            && WebDAVFolderIntent.supportsParent(folder.path)
    }
    public var canUploadOwnCloudFolder: Bool {
        canUploadOwnCloudFile && canCreateFolder && observedFolder?.isIdentifiedUnsharedFolder == true
    }
    var allowsOpenCloudOriginalSave: Bool {
        guard folder.provider == .openCloud, folder.isFiles, folder.path.count <= 1, !isProjectSpace, !isIncomplete,
              serverChanges == .qualifiedWrites, case .space(.openCloud, _, _)? = personalFolderScope,
              let observedFolder, observedFolder.path == folder.path else { return false }
        return personalFolderScope?.admitsFolder(observedFolder) == true
    }
    public var allowsOriginalSaveActivity: Bool { allowsFileCopies || allowsOwnCloudFileChanges || allowsOpenCloudOriginalSave }
    public var canCreateStandardRootFile: Bool {
        folder.provider == .standard && folder.isRoot && standardRootFileCreation && canCreateFolder
    }
    public var canCreateEmptyTextFile: Bool { canCreateFileCopy || canUploadOwnCloudFile || canCreateStandardRootFile }
    public var canReviewFileCopies: Bool {
        allowsFileCopies || folder.provider == .ownCloudServer && folder.isFiles || standardRootAccount != nil
    }
    public var canReviewFileRenames: Bool { allowsFileCopies || folder.provider == .ownCloudServer && folder.isFiles }

    public func canRenameNextcloudFile(_ item: WebDAVItem) -> Bool {
        folder.provider == .nextcloud && canRenameFile(item)
    }

    public func canRenameFile(_ item: WebDAVItem) -> Bool { renameResource(for: item) != nil }

    func renameResource(for item: WebDAVItem) -> WebDAVResource? {
        guard canReviewFileRenames, serverChanges != .readOnly, !isIncomplete, observedFolder?.canCreateChildFile == true,
              WebDAVFolderIntent.supportsParent(folder.path), let row = items.first(where: { $0.id == item.id })?.resource,
              row.canRenameFile(on: folder.provider), WebDAVFolderIntent.validName(row.name),
              row.path.dropLast().elementsEqual(folder.path) else { return nil }
        return row
    }

    public func canDuplicateFile(_ item: WebDAVItem) -> Bool { duplicationResource(for: item) != nil }
    public func canDuplicateNextcloudFile(_ item: WebDAVItem) -> Bool { folder.provider == .nextcloud && canDuplicateFile(item) }

    public var canReviewNextcloudVersionLabels: Bool {
        folder.provider == .nextcloud && folder.isFiles && serverChanges == .qualifiedWrites
    }

    public func canLabelNextcloudVersions(of item: WebDAVItem) -> Bool {
        guard canReviewNextcloudVersionLabels, !isIncomplete, canBrowseVersions(of: item),
              let parent = observedFolder, parent.isIdentifiedUnsharedFolder,
              WebDAVFolderIntent.supportsParent(parent.path),
              let file = items.first(where: { $0.id == item.id })?.resource, file.canExportUnsharedFile,
              file.permissions?.contains("W") == true, file.path.dropLast().elementsEqual(parent.path) else { return false }
        return file.modifiedAt != nil
    }

    public func canRestoreEarlierNextcloudText(of item: WebDAVItem) -> Bool {
        guard folder.provider == .nextcloud, canCreateFileCopy, canBrowseVersions(of: item),
              let parent = observedFolder, parent.isIdentifiedUnsharedFolder, WebDAVFolderIntent.supportsParent(parent.path),
              let file = items.first(where: { $0.id == item.id })?.resource,
              file.path.dropLast().elementsEqual(parent.path), WebDAVFolderIntent.validName(file.name)
        else { return false }
        return file.canUpdateOriginal(on: .nextcloud) && file.modifiedAt != nil
    }

    public func canDuplicateNextcloudFolder(_ item: WebDAVItem) -> Bool {
        folder.provider == .nextcloud && canCreateFileCopy && canCreateFolder && downloadFolderResources(for: item) != nil
    }

    func duplicationResource(for item: WebDAVItem) -> WebDAVResource? {
        let scope: WebDAVUnsharedExport = canReceiveOwnCloudFileCopy ? .ownCloudServer : .classic
        let maximum = canReceiveOwnCloudFileCopy ? WebDAVSession.maximumOwnCloudDuplicateBytes : NextcloudUploadSource.maximumBytes
        guard canCreateFileCopy || canReceiveOwnCloudFileCopy, let row = items.first(where: { $0.id == item.id })?.resource,
              scope.admitsFile(row), row.canReadFile(upTo: maximum),
              row.path.dropLast().elementsEqual(folder.path) else { return nil }
        return row
    }

    public func canSetFavorite(_ item: WebDAVItem) -> Bool { favoriteResource(for: item) != nil }
    public var hasFavoriteActions: Bool { allowsFavorites && items.contains { $0.canSetFavorite } }

    public func canBrowseVersions(of item: WebDAVItem) -> Bool {
        folder.isFiles && (folder.provider != .ownCloudInfiniteScale || !isProjectSpace)
            && item.canBrowseVersions(on: folder.provider)
    }

    public func canReadNextcloudComments(of item: WebDAVItem) -> Bool { nextcloudFileReportSource(for: item) != nil }

    public func canReadNextcloudItemActivity(of item: WebDAVItem) -> Bool { nextcloudFileReportSource(for: item) != nil }

    public func canPostNextcloudComment(on item: WebDAVItem) -> Bool {
        serverChanges.allowsFolderAndFavoriteChanges(on: .nextcloud) && nextcloudFileReportSource(for: item) != nil
    }

    func nextcloudFileReportSource(for item: WebDAVItem) -> (parent: WebDAVResource, selected: WebDAVResource)? {
        guard folder.provider == .nextcloud, folder.isFiles, let parent = observedFolder,
              parent.isFolder, parent.path == folder.path, parent.path.count <= 32,
              parent.fileID != nil, parent.instanceFileID != nil,
              let row = items.first(where: { $0.id == item.id }), !row.metadataOnly, let selected = row.resource,
              !selected.isFolder, selected.etag?.isStrong == true, selected.byteCount != nil, selected.nextcloudBrowserFileID != nil,
              selected.path.dropLast().elementsEqual(parent.path) else { return nil }
        return (parent, selected)
    }

    public func canInspectOpenCloudSharing(of item: WebDAVItem) -> Bool { openCloudSharingResources(for: item) != nil }

    func openCloudSharingResources(for item: WebDAVItem) -> (parent: WebDAVResource, selected: WebDAVResource)? {
        guard folder.provider == .openCloud, folder.isFiles, !isProjectSpace,
              let parent = observedFolder, parent.path == folder.path, parent.isFolder,
              parent.path.count <= OpenCloudReportedSharing.maximumParentDepth,
              parent.spaceBrowserFileID != nil,
              let row = items.first(where: { $0.id == item.id }), !row.metadataOnly, let selected = row.resource,
              selected.spaceBrowserFileID != nil, selected.path.dropLast().elementsEqual(parent.path) else { return nil }
        return (parent, selected)
    }

    var allowsFavorites: Bool {
        serverChanges.allowsFolderAndFavoriteChanges(on: folder.provider) && (folder.isFiles || folder.isFavorites)
    }

    func favoriteResource(for item: WebDAVItem) -> WebDAVResource? {
        guard allowsFavorites,
              let row = items.first(where: { $0.id == item.id })?.resource, row.canSetFavorite else { return nil }
        return row
    }
    public var canCheckStorage: Bool {
        folder.isFiles && observedFolder?.isFolder == true && (folder.provider.usesStandardDAV || observedFolder?.fileID != nil)
    }
    public var canSearchNames: Bool {
        folder.provider == .nextcloud && folder.isFiles && observedFolder?.fileID != nil && observedFolder?.instanceFileID != nil
    }
    public var canSearchOwnCloudNames: Bool {
        folder.provider == .ownCloudServer && folder.isRoot && observedFolder?.isIdentifiedUnsharedFolder == true
    }
    public var canSearchSpaceNames: Bool {
        guard WebDAVClient.supportsSpaceNameSearch(on: folder.provider, project: isProjectSpace), folder.isRoot,
              let observedFolder, observedFolder.spaceBrowserFileID != nil else { return false }
        return !isProjectSpace || personalFolderScope?.admitsFolder(observedFolder) == true
    }
    public var canBrowseTags: Bool { canSearchNames && folder.isRoot }
    public func canEditTags(for item: WebDAVItem) -> Bool { tagResources(for: item.id) != nil }

    func tagResources(for itemID: UUID) -> (parent: WebDAVResource, file: WebDAVResource)? {
        guard folder.provider == .nextcloud, folder.isFiles, serverChanges.allowsFolderAndFavoriteChanges(on: .nextcloud),
              let parent = observedFolder, parent.isIdentifiedUnsharedFolder,
              let file = items.first(where: { $0.id == itemID })?.resource, file.canEditNextcloudTags,
              file.path.dropLast().elementsEqual(parent.path) else { return nil }
        return (parent, file)
    }
    public var canOpenFolderInNextcloud: Bool {
        folder.provider == .nextcloud && folder.isFiles && observedFolder?.nextcloudBrowserFileID != nil
    }

    public var canOpenNextcloudTrashInBrowser: Bool { folder.provider == .nextcloud && folder.isTrash }

    public func canShowInNextcloudTrash(_ item: WebDAVItem) -> Bool { nextcloudTrashLinkTarget(for: item) != nil }

    func nextcloudTrashLinkTarget(for item: WebDAVItem) -> NextcloudTrashEntry? {
        guard canOpenNextcloudTrashInBrowser, !isIncomplete,
              let target = items.first(where: { $0.id == item.id })?.trashed, let id = target.browserFileID,
              items.filter({ $0.trashed?.fileID == id }).count == 1 else { return nil }
        return target
    }

    @_spi(ApplicationOwnership) public func canCopyExistingPublicLink(for item: WebDAVItem) -> Bool {
        classicPublicLinkResource(for: item) != nil
    }

    func classicPublicLinkResource(for item: WebDAVItem) -> WebDAVResource? {
        guard folder.isFiles, let resource = items.first(where: { $0.id == item.id })?.resource,
              resource.path.dropLast().elementsEqual(folder.path), resource.publicLinkFileID(on: folder.provider) != nil
        else { return nil }
        return resource
    }

    public func canOpenPersonalSpaceLink(for item: WebDAVItem?) -> Bool {
        personalSpaceLinkResources(for: item) != nil
    }

    func personalSpaceLinkResources(for item: WebDAVItem?) -> (item: WebDAVResource, parent: WebDAVResource)? {
        guard folder.provider.usesPersonalSpace, folder.isFiles,
              let parent = observedFolder, parent.isFolder, parent.path == folder.path, parent.spaceBrowserFileID != nil
        else { return nil }
        let target: WebDAVResource
        if let item {
            guard let resource = items.first(where: { $0.id == item.id })?.resource, resource.spaceBrowserFileID != nil,
                  resource.path.dropLast().elementsEqual(parent.path) else { return nil }
            target = resource
        } else { target = parent }
        if isProjectSpace {
            guard let scope = personalFolderScope, scope.admitsFolder(parent),
                  target.isFolder ? scope.admitsFolder(target) : scope.admitsFile(target) else { return nil }
        }
        return (target, parent)
    }

    public func canOpenFolderInNewTab(_ item: WebDAVItem) -> Bool {
        separateFolder(for: item.id) != nil || searchResult(for: item.id) != nil || canOpenTrashFormerFolder(item)
    }

    public var canOpenCurrentFolderInNewTab: Bool {
        guard folder.isFiles, !isIncomplete, let observedFolder, observedFolder.isFolder,
              observedFolder.path == folder.path else { return false }
        if folder.provider.usesStandardDAV { return folder.path.count <= 8 }
        return observedFolder.fileID != nil && (!isProjectSpace || personalFolderScope?.admitsFolder(observedFolder) == true)
    }

    func matchesCurrentCollection(_ expected: WebDAVResource, _ observed: WebDAVResource) -> Bool {
        if folder.provider.usesStandardDAV { return expected.matchesCollectionPath(observed) && expected.etag == observed.etag }
        return expected.matchesFolder(observed)
    }

    public func permitsCurrentFolderTab(_ opened: Self) -> Bool {
        guard canOpenCurrentFolderInNewTab, opened.canOpenCurrentFolderInNewTab,
              opened.folder.connectionID != folder.connectionID, opened.reconnectIdentity == reconnectIdentity,
              opened.serverChanges == serverChanges, opened.personalFolderScope == personalFolderScope,
              let former = observedFolder, let current = opened.observedFolder else { return false }
        return matchesCurrentCollection(former, current)
    }

    public func canOpenTrashFormerFolder(_ item: WebDAVItem) -> Bool {
        classicFormerFolder(for: item.id) != nil || personalFormerFolder(for: item.id) != nil
    }

    func classicFormerFolder(for id: UUID) -> ClassicDAVFormerFolder? {
        guard folder.isTrash, !isIncomplete, let item = items.first(where: { $0.id == id }) else { return nil }
        switch folder.provider {
        case .nextcloud:
            guard let entry = item.trashed, let path = entry.formerParent,
                  entry.fileID != nil && entry.instanceID != nil else { return nil }
            return .nextcloud(entry, path: path)
        case .ownCloudServer:
            return item.ownCloudRestoreSource.map(ClassicDAVFormerFolder.ownCloud)
        default: return nil
        }
    }

    func personalFormerFolder(for item: UUID) -> (entry: WebDAVTrashSummary, path: [String])? {
        guard folder.provider.usesPersonalSpace, folder.isTrash, !isProjectSpace, !isIncomplete,
              let entry = items.first(where: { $0.id == item })?.trashSummary, let path = entry.formerParent else { return nil }
        return (entry, path)
    }

    var opensFolderTabReadOnly: Bool {
        folder.provider.usesPersonalSpace || folder.provider.usesStandardDAV || folder.isOwnCloudNameSearch
            || folder.provider.usesClassicFileAPIs && folder.isTrash
    }

    public func permitsFolderTab(_ opened: Self, for item: WebDAVItem, selecting selection: UUID?) -> Bool {
        guard opened.folder.isFiles, opened.folder.connectionID != folder.connectionID,
              opened.reconnectIdentity == reconnectIdentity,
              opened.serverChanges == (opensFolderTabReadOnly ? .readOnly : serverChanges) else { return false }
        if let former = classicFormerFolder(for: item.id) {
            return selection == nil && !opened.isIncomplete && opened.folder.path == former.path
                && opened.observedFolder?.isIdentifiedUnsharedFolder == true
        }
        if let former = personalFormerFolder(for: item.id) {
            return selection == nil && !opened.isIncomplete && opened.folder.path == former.path
                && opened.observedFolder.map { opened.personalFolderScope?.admitsFolder($0) == true } == true
        }
        if let result = searchResult(for: item.id) {
            do { return try opened.selection(forSearchResult: result) == selection }
            catch { return false }
        }
        guard let separate = separateFolder(for: item.id), let subject = opened.observedFolder else { return false }
        if folder.provider.usesStandardDAV {
            return selection == nil && !opened.isIncomplete && separate.child.matchesCollectionPath(subject) && separate.child.etag == subject.etag
        }
        if let scope = separate.scope, opened.personalFolderScope != scope || !scope.admitsFolder(subject) { return false }
        return selection == nil && separate.child.matchesFolder(subject)
    }

    public func permitsIncomingShareTab(_ opened: Self, for item: ClassicIncomingShares.Item, selecting selection: UUID?) -> Bool {
        guard canBrowseClassicIncomingShares, folder.provider == item.binding.provider, opened.folder.isFiles,
              opened.folder.connectionID != folder.connectionID,
              opened.reconnectIdentity == reconnectIdentity, opened.serverChanges == .readOnly else { return false }
        if item.isFolder {
            return selection == nil && opened.observedFolder.map(item.binding.matchesMount) == true
        }
        guard let selection, let row = opened.items.first(where: { $0.id == selection })?.resource else { return false }
        return opened.folder.path.elementsEqual(item.binding.path.dropLast()) && item.binding.matchesMount(row)
    }

    func searchResult(for itemID: UUID) -> WebDAVResource? {
        guard (folder.provider == .nextcloud && folder.isSearch || folder.isOwnCloudNameSearch), !isProjectSpace,
              let resource = items.first(where: { $0.id == itemID })?.resource,
              resource.fileID != nil, resource.instanceFileID != nil, resource.path.count > folder.path.count,
              resource.path.starts(with: folder.path) else { return nil }
        return resource
    }

    func selection(forSearchResult resource: WebDAVResource) throws -> UUID? {
        guard let subject = observedFolder, subject.fileID != nil, subject.instanceFileID != nil else { throw WebDAVFailure.changed }
        if resource.isFolder {
            guard resource.matchesFolder(subject) else { throw WebDAVFailure.changed }
            return nil
        }
        guard resource.path.dropLast().elementsEqual(subject.path),
              let item = items.first(where: {
                  guard let row = $0.resource else { return false }
                  return !row.isFolder && row.path == resource.path && row.fileID == resource.fileID && row.instanceFileID == resource.instanceFileID
              }) else { throw WebDAVFailure.changed }
        return item.id
    }

    func separateFolder(for itemID: UUID) -> (parent: WebDAVResource, child: WebDAVResource, scope: WebDAVUnsharedExport?)? {
        guard folder.isFiles, let parent = observedFolder, parent.isFolder,
              let row = items.first(where: { $0.id == itemID }), row.folder != nil,
              let child = row.resource, child.isFolder,
              child.path.dropLast().elementsEqual(parent.path) else { return nil }
        if folder.provider.usesStandardDAV {
            guard !isIncomplete, parent.path.count <= 8 else { return nil }
            return (parent, child, nil)
        }
        guard parent.fileID != nil, parent.instanceFileID != nil, child.fileID != nil, child.instanceFileID != nil else { return nil }
        let scope = personalFolderScope
        if folder.provider.usesPersonalSpace {
            guard let scope, scope.admitsFolder(parent), scope.admitsFolder(child), WebDAVFolderIntent.supportsParent(child.path) else { return nil }
        }
        return (parent, child, scope)
    }

    public func survivingSelection(_ selection: Set<UUID>, from previous: Self) -> Set<UUID> {
        guard !selection.isEmpty, folder == previous.folder, folder.isFiles, !folder.provider.usesStandardDAV,
              let parent = observedFolder, parent.instanceFileID != nil,
              let earlier = previous.observedFolder, parent.matchesFolder(earlier) else { return [] }
        let identities = Set(previous.items.compactMap { selection.contains($0.id) ? RowIdentity($0) : nil })
        return Set(items.compactMap { item in
            guard let identity = RowIdentity(item), identities.contains(identity) else { return nil }
            return item.id
        })
    }

    public func canCopyToOneDrive(_ item: WebDAVItem) -> Bool {
        copyResources(for: item, upTo: OneDriveUploadSelection.maximumBytes) != nil
    }

    @_spi(ApplicationOwnership)
    public func canCopyFolderToOneDrive(_ item: WebDAVItem) -> Bool {
        folder.provider == .nextcloud && downloadFolderResources(for: item) != nil
    }

    public func canCopyToAmazonS3(_ item: WebDAVItem) -> Bool {
        folder.provider == .nextcloud && copyResources(for: item, upTo: S3UploadSource.maximumBytes) != nil
    }

    public func canCopyToDropbox(_ item: WebDAVItem) -> Bool {
        folder.provider == .nextcloud && copyResources(for: item, upTo: DropboxUploadSelection.maximumBytes) != nil
    }

    @_spi(ApplicationOwnership)
    public func canCopyFolderToDropbox(_ item: WebDAVItem) -> Bool {
        folder.provider == .nextcloud && downloadFolderResources(for: item) != nil
    }

    @_spi(ApplicationOwnership)
    public func canCopyFolderToGoogleDrive(_ item: WebDAVItem) -> Bool {
        folder.provider == .nextcloud && downloadFolderResources(for: item) != nil
    }

    public func canCopyToNextcloudFolder(_ item: WebDAVItem, destination: WebDAVFolderPage) -> Bool {
        guard folder.provider == .nextcloud, destination.canCreateFileCopy, reconnectIdentity == destination.reconnectIdentity,
              folder.connectionID != destination.folder.connectionID, folder.path != destination.folder.path,
              let source = copyResources(for: item, upTo: NextcloudUploadSource.maximumSingleFileBytes),
              let target = destination.observedFolder else { return false }
        return source.parent.fileID != target.fileID && source.parent.instanceFileID != target.instanceFileID
    }

    public func canCopyToOwnCloudFolder(_ item: WebDAVItem, destination: WebDAVFolderPage) -> Bool {
        ownCloudPaneCopyResources(for: item, to: destination) != nil
    }

    func ownCloudPaneCopyResources(for item: WebDAVItem, to destination: WebDAVFolderPage)
        -> (parent: WebDAVResource, file: WebDAVResource)? {
        let scope = WebDAVUnsharedExport.ownCloudServer
        guard folder.provider == .ownCloudServer, folder.isFiles, !isIncomplete, destination.canReceiveOwnCloudFileCopy,
              reconnectIdentity == destination.reconnectIdentity,
              folder.connectionID != destination.folder.connectionID, folder.path != destination.folder.path,
              let parent = observedFolder, scope.admitsFolder(parent), let target = destination.observedFolder,
              parent.fileID != target.fileID, parent.instanceFileID != target.instanceFileID,
              let file = items.first(where: { $0.id == item.id })?.resource,
              file.path.dropLast().elementsEqual(parent.path), scope.admitsFile(file),
              file.canReadFile(upTo: WebDAVSession.maximumOwnCloudDuplicateBytes), file.etag?.isStrong == true else { return nil }
        return (parent, file)
    }

    public func canCopyFolderToNextcloudFolder(_ item: WebDAVItem, destination: WebDAVFolderPage) -> Bool {
        guard folder.provider == .nextcloud, destination.canCreateFolder, destination.canCreateFileCopy,
              reconnectIdentity == destination.reconnectIdentity, folder.connectionID != destination.folder.connectionID,
              let source = downloadFolderResources(for: item)?.folder, let target = destination.observedFolder,
              source.fileID != target.fileID, source.instanceFileID != target.instanceFileID else { return false }
        return !target.path.map { Data($0.utf8) }.starts(with: source.path.map { Data($0.utf8) })
    }

    public func canMoveToNextcloudFolder(_ item: WebDAVItem, destination: WebDAVFolderPage) -> Bool {
        folder.provider == .nextcloud && canMoveFile(item, to: destination)
    }

    public var canReceiveMovedFile: Bool {
        switch folder.provider {
        case .nextcloud: canCreateFileCopy
        case .ownCloudServer: canReceiveOwnCloudFileCopy
        default: false
        }
    }

    public func canMoveFile(_ item: WebDAVItem, to destination: WebDAVFolderPage) -> Bool {
        moveSource(for: item, to: destination) != nil
    }

    func moveSource(for item: WebDAVItem, to destination: WebDAVFolderPage)
        -> (original: WebDAVResource, target: WebDAVResource, file: WebDAVResource)? {
        guard folder.provider.usesClassicFileAPIs, folder.isFiles, serverChanges != .readOnly, !isIncomplete,
              canReviewFileRenames, destination.canReceiveMovedFile, reconnectIdentity == destination.reconnectIdentity,
              folder.connectionID != destination.folder.connectionID, folder.path != destination.folder.path,
              let original = observedFolder, original.isIdentifiedUnsharedFolder,
              let target = destination.observedFolder, original.fileID != target.fileID, original.instanceFileID != target.instanceFileID,
              let file = items.first(where: { $0.id == item.id })?.resource, file.canMoveFile(on: folder.provider),
              file.path.dropLast().elementsEqual(original.path), WebDAVFolderIntent.validName(file.name) else { return nil }
        return (original, target, file)
    }

    public func canCopyTrashToNextcloudFolder(_ item: WebDAVItem, destination: WebDAVFolderPage) -> Bool {
        folder.provider == .nextcloud && folder.isTrash && destination.canCreateFileCopy
            && reconnectIdentity == destination.reconnectIdentity && folder.connectionID != destination.folder.connectionID
            && items.contains { $0.id == item.id && $0.trashed?.canDownloadCopy == true }
    }

    public func canCopyTrashToFormerFolder(_ item: WebDAVItem) -> Bool {
        guard folder.provider == .nextcloud, folder.isTrash, serverChanges != .readOnly,
              let selected = items.first(where: { $0.id == item.id })?.trashed else { return false }
        return selected.canDownloadCopy && selected.formerParent != nil
    }

    public func canCopyEarlierVersionOnServer(of item: WebDAVItem) -> Bool {
        earlierVersionCopyScope(itemID: item.id) != nil
    }

    public func canDraftEarlierVersion(of item: WebDAVItem) -> Bool {
        if folder.provider == .nextcloud { return canDuplicateNextcloudFile(item) }
        guard canReceiveOwnCloudFileCopy,
              let file = earlierVersionSource(itemID: item.id, scope: .ownCloudServer) else { return false }
        return file.canReadOriginal(on: .ownCloudServer)
    }

    func earlierVersionCopyScope(itemID: UUID) -> WebDAVUnsharedExport? {
        let scope: WebDAVUnsharedExport
        switch folder.provider {
        case .nextcloud where canCreateFileCopy: scope = .classic
        case .ownCloudServer where canUploadOwnCloudFile: scope = .ownCloudServer
        default: return nil
        }
        return earlierVersionSource(itemID: itemID, scope: scope) == nil ? nil : scope
    }

    func earlierVersionSource(itemID: UUID, scope: WebDAVUnsharedExport) -> WebDAVResource? {
        guard let parent = observedFolder, scope.admitsFolder(parent),
              let file = items.first(where: { $0.id == itemID })?.resource, scope.admitsFile(file),
              file.canBrowseVersions(on: scope.provider), file.path.dropLast().elementsEqual(parent.path)
        else { return nil }
        return file
    }

    func copyResources(for item: WebDAVItem, upTo limit: Int) -> (parent: WebDAVResource, file: WebDAVResource)? {
        guard folder.provider.usesClassicFileAPIs, folder.isFiles, !isIncomplete,
              let parent = observedFolder, parent.isIdentifiedUnsharedFolder,
              let file = items.first(where: { $0.id == item.id })?.resource,
              file.path.dropLast().elementsEqual(parent.path), file.canExportUnsharedFile,
              file.canReadFile(upTo: limit), (file.byteCount ?? 0) > 0 else { return nil }
        return (parent, file)
    }

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

/// The displayed revision and its containing folder stay with a checked DAV read.
@_spi(ApplicationOwnership)
public struct WebDAVCopySource: Sendable, CustomReflectable {
    let session: WebDAVSession
    let page: WebDAVFolderPage
    let item: WebDAVItem
    let byteCount: Int

    var provider: WebDAVProvider { page.folder.provider }
    var providerName: String { page.folder.provider.name }
    public var requiresNextcloudCopyStaging: Bool { provider == .nextcloud && byteCount > NextcloudUploadSource.maximumBytes }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    func read() async throws -> Data { try await session.readConnectedCopy(self) }
    func revalidate() async throws { try await session.checkConnectedCopy(self) }
}

/// A checked classic ownCloud row tied to one receiving pane page.
@_spi(ApplicationOwnership)
public struct OwnCloudPaneCopySource: Sendable, CustomReflectable {
    let session: WebDAVSession
    let page: WebDAVFolderPage
    let item: WebDAVItem
    let destination: UUID
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// A selected Trash record with read authority for one recoverable file.
@_spi(ApplicationOwnership)
public struct NextcloudTrashCopySource: Sendable, CustomReflectable {
    let session: WebDAVSession
    let page: WebDAVFolderPage
    let item: WebDAVItem
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct NextcloudTrashFormerFolder: Sendable, CustomReflectable {
    let pageID: UUID
    let entry: NextcloudTrashEntry
    let folder: WebDAVFolderPage
    let ancestors: [WebDAVResource]

    public var pathNames: [String] { folder.path.map(\.name) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// A checked WebDAV revision behind a local editor draft.
@_spi(ApplicationOwnership)
public struct WebDAVEditorDraft: Sendable, CustomReflectable {
    let folder: WebDAVFolderLocation
    let parent: WebDAVResource
    let file: WebDAVResource
    let digest: Data
    let allowsOriginalSave: Bool
    let standardRoot: StandardWebDAVRootWitness?
    public var name: String { file.name }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    init(folder: WebDAVFolderLocation, parent: WebDAVResource, file: WebDAVResource, digest: Data,
                     allowsOriginalSave: Bool = true, standardRoot: StandardWebDAVRootWitness? = nil) {
        self.folder = folder
        self.parent = parent
        self.file = file
        self.digest = digest
        self.allowsOriginalSave = allowsOriginalSave
        self.standardRoot = standardRoot
    }

    public func showsOriginal(in page: WebDAVFolderPage) -> Bool {
        if let standardRoot {
            return page.folder == folder && page.canCreateStandardRootFile && page.standardRootFolder == standardRoot
                && page.items.contains { item in
                    item.resource.map { file.matchesFileVersion($0, binding: .pathAndStrongTag) } == true
                }
        }
        return showsParent(in: page)
            && page.items.contains { $0.resource.map { file.matchesFileVersion($0) && $0.canReadOriginal(on: folder.provider) } == true }
    }

    public func showsCurrentOriginal(in page: WebDAVFolderPage) -> Bool {
        if standardRoot != nil { return showsOriginal(in: page) }
        return showsParent(in: page) && page.items.contains { $0.resource.map(admitsCurrentRevision) == true }
    }

    public func canReviewOriginalSave(in page: WebDAVFolderPage) -> Bool {
        allowsOriginalSave && (page.canCreateFileCopy || page.canReceiveOwnCloudFileCopy || page.allowsOpenCloudOriginalSave)
            && showsOriginal(in: page)
            && file.canUpdateOriginal(on: folder.provider) && WebDAVFolderIntent.validName(file.name)
    }

    func readOriginal(using client: WebDAVClient) async throws -> Data {
        if let standardRoot {
            let bytes = try await client.readStandardRootDraft(file, at: standardRoot)
            guard Data(SHA256.hash(data: bytes)) == digest else { throw WebDAVFailure.changed }
            return bytes
        }
        try await checkParent(using: client, writable: true)
        let scope: WebDAVUnsharedExport = folder.provider == .ownCloudServer ? .ownCloudServer : .classic
        let body = try await client.readFile(file, upTo: WebDAVSession.maximumTextBytes, unsharedExport: scope)
        guard Data(SHA256.hash(data: body)) == digest else { throw WebDAVFailure.changed }
        if scope == .ownCloudServer {
            let current = try await observe(file.path, isFolder: false, using: client)
            guard current.canReadOriginal(on: .ownCloudServer), file.matchesFileVersion(current) else {
                throw WebDAVFailure.changed
            }
        }
        try await checkParent(using: client, writable: true)
        return body
    }

    func readCurrentOriginal(using client: WebDAVClient) async throws -> Data {
        if standardRoot != nil { return try await readOriginal(using: client) }
        try await checkParent(using: client, writable: false)
        let current = try await observe(file.path, isFolder: false, using: client)
        guard admitsCurrentRevision(current) else { throw WebDAVFailure.changed }
        if folder.provider == .openCloud { return try await OpenCloudOriginalSave.readDraft(current, in: parent, using: client) }
        let body = try await client.readFile(current, upTo: WebDAVSession.maximumTextBytes,
            unsharedExport: folder.provider == .ownCloudServer ? .ownCloudServer : .classic)
        try await checkParent(using: client, writable: false)
        return body
    }

    func showsParent(in page: WebDAVFolderPage) -> Bool {
        page.folder == folder && page.observedFolder.map { parent.matchesFolder($0) && $0.isIdentifiedUnsharedFolder } == true
    }

    func admitsCurrentRevision(_ current: WebDAVResource) -> Bool {
        current.canReadOriginal(on: folder.provider)
            && current.path == file.path && current.fileID == file.fileID && current.instanceFileID == file.instanceFileID
    }

    func checkParent(using client: WebDAVClient, writable: Bool) async throws {
        let observed = try await observe(parent.path, isFolder: true, using: client)
        guard parent.matchesFolder(observed), observed.isIdentifiedUnsharedFolder,
              !writable || observed.canCreateChildFile else { throw WebDAVFailure.changed }
    }

    func observe(_ path: [String], isFolder: Bool, using client: WebDAVClient) async throws -> WebDAVResource {
        if folder.provider == .ownCloudServer {
            guard let resource = try await client.inspectOwnedClassicResource(path, folder: isFolder, on: .ownCloudServer) else {
                throw WebDAVFailure.changed
            }
            return resource
        }
        return try await client.inspect(path, collection: isFolder)
    }
}

@_spi(ApplicationOwnership)
public struct WebDAVStorageStatus: Sendable, Equatable {
    public enum Availability: Sendable, Equatable {
        case bytes(Int64), unlimited, uncomputed, unknown
    }

    public let available: Availability
    public let usedBytes: Int64?

    init(available: Int64?, usedBytes: Int64?, provider: WebDAVProvider) {
        let value: Availability
        if let available, available >= 0 { value = .bytes(available) }
        else if provider == .nextcloud, available == -3 { value = .unlimited }
        else if provider == .nextcloud, available == -1 { value = .uncomputed }
        else { value = .unknown }
        self.available = value
        self.usedBytes = usedBytes
    }
}

@_spi(ApplicationOwnership)
public enum WebDAVFavoriteOutcome: Sendable, Equatable { case updated, changed, needsRefresh }

