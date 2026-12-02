import CryptoKit
import ExplorerCore
import FileOperations
import Foundation

fileprivate enum ClassicDAVFormerFolder: Sendable {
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
    private let versionBinding: WebDAVFileVersionBinding
    fileprivate let trashed: NextcloudTrashEntry?
    fileprivate let trashSummary: WebDAVTrashSummary?
    fileprivate let metadataOnly: Bool
    private let allowsFileDownloads: Bool
    private let allowsDownloadStaging: Bool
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
    fileprivate var ownCloudRestoreSource: OwnCloudTrashFile? { trashSummary?.ownCloudRestore }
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
        fileprivate let tag: NextcloudTag
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }
    public let tags: [Entry]
    public let isIncomplete: Bool
    fileprivate let page: UUID
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct NextcloudFileTagReview: Sendable, CustomReflectable {
    public struct Entry: Identifiable, Sendable, CustomReflectable {
        public let id: UUID
        public let isAssigned: Bool
        public var name: String { tag.name }
        fileprivate let tag: NextcloudTag
        public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
    }

    public let fileName: String
    public let tags: [Entry]
    fileprivate let offer: UUID
    fileprivate let page: UUID
    fileprivate let item: UUID
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum NextcloudTagChangeOutcome: Sendable, Equatable { case updated, changed, needsRefresh }

@_spi(ApplicationOwnership)
public enum WebDAVServerChanges: Equatable, Sendable {
    case readOnly, previewCheckedChanges, qualifiedWrites

    fileprivate func allowsFolderAndFavoriteChanges(on provider: WebDAVProvider) -> Bool {
        provider.usesClassicFileAPIs && (self == .qualifiedWrites || self == .previewCheckedChanges && provider == .nextcloud)
    }

    fileprivate func allowsFolderCreation(on provider: WebDAVProvider) -> Bool {
        allowsFolderAndFavoriteChanges(on: provider) || (self == .previewCheckedChanges && provider == .ownCloudServer)
    }

    fileprivate func allowsPersonalFolderCreation(on provider: WebDAVProvider, depth: Int) -> Bool {
        self != .readOnly && provider.usesPersonalSpace && (depth == 0 || provider == .ownCloudInfiniteScale
            || provider == .openCloud && self == .qualifiedWrites && depth == 1)
    }
}

@_spi(ApplicationOwnership)
public struct WebDAVFolderPage: Identifiable, Sendable, CustomReflectable {
    private struct RowIdentity: Hashable {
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

    fileprivate func ownCloudRestoreSource(for item: WebDAVItem) -> OwnCloudTrashFile? {
        guard offersOwnCloudTrashRestore else { return nil }
        return items.first(where: { $0.id == item.id })?.ownCloudRestoreSource
    }
    fileprivate var allowsPersonalFolderCreation: Bool {
        folder.isFiles && !isProjectSpace && serverChanges.allowsPersonalFolderCreation(on: folder.provider, depth: folder.path.count)
    }

    public var allowsFolderChanges: Bool {
        allowsPersonalFolderCreation || serverChanges.allowsFolderCreation(on: folder.provider)
    }

    public var canCreateFolder: Bool {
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
    public var allowsOwnCloudUploads: Bool {
        folder.provider == .ownCloudServer && folder.isFiles && serverChanges != .readOnly
    }
    public var canUploadOwnCloudFile: Bool {
        allowsOwnCloudUploads && !isIncomplete && observedFolder?.canCreateChildFile == true
            && WebDAVFolderIntent.supportsParent(folder.path)
    }
    public var canUploadOwnCloudFolder: Bool {
        canUploadOwnCloudFile && canCreateFolder && observedFolder?.isIdentifiedUnsharedFolder == true
    }
    fileprivate var allowsOpenCloudOriginalSave: Bool {
        guard folder.provider == .openCloud, folder.isRoot, !isProjectSpace, !isIncomplete,
              serverChanges == .qualifiedWrites, case .space(.openCloud, _, _)? = personalFolderScope,
              let observedFolder else { return false }
        return personalFolderScope?.admitsFolder(observedFolder) == true
    }
    public var allowsOriginalSaveActivity: Bool { allowsFileCopies || allowsOwnCloudUploads || allowsOpenCloudOriginalSave }
    public var canCreateEmptyTextFile: Bool { canCreateFileCopy || canUploadOwnCloudFile }
    public var canReviewFileCopies: Bool { allowsFileCopies || folder.provider == .ownCloudServer && folder.isFiles }
    fileprivate var allowsOwnCloudDuplicate: Bool {
        folder.provider == .ownCloudServer && folder.isFiles && serverChanges != .readOnly && !isIncomplete
            && observedFolder?.canCreateChildFile == true && WebDAVFolderIntent.supportsParent(folder.path)
    }
    public var canReviewFileRenames: Bool { allowsFileCopies || folder.provider == .ownCloudServer && folder.isFiles }

    public func canRenameNextcloudFile(_ item: WebDAVItem) -> Bool {
        folder.provider == .nextcloud && canRenameFile(item)
    }

    public func canRenameFile(_ item: WebDAVItem) -> Bool { renameResource(for: item) != nil }

    fileprivate func renameResource(for item: WebDAVItem) -> WebDAVResource? {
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

    fileprivate func duplicationResource(for item: WebDAVItem) -> WebDAVResource? {
        let scope: WebDAVUnsharedExport = allowsOwnCloudDuplicate ? .ownCloudServer : .classic
        let maximum = allowsOwnCloudDuplicate ? WebDAVSession.maximumOwnCloudDuplicateBytes : NextcloudUploadSource.maximumBytes
        guard canCreateFileCopy || allowsOwnCloudDuplicate, let row = items.first(where: { $0.id == item.id })?.resource,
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

    fileprivate func nextcloudFileReportSource(for item: WebDAVItem) -> (parent: WebDAVResource, selected: WebDAVResource)? {
        guard folder.provider == .nextcloud, folder.isFiles, let parent = observedFolder,
              parent.isFolder, parent.path == folder.path, parent.path.count <= 32,
              parent.fileID != nil, parent.instanceFileID != nil,
              let row = items.first(where: { $0.id == item.id }), !row.metadataOnly, let selected = row.resource,
              !selected.isFolder, selected.etag?.isStrong == true, selected.byteCount != nil, selected.nextcloudBrowserFileID != nil,
              selected.path.dropLast().elementsEqual(parent.path) else { return nil }
        return (parent, selected)
    }

    public func canInspectOpenCloudSharing(of item: WebDAVItem) -> Bool { openCloudSharingResources(for: item) != nil }

    fileprivate func openCloudSharingResources(for item: WebDAVItem) -> (parent: WebDAVResource, selected: WebDAVResource)? {
        guard folder.provider == .openCloud, folder.isFiles, !isProjectSpace,
              let parent = observedFolder, parent.path == folder.path, parent.isFolder,
              parent.path.count <= OpenCloudReportedSharing.maximumParentDepth,
              parent.spaceBrowserFileID != nil,
              let row = items.first(where: { $0.id == item.id }), !row.metadataOnly, let selected = row.resource,
              selected.spaceBrowserFileID != nil, selected.path.dropLast().elementsEqual(parent.path) else { return nil }
        return (parent, selected)
    }

    private var allowsFavorites: Bool {
        serverChanges.allowsFolderAndFavoriteChanges(on: folder.provider) && (folder.isFiles || folder.isFavorites)
    }

    fileprivate func favoriteResource(for item: WebDAVItem) -> WebDAVResource? {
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

    fileprivate func tagResources(for itemID: UUID) -> (parent: WebDAVResource, file: WebDAVResource)? {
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

    fileprivate func nextcloudTrashLinkTarget(for item: WebDAVItem) -> NextcloudTrashEntry? {
        guard canOpenNextcloudTrashInBrowser, !isIncomplete,
              let target = items.first(where: { $0.id == item.id })?.trashed, let id = target.browserFileID,
              items.filter({ $0.trashed?.fileID == id }).count == 1 else { return nil }
        return target
    }

    @_spi(ApplicationOwnership) public func canCopyExistingPublicLink(for item: WebDAVItem) -> Bool {
        classicPublicLinkResource(for: item) != nil
    }

    fileprivate func classicPublicLinkResource(for item: WebDAVItem) -> WebDAVResource? {
        guard folder.isFiles, let resource = items.first(where: { $0.id == item.id })?.resource,
              resource.path.dropLast().elementsEqual(folder.path), resource.publicLinkFileID(on: folder.provider) != nil
        else { return nil }
        return resource
    }

    public func canOpenPersonalSpaceLink(for item: WebDAVItem?) -> Bool {
        personalSpaceLinkResources(for: item) != nil
    }

    fileprivate func personalSpaceLinkResources(for item: WebDAVItem?) -> (item: WebDAVResource, parent: WebDAVResource)? {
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

    fileprivate func matchesCurrentCollection(_ expected: WebDAVResource, _ observed: WebDAVResource) -> Bool {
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

    fileprivate func classicFormerFolder(for id: UUID) -> ClassicDAVFormerFolder? {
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

    fileprivate func personalFormerFolder(for item: UUID) -> (entry: WebDAVTrashSummary, path: [String])? {
        guard folder.provider.usesPersonalSpace, folder.isTrash, !isProjectSpace, !isIncomplete,
              let entry = items.first(where: { $0.id == item })?.trashSummary, let path = entry.formerParent else { return nil }
        return (entry, path)
    }

    fileprivate var opensFolderTabReadOnly: Bool {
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

    fileprivate func searchResult(for itemID: UUID) -> WebDAVResource? {
        guard (folder.provider == .nextcloud && folder.isSearch || folder.isOwnCloudNameSearch), !isProjectSpace,
              let resource = items.first(where: { $0.id == itemID })?.resource,
              resource.fileID != nil, resource.instanceFileID != nil, resource.path.count > folder.path.count,
              resource.path.starts(with: folder.path) else { return nil }
        return resource
    }

    fileprivate func selection(forSearchResult resource: WebDAVResource) throws -> UUID? {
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

    fileprivate func separateFolder(for itemID: UUID) -> (parent: WebDAVResource, child: WebDAVResource, scope: WebDAVUnsharedExport?)? {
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

    fileprivate func ownCloudPaneCopyResources(for item: WebDAVItem, to destination: WebDAVFolderPage)
        -> (parent: WebDAVResource, file: WebDAVResource)? {
        let scope = WebDAVUnsharedExport.ownCloudServer
        guard folder.provider == .ownCloudServer, folder.isFiles, !isIncomplete, destination.canUploadOwnCloudFile,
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
        case .ownCloudServer: canUploadOwnCloudFile
        default: false
        }
    }

    public func canMoveFile(_ item: WebDAVItem, to destination: WebDAVFolderPage) -> Bool {
        moveSource(for: item, to: destination) != nil
    }

    fileprivate func moveSource(for item: WebDAVItem, to destination: WebDAVFolderPage)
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
        guard folder.provider == .ownCloudServer, canCopyEarlierVersionOnServer(of: item),
              let file = items.first(where: { $0.id == item.id })?.resource else { return false }
        return file.canReadOriginal(on: .ownCloudServer)
    }

    fileprivate func earlierVersionCopyScope(itemID: UUID) -> WebDAVUnsharedExport? {
        let scope: WebDAVUnsharedExport
        switch folder.provider {
        case .nextcloud where canCreateFileCopy: scope = .classic
        case .ownCloudServer where canUploadOwnCloudFile: scope = .ownCloudServer
        default: return nil
        }
        guard let parent = observedFolder, scope.admitsFolder(parent),
              let file = items.first(where: { $0.id == itemID })?.resource, scope.admitsFile(file),
              file.canBrowseVersions(on: scope.provider), file.path.dropLast().elementsEqual(parent.path)
        else { return nil }
        return scope
    }

    fileprivate func copyResources(for item: WebDAVItem, upTo limit: Int) -> (parent: WebDAVResource, file: WebDAVResource)? {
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
    fileprivate let session: WebDAVSession
    fileprivate let page: WebDAVFolderPage
    fileprivate let item: WebDAVItem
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
    fileprivate let session: WebDAVSession
    fileprivate let page: WebDAVFolderPage
    fileprivate let item: WebDAVItem
    fileprivate let destination: UUID
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// A selected Trash record with read authority for one recoverable file.
@_spi(ApplicationOwnership)
public struct NextcloudTrashCopySource: Sendable, CustomReflectable {
    fileprivate let session: WebDAVSession
    fileprivate let page: WebDAVFolderPage
    fileprivate let item: WebDAVItem
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct NextcloudTrashFormerFolder: Sendable, CustomReflectable {
    fileprivate let pageID: UUID
    fileprivate let entry: NextcloudTrashEntry
    fileprivate let folder: WebDAVFolderPage
    fileprivate let ancestors: [WebDAVResource]

    public var pathNames: [String] { folder.path.map(\.name) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// A checked classic WebDAV revision behind a local editor draft.
@_spi(ApplicationOwnership)
public struct WebDAVEditorDraft: Sendable, CustomReflectable {
    fileprivate let folder: WebDAVFolderLocation
    fileprivate let parent: WebDAVResource
    fileprivate let file: WebDAVResource
    fileprivate let digest: Data
    private let allowsOriginalSave: Bool
    public var name: String { file.name }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    fileprivate init(folder: WebDAVFolderLocation, parent: WebDAVResource, file: WebDAVResource, digest: Data,
                     allowsOriginalSave: Bool = true) {
        self.folder = folder
        self.parent = parent
        self.file = file
        self.digest = digest
        self.allowsOriginalSave = allowsOriginalSave
    }

    public func showsOriginal(in page: WebDAVFolderPage) -> Bool {
        showsParent(in: page)
            && page.items.contains { $0.resource.map { file.matchesFileVersion($0) && $0.canReadOriginal(on: folder.provider) } == true }
    }

    public func showsCurrentOriginal(in page: WebDAVFolderPage) -> Bool {
        showsParent(in: page) && page.items.contains { $0.resource.map(admitsCurrentRevision) == true }
    }

    public func canReviewOriginalSave(in page: WebDAVFolderPage) -> Bool {
        allowsOriginalSave && (page.canCreateFileCopy || page.canUploadOwnCloudFile || page.allowsOpenCloudOriginalSave)
            && showsOriginal(in: page)
            && file.canUpdateOriginal(on: folder.provider) && WebDAVFolderIntent.validName(file.name)
    }

    fileprivate func readOriginal(using client: WebDAVClient) async throws -> Data {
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

    fileprivate func readCurrentOriginal(using client: WebDAVClient) async throws -> Data {
        try await checkParent(using: client, writable: false)
        let current = try await observe(file.path, isFolder: false, using: client)
        guard admitsCurrentRevision(current) else { throw WebDAVFailure.changed }
        if folder.provider == .openCloud { return try await OpenCloudOriginalSave.readDraft(current, in: parent, using: client) }
        let body = try await client.readFile(current, upTo: WebDAVSession.maximumTextBytes,
            unsharedExport: folder.provider == .ownCloudServer ? .ownCloudServer : .classic)
        try await checkParent(using: client, writable: false)
        return body
    }

    private func showsParent(in page: WebDAVFolderPage) -> Bool {
        page.folder == folder && page.observedFolder.map { parent.matchesFolder($0) && $0.isIdentifiedUnsharedFolder } == true
    }

    private func admitsCurrentRevision(_ current: WebDAVResource) -> Bool {
        current.canReadOriginal(on: folder.provider)
            && current.path == file.path && current.fileID == file.fileID && current.instanceFileID == file.instanceFileID
    }

    private func checkParent(using client: WebDAVClient, writable: Bool) async throws {
        let observed = try await observe(parent.path, isFolder: true, using: client)
        guard parent.matchesFolder(observed), observed.isIdentifiedUnsharedFolder,
              !writable || observed.canCreateChildFile else { throw WebDAVFailure.changed }
    }

    private func observe(_ path: [String], isFolder: Bool, using client: WebDAVClient) async throws -> WebDAVResource {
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

/// Admission, credentials and the checked listing belong to one session.
/// The browser receives only folder handles and listing metadata.
@_spi(ApplicationOwnership)
public actor WebDAVSession {
    public static let maximumDownloadBytes = CloudDownloadProducer.maximumBufferedBytes
    public static let maximumStagedDownloadBytes = 64 << 20
    static let maximumSelectedFileDownloadBytes = 256 << 20
    public static let maximumNextcloudDownloadBytes = maximumStagedDownloadBytes
    static let maximumNextcloudTrashCopyBytes = 4 << 20
    public static let maximumOwnCloudDuplicateBytes = 4 << 20
    public static let maximumOwnCloudUploadBytes = 4 << 20
    public static let maximumOwnCloudSingleUploadBytes = NextcloudUploadSource.maximumSingleFileBytes
    public static let maximumTextBytes = 64 << 10

    public static func acceptsFolderName(_ name: String) -> Bool { WebDAVFolderIntent.validName(name) }
    public static func acceptsFilenameQuery(_ query: String) -> Bool { WebDAVClient.filenameQuery(query) != nil }
    public static func acceptsSpaceFilenameQuery(_ query: String) -> Bool { WebDAVClient.spaceFilenameQuery(query) != nil }

    private struct Connection: Sendable {
        let id: UUID
        let provider: WebDAVProvider
        let dav: WebDAVClient
        let serverChanges: WebDAVServerChanges
        let project: PersonalSpaceProjectRoute?

        var reconnectIdentity: WebDAVReconnectIdentity {
            .init(server: dav.server, provider: provider, account: dav.userID, personalSpace: dav.personalSpaceBinding,
                  isProjectSpace: project != nil)
        }

        var stagedDownloadScope: WebDAVUnsharedExport? {
            project == nil ? dav.stagedDownloadScope(for: provider) : nil
        }

        var fileDownloadScope: WebDAVUnsharedExport? {
            if let project { return dav.projectDownloadScope(for: provider, route: project) }
            return stagedDownloadScope
        }

        var folderReadScope: WebDAVFolderReadScope? {
            if project != nil { return fileDownloadScope.map(WebDAVFolderReadScope.unshared) }
            if provider.usesStandardDAV && dav.fileVersionBinding == .pathAndStrongTag { return .standard }
            return dav.folderDownloadScope(for: provider).map(WebDAVFolderReadScope.unshared)
        }

        func canStageFolderRead(_ scope: WebDAVFolderReadScope) -> Bool {
            scope == .standard || fileDownloadScope.map(WebDAVFolderReadScope.unshared) == scope
        }

        func folder(at path: [String]) -> WebDAVFolderLocation {
            let name = path.last?.removingPercentEncoding ?? project?.name ?? provider.name
            return .init(connectionID: id, provider: provider, path: path, name: name)
        }

        var favorites: WebDAVFolderLocation {
            .init(connectionID: id, provider: provider, path: [], name: "Favorites", section: .favorites)
        }

        var trash: WebDAVFolderLocation {
            .init(connectionID: id, provider: provider, path: [], name: "Trash", section: .trash)
        }

        func page(for listing: WebDAVListing, collection: WebDAVFolderLocation? = nil,
                  savedNickname: String? = nil) -> WebDAVFolderPage {
            let path = listing.subject.path
            var parents = (0...path.count).map { folder(at: Array(path.prefix($0))) }
            if let collection { parents.append(collection) }
            let scope = collection == nil && !listing.isIncomplete ? fileDownloadScope : nil
            let allowsStaging = scope?.admitsFolder(listing.subject) == true
            let allowsPathBasedStaging = provider.usesStandardDAV && dav.fileVersionBinding == .pathAndStrongTag
                && collection == nil && !listing.isIncomplete
            let items = listing.children.map { row in
                WebDAVItem(row, location: row.isFolder && collection?.isSpaceNameSearch != true
                    && collection?.isOwnCloudNameSearch != true ? folder(at: row.path) : nil,
                    versionBinding: dav.fileVersionBinding, metadataOnly: collection?.isMetadataSearch == true,
                    allowsFileDownloads: project == nil || allowsStaging && scope?.admitsFile(row) == true
                        && row.path.dropLast().elementsEqual(path),
                    allowsDownloadStaging: (allowsPathBasedStaging || allowsStaging && scope?.admitsFile(row) == true)
                        && row.path.dropLast().elementsEqual(path))
            }
            let permitsFolderChanges = collection?.isOwnCloudNameSearch != true && (!provider.usesPersonalSpace
                || (project == nil && collection == nil && serverChanges.allowsPersonalFolderCreation(on: provider, depth: path.count)
                    && dav.credential.appCredential != nil
                    && dav.folderDownloadScope(for: provider)?.admitsFolder(listing.subject) == true))
            return .init(id: UUID(), serverName: dav.server.visibleAddress, path: parents, items: items,
                isIncomplete: listing.isIncomplete, reconnectIdentity: reconnectIdentity,
                serverChanges: permitsFolderChanges ? serverChanges : .readOnly, savedNickname: savedNickname,
                observedFolder: listing.subject,
                personalFolderScope: provider.usesPersonalSpace ? scope : nil)
        }

        func checkSearchScope(_ location: WebDAVFolderLocation) async throws {
            if case .search(let scope) = location.section {
                if project != nil {
                    guard case .spaceName = scope.filter, let proof = fileDownloadScope else { throw WebDAVFailure.changed }
                    try await dav.checkProjectDownloadScope(proof)
                }
                let root = try await dav.inspectSearchFolder(location.path, id: scope.folderID, instanceID: scope.instanceID)
                guard !location.isOwnCloudNameSearch || root.isIdentifiedUnsharedFolder else { throw WebDAVFailure.changed }
            }
        }

        func trashPage() async throws -> WebDAVFolderPage {
            let content: (items: [WebDAVItem], incomplete: Bool)
            switch provider {
            case .nextcloud:
                let result = try await dav.listTrash()
                content = (result.rows.map(WebDAVItem.init(trashed:)), result.isIncomplete)
            case .openCloud, .ownCloudInfiniteScale:
                guard provider != .ownCloudInfiniteScale || project == nil else { throw WebDAVFailure.trashUnavailable }
                let result = try await dav.listSpaceTrash(on: provider)
                content = (result.rows.map(WebDAVItem.init(trashSummary:)), result.isIncomplete)
            case .ownCloudServer:
                let result = try await dav.listOwnCloudTrash()
                content = (result.rows.map(WebDAVItem.init(trashSummary:)), result.isIncomplete)
            default: throw WebDAVFailure.trashUnavailable
            }
            return .init(id: UUID(), serverName: dav.server.visibleAddress, path: [folder(at: []), trash], items: content.items,
                isIncomplete: content.incomplete, reconnectIdentity: reconnectIdentity,
                serverChanges: provider == .nextcloud || provider == .ownCloudServer ? serverChanges : .readOnly,
                savedNickname: nil, observedFolder: nil, personalFolderScope: nil)
        }
    }

    private struct Request {
        let id: UUID
        let cancel: @Sendable () -> Void
        let drain: @Sendable () async -> Void
    }

    private let http: any WebDAVHTTP
    private let login: NextcloudLogin
    private let serverChanges: WebDAVServerChanges
    private let originalSaveProvider: WebDAVProvider?
    private var generation = UUID()
    private var connection: Connection?
    private var page: WebDAVFolderPage?
    private var pending: Request?
    private var tagOffer: UUID?
    private var opensReadOnly = false

    public init(serverChanges: WebDAVServerChanges = .qualifiedWrites, originalSaveProvider: WebDAVProvider? = nil) {
        self.init(http: WebDAVHTTPS(), serverChanges: serverChanges, originalSaveProvider: originalSaveProvider)
    }

    #if DEBUG
    @_spi(Qualification)
    public init(serverChanges: WebDAVServerChanges = .qualifiedWrites, originalSaveProvider: WebDAVProvider? = nil,
                generatedRequest: @escaping @Sendable (URLRequest, Set<Int>, Int) async throws -> (Int, Data, String?, String?)) {
        self.init(http: GeneratedHTTP(request: generatedRequest), pollInterval: .zero, serverChanges: serverChanges,
                  originalSaveProvider: originalSaveProvider)
    }

    private struct GeneratedHTTP: WebDAVHTTP {
        let request: @Sendable (URLRequest, Set<Int>, Int) async throws -> (Int, Data, String?, String?)
        func send(_ request: URLRequest, reading statuses: Set<Int>, limit: Int) async throws -> WebDAVHTTPResponse {
            let (status, data, etag, responseID) = try await self.request(request, statuses, limit)
            guard data.count <= limit else { throw WebDAVFailure.responseLimit }
            let isLock = request.httpMethod == "LOCK"
            let isCommentPost = request.httpMethod == "POST" && request.url?.path.contains("/remote.php/dav/comments/files/") == true
            return .init(status: status, body: data, etag: etag, createdFileID: isLock || isCommentPost ? nil : responseID,
                lockToken: isLock ? responseID : nil, contentLocation: isCommentPost ? responseID : nil)
        }
    }
    #endif

    init(http: any WebDAVHTTP, approvalTimeout: Duration = .seconds(1_200), pollInterval: Duration = .seconds(1),
         serverChanges: WebDAVServerChanges = .qualifiedWrites, originalSaveProvider: WebDAVProvider? = nil) {
        self.http = http
        login = .init(http: http, approvalTimeout: approvalTimeout, pollInterval: pollInterval)
        self.serverChanges = serverChanges
        self.originalSaveProvider = originalSaveProvider
    }

    public func setReadOnlyForNextConnection(_ readOnly: Bool) throws {
        guard connection == nil, pending == nil else { throw WebDAVFailure.changed }
        opensReadOnly = readOnly
    }

    /// One request to the entered HTTPS installation, before accepting credentials.
    public func checkInstallation(at server: WebDAVServer, provider: WebDAVProvider) async throws -> WebDAVInstallationStatus {
        guard provider.usesClassicFileAPIs || provider.usesPersonalSpace else { throw WebDAVFailure.invalidAddress }
        guard connection == nil else { throw WebDAVFailure.changed }
        return try await run { [http] in
            struct Wire: Decodable {
                let installed: Bool
                let maintenance: Bool
                let needsDbUpgrade: Bool
                let versionstring: String?
                let product: String?
                let productname: String?
                let productversion: String?
            }
            let limit = 16 << 10
            var request = URLRequest(url: try server.endpoint(["status.php"]), cachePolicy: .reloadIgnoringLocalCacheData)
            request.httpMethod = "GET"
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let result = try await http.send(request, reading: [200], limit: limit)
            try result.requireFullBody(tag: nil)
            guard result.body.count <= limit else { throw WebDAVFailure.responseLimit }
            guard let reply = try? JSONDecoder().decode(Wire.self, from: result.body) else { throw WebDAVFailure.unexpectedReply }
            let versionText: String
            if provider.usesPersonalSpace {
                let product = provider == .openCloud ? "OpenCloud" : "Infinite Scale"
                guard reply.product == product, reply.productname == product, let value = reply.productversion else {
                    throw WebDAVFailure.unexpectedReply
                }
                versionText = value
            } else {
                // Space servers also publish a legacy compatibility version.
                let spaceProducts = ["OpenCloud", "Infinite Scale"]
                let declaredProducts = [reply.product, reply.productname].compactMap { $0 }
                guard !declaredProducts.contains(where: spaceProducts.contains), let value = reply.versionstring else {
                    throw WebDAVFailure.unexpectedReply
                }
                versionText = value
            }
            guard versionText.utf8.count <= 48 else { throw WebDAVFailure.unexpectedReply }
            let version: String?
            if provider == .ownCloudServer, versionText.isEmpty { version = nil }
            else {
                guard versionText.range(of: #"\A[0-9]+(\.[0-9]+){1,3}([-+][A-Za-z0-9][A-Za-z0-9.+-]*)?\z"#,
                    options: .regularExpression) != nil else { throw WebDAVFailure.unexpectedReply }
                version = versionText
            }
            let state: WebDAVInstallationStatus.State
            if !reply.installed { state = .notInstalled }
            else if reply.needsDbUpgrade { state = .requiresUpgrade }
            else if reply.maintenance { state = .maintenance }
            else { state = .ready }
            return .init(version: version, state: state)
        }
    }

    public func connect(to server: WebDAVServer, matching expected: WebDAVReconnectIdentity? = nil,
                        approvalAccepted: @escaping @MainActor @Sendable () -> Void = {},
                        openingApproval open: @escaping @MainActor @Sendable (URL) -> Bool)
        async throws -> WebDAVFolderPage {
        try checkReconnectInstallation(expected, provider: .nextcloud, server: server)
        return try await connect(provider: .nextcloud, matching: expected) { [http, login] in
            let credential = try await login.approve(server, open: open)
            try Task.checkCancellation()
            await approvalAccepted()
            try Task.checkCancellation()
            return try await WebDAVClient.connect(to: server, credential: credential, http: http)
        }
    }

    public func connectOpenCloud(to server: WebDAVServer, matching expected: WebDAVReconnectIdentity? = nil,
                                 approvalAccepted: @escaping @MainActor @Sendable () -> Void = {},
                                 confirmingIdentityProvider confirm: @escaping @MainActor @Sendable (String) async -> Bool,
                                 openingApproval open: @escaping @MainActor @Sendable (URL) -> Bool) async throws
        -> WebDAVFolderPage {
        try checkReconnectInstallation(expected, provider: .openCloud, server: server)
        return try await connect(provider: .openCloud, matching: expected) { [http] in
            let credential = try await OpenCloudBrowserSignIn(http: http).approve(server,
                confirmingIdentityProvider: confirm, approvalAccepted: approvalAccepted, openingApproval: open)
            return try await WebDAVClient.connectPersonalSpace(on: server, credential: credential, provider: .openCloud, http: http)
        }
    }

    public func connectNextcloud(to server: WebDAVServer, username: String, appPassword: String,
                                 matching expected: WebDAVReconnectIdentity? = nil) async throws -> WebDAVFolderPage {
        try await connectWithCredential(to: server, username: username, secret: appPassword, provider: .nextcloud, matching: expected)
    }

    public func connectOwnCloud(to server: WebDAVServer, username: String, appPassword: String,
                                matching expected: WebDAVReconnectIdentity? = nil) async throws -> WebDAVFolderPage {
        try await connectWithCredential(to: server, username: username, secret: appPassword, provider: .ownCloudServer, matching: expected)
    }

    public func connectPersonalSpace(on server: WebDAVServer, provider: WebDAVProvider,
                                     username: String, appToken: String,
                                     matching expected: WebDAVReconnectIdentity? = nil) async throws -> WebDAVFolderPage {
        guard provider.usesPersonalSpace else { throw WebDAVFailure.personalSpaceUnavailable }
        return try await connectWithCredential(to: server, username: username, secret: appToken, provider: provider, matching: expected)
    }

    private func connectWithCredential(to server: WebDAVServer, username: String, secret: String, provider: WebDAVProvider,
        observingAccount: Bool = false, matching expected: WebDAVReconnectIdentity?) async throws -> WebDAVFolderPage {
        try checkReconnectInstallation(expected, provider: provider, server: server)
        let opening = try Self.credentialedConnection(to: server, username: username, secret: secret, provider: provider,
            observingAccount: observingAccount || expected != nil, http: http)
        return try await connect(provider: provider, matching: expected, opening: opening)
    }

    /// Checks only the approved server and collection. It does not install
    /// a browsing session, enumerate children, or retain the credential.
    public func testConnection(to server: WebDAVServer, provider: WebDAVProvider, username: String, secret: String) async throws {
        guard connection == nil else { throw WebDAVFailure.changed }
        let opening = try Self.credentialedConnection(to: server, username: username, secret: secret, provider: provider,
            observingAccount: false, http: http)
        try await run {
            let client = try await opening()
            let collection = try await client.inspect([], collection: true)
            guard collection.isFolder, collection.path.isEmpty else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
        }
    }

    private static func credentialedConnection(to server: WebDAVServer, username: String, secret: String,
        provider: WebDAVProvider, observingAccount: Bool, http: any WebDAVHTTP) throws -> @Sendable () async throws -> WebDAVClient {
        if provider.usesStandardDAV {
            try checkStandardAddress(server, username: username, provider: provider)
        }
        let credential = try WebDAVCredential(login: username, secret: secret)
        return {
            if provider.usesStandardDAV {
                return try await WebDAVClient.connectStandard(to: server, credential: credential,
                    observingAccount: observingAccount, http: http)
            }
            if provider.usesPersonalSpace {
                return try await WebDAVClient.connectPersonalSpace(on: server, credential: credential, provider: provider, http: http)
            }
            guard provider == .nextcloud || provider == .ownCloudServer else { throw WebDAVFailure.invalidAddress }
            return try await WebDAVClient.connect(to: server, credential: credential, http: http)
        }
    }

    private static let kDriveHostSuffix = ".connect.kdrive.infomaniak.com"

    public static func kDriveServer(id: String) throws -> WebDAVServer {
        guard (1...63).contains(id.utf8.count), id.utf8.allSatisfy({ (48...57).contains($0) }),
              id.utf8.contains(where: { $0 != 48 }) else { throw WebDAVFailure.invalidAddress }
        return try WebDAVServer(address: "https://\(id)\(kDriveHostSuffix)")
    }

    public static func namedWebDAVServer(for provider: WebDAVProvider, username: String,
        pCloudRegion: PCloudWebDAVRegion? = nil, kDriveID: String? = nil) throws -> WebDAVServer {
        switch provider {
        case .koofr, .pCloud, .kDrive, .fastmail:
            let parts = username.split(separator: "@", omittingEmptySubsequences: false)
            guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) })
            else { throw WebDAVFailure.signInRequired }
            if provider == .pCloud {
                guard let pCloudRegion else { throw WebDAVFailure.invalidAddress }
                return try WebDAVServer(address: "https://\(pCloudRegion.host)")
            }
            if provider == .kDrive {
                guard let kDriveID else { throw WebDAVFailure.invalidAddress }
                return try Self.kDriveServer(id: kDriveID)
            }
            if provider == .fastmail { return try WebDAVServer(address: "https://myfiles.fastmail.com") }
            return try WebDAVServer(address: "https://app.koofr.net/dav/Koofr")
        case .hetznerStorageBox:
            let parts = username.split(separator: "-", omittingEmptySubsequences: false)
            func isNumeric(_ digits: Substring) -> Bool {
                (1...12).contains(digits.utf8.count) && digits.utf8.allSatisfy { (48...57).contains($0) }
            }
            guard (1...2).contains(parts.count), let main = parts.first, main.hasPrefix("u"), isNumeric(main.dropFirst()),
                  parts.count == 1 || parts[1].hasPrefix("sub") && isNumeric(parts[1].dropFirst(3))
            else { throw WebDAVFailure.signInRequired }
            return try WebDAVServer(address: "https://\(username).your-storagebox.de")
        default: throw WebDAVFailure.invalidAddress
        }
    }

    public func connectStandard(to collection: WebDAVServer, username: String, appCredential: String,
                                observingAccount: Bool = false, matching expected: WebDAVReconnectIdentity? = nil,
                                provider: WebDAVProvider = .standard) async throws -> WebDAVFolderPage {
        guard provider.usesStandardDAV else { throw WebDAVFailure.invalidAddress }
        if !provider.supportsSavedConnection, observingAccount || expected != nil {
            throw WebDAVFailure.standardPrincipalUnavailable
        }
        return try await connectWithCredential(to: collection, username: username, secret: appCredential, provider: provider,
            observingAccount: observingAccount, matching: expected)
    }

    private static func checkStandardAddress(_ collection: WebDAVServer, username: String, provider: WebDAVProvider) throws {
        if provider == .pydioCells, !collection.isPydioCellsCollection { throw WebDAVFailure.invalidAddress }
        if provider.usesNamedWebDAV {
            let pCloudRegion = PCloudWebDAVRegion.allCases.first { $0.host == collection.displayName }
            if provider == .pCloud, pCloudRegion == nil { throw WebDAVFailure.differentServer }
            let kDriveID: String?
            if provider == .kDrive {
                let host = collection.displayName
                guard host.hasSuffix(Self.kDriveHostSuffix) else { throw WebDAVFailure.differentServer }
                let id = String(host.dropLast(Self.kDriveHostSuffix.count))
                guard (try? Self.kDriveServer(id: id)) == collection else { throw WebDAVFailure.differentServer }
                kDriveID = id
            } else { kDriveID = nil }
            guard try Self.namedWebDAVServer(for: provider, username: username, pCloudRegion: pCloudRegion,
                kDriveID: kDriveID) == collection else {
                throw WebDAVFailure.differentServer
            }
        }
    }

    public func connectSaved(_ provider: WebDAVProvider, from vault: WebDAVSavedConnections,
                             matching expected: WebDAVReconnectIdentity? = nil,
                             shortcut: WebDAVSavedConnections.SavedShortcut? = nil) async throws -> WebDAVFolderPage {
        guard provider.supportsSavedConnection else { throw WebDAVFailure.standardPrincipalUnavailable }
        return try await connect(provider: provider, listing: { [http] in
            let saved = try await vault.load(provider, matching: shortcut)
            if let expected, expected != .init(server: saved.server, provider: provider,
                                               account: saved.userID, personalSpace: saved.personalSpace) {
                throw WebDAVFailure.reconnectAccountChanged
            }
            let client = if provider.usesStandardDAV {
                try await WebDAVClient.connectStandard(to: saved.server, credential: saved.credential, observingAccount: true, http: http)
            } else if provider.usesPersonalSpace {
                try await WebDAVClient.connectPersonalSpace(on: saved.server, credential: saved.credential, provider: provider, http: http)
            } else {
                try await WebDAVClient.connect(to: saved.server, credential: saved.credential, http: http)
            }
            guard client.userID.utf8.elementsEqual(saved.userID.utf8), client.personalSpaceBinding == saved.personalSpace else {
                throw WebDAVFailure.savedAccountChanged
            }
            let observed = try await client.list([])
            try await client.checkStandardPrincipal()
            try await vault.requireCurrent(saved, for: provider)
            return (client, observed, saved.nickname, saved.readOnly)
        })
    }

    @discardableResult public func rememberConnection(in vault: WebDAVSavedConnections, nickname: String? = nil,
                                                       addingConnection: Bool = false)
        async throws -> WebDAVSavedConnections.SavedShortcut {
        guard let connection else { throw WebDAVFailure.changed }
        guard connection.project == nil else { throw WebDAVFailure.sessionNotSavable }
        guard connection.provider.supportsSavedConnection else { throw WebDAVFailure.standardPrincipalUnavailable }
        return try await run {
            try await vault.remember(connection.dav, for: connection.provider, nickname: nickname,
                readOnly: connection.serverChanges == .readOnly, addingConnection: addingConnection)
        }
    }

    private func checkReconnectInstallation(_ expected: WebDAVReconnectIdentity?, provider: WebDAVProvider,
                                            server: WebDAVServer) throws {
        if let expected, expected.isProjectSpace || expected.provider != provider || expected.server != server {
            throw WebDAVFailure.reconnectAccountChanged
        }
    }

    private func connect(provider: WebDAVProvider, matching expected: WebDAVReconnectIdentity?,
                         opening: @escaping @Sendable () async throws -> WebDAVClient)
        async throws -> WebDAVFolderPage {
        try await connect(provider: provider, listing: {
            let client = try await opening()
            if let expected, expected != .init(server: client.server, provider: provider,
                                               account: client.userID, personalSpace: client.personalSpaceBinding) {
                throw WebDAVFailure.reconnectAccountChanged
            }
            let observed = try await client.list([])
            try await client.checkStandardPrincipal()
            return (client, observed, nil, false)
        })
    }

    private func connect(provider: WebDAVProvider, project: PersonalSpaceProjectRoute? = nil,
                         listing: @escaping @Sendable () async throws -> (
                            client: WebDAVClient, observed: WebDAVListing, nickname: String?, readOnly: Bool))
        async throws -> WebDAVFolderPage {
        guard connection == nil else { throw WebDAVFailure.changed }
        let readOnly = opensReadOnly
        let (client, observed, savedNickname, savedReadOnly) = try await run(listing)
        let changes = readOnly || savedReadOnly || project != nil || provider.usesStandardDAV ? .readOnly : serverChanges
        let connected = Connection(id: UUID(), provider: provider, dav: client,
                                   serverChanges: changes, project: project)
        connection = connected
        let initial = connected.page(for: observed, savedNickname: savedNickname)
        page = initial
        return initial
    }

    public func list(_ folder: WebDAVFolderLocation) async throws -> WebDAVFolderPage {
        guard let connection, connection.id == folder.connectionID, connection.provider == folder.provider else {
            throw WebDAVFailure.changed
        }
        let expected: WebDAVResource?
        if connection.project != nil {
            expected = page?.folder == folder ? page?.observedFolder
                : page?.items.first(where: { $0.folder == folder })?.resource
        } else {
            expected = nil
        }
        let loaded = try await run {
            switch folder.section {
            case .files:
                if connection.project != nil {
                    guard let scope = connection.fileDownloadScope, WebDAVFolderIntent.supportsParent(folder.path) else {
                        throw WebDAVFailure.changed
                    }
                    let dav = connection.dav
                    try await dav.checkProjectDownloadScope(scope)
                    let listing = try await dav.list(folder.path)
                    guard scope.admitsFolder(listing.subject), expected?.matchesFolder(listing.subject) != false
                    else { throw WebDAVFailure.changed }
                    do {
                        _ = try await dav.checkedFolderTrail(to: listing.subject, scope: .unshared(scope))
                    } catch WebDAVFailure.folderDownloadUnavailable { throw WebDAVFailure.changed }
                    try await dav.checkProjectDownloadScope(scope)
                    return connection.page(for: listing)
                }
                let listing = try await connection.dav.list(folder.path)
                return connection.page(for: listing)
            case .favorites:
                guard connection.provider.usesClassicFileAPIs else { throw WebDAVFailure.changed }
                return connection.page(for: try await connection.dav.listFavorites(), collection: connection.favorites)
            case .trash: return try await connection.trashPage()
            case .search(let scope):
                let listing: WebDAVListing
                switch scope.filter {
                case .name(let query):
                    switch connection.provider {
                    case .ownCloudServer where folder.path.isEmpty:
                        listing = try await connection.dav.searchOwnCloudNames(query, id: scope.folderID, instanceID: scope.instanceID)
                    case .nextcloud:
                        listing = try await connection.dav.searchNextcloud(.filename(query), in: folder.path, id: scope.folderID, instanceID: scope.instanceID)
                    default: throw WebDAVFailure.searchUnavailable
                    }
                case .recentFiles:
                    guard connection.provider == .nextcloud else { throw WebDAVFailure.searchUnavailable }
                    listing = try await connection.dav.searchNextcloud(.recentFiles, in: folder.path, id: scope.folderID, instanceID: scope.instanceID)
                case .spaceName(let query):
                    let project = connection.project == nil ? nil : connection.fileDownloadScope
                    guard WebDAVClient.supportsSpaceNameSearch(on: connection.provider, project: connection.project != nil),
                          folder.path.isEmpty,
                          connection.project == nil || project != nil
                    else { throw WebDAVFailure.searchUnavailable }
                    listing = try await connection.dav.searchSpaceNames(query, on: connection.provider, id: scope.folderID,
                        instanceID: scope.instanceID, project: project)
                case .systemTag(let id, let name):
                    guard connection.provider == .nextcloud, folder.path.isEmpty else { throw WebDAVFailure.tagsUnavailable }
                    listing = try await connection.dav.taggedFiles(.init(id: id, name: name), id: scope.folderID, instanceID: scope.instanceID)
                }
                return connection.page(for: listing, collection: folder)
            }
        }
        guard loaded.folder == folder else { throw WebDAVFailure.changed }
        page = loaded
        return loaded
    }

    public func projectSpaces(from expected: WebDAVFolderPage) async throws -> PersonalSpaceProjectCatalog {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canBrowseProjectSpaces else { throw WebDAVFailure.projectSpacesUnavailable }
        let result = try await run { try await connection.dav.personalSpaceProjects(provider: connection.provider) }
        _ = try checkedFolderPage(expected)
        return .init(projects: result.routes.map { .init(id: UUID(), route: $0) }, isIncomplete: result.isIncomplete,
                     pageID: page.id, account: connection.reconnectIdentity)
    }

    public func openProjectSpace(_ id: UUID, from catalog: PersonalSpaceProjectCatalog, in expected: WebDAVFolderPage)
        async throws -> (session: WebDAVSession, page: WebDAVFolderPage) {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canBrowseProjectSpaces, catalog.pageID == page.id, catalog.account == connection.reconnectIdentity,
              let project = catalog.projects.first(where: { $0.id == id })?.route else { throw WebDAVFailure.changed }
        let source = connection.dav, provider = connection.provider
        let opened: (client: WebDAVClient, listing: WebDAVListing) = try await run {
            guard try await source.personalSpaceProjects(provider: provider).routes.contains(project) else { throw WebDAVFailure.changed }
            let client = WebDAVClient(server: source.server, credential: source.credential, userID: source.userID,
                                     http: source.http, personalSpaceRoot: project.path)
            let listing = try await client.list([])
            guard project.identifiesRoot(listing.subject), try await source.personalSpaceProjects(provider: provider).routes.contains(project) else {
                throw WebDAVFailure.changed
            }
            return (client, listing)
        }
        _ = try checkedFolderPage(expected)
        let child = WebDAVSession(http: http, serverChanges: .readOnly)
        do {
            let contents = try await child.connect(provider: provider, project: project,
                listing: { (opened.client, opened.listing, nil, false) })
            _ = try checkedFolderPage(expected)
            return (child, contents)
        } catch {
            await child.disconnect()
            throw error
        }
    }

    public func openFolderInNewTab(_ item: WebDAVItem, in expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws
        -> (session: WebDAVSession, page: WebDAVFolderPage, selectedID: UUID?) {
        let (connection, displayed) = try checkedFolderPage(expected)
        let dav = connection.dav, provider = connection.provider
        let search = displayed.searchResult(for: item.id)
        let opened: WebDAVListing
        if let former = displayed.classicFormerFolder(for: item.id) {
            opened = try await run {
                guard await current() else { throw WebDAVFailure.changed }
                try await former.recheck(using: dav)
                let ancestors = try await dav.folderCreationAncestors(of: former.path)
                let listing = try await dav.list(former.path)
                guard listing.subject.path == former.path, listing.subject.isIdentifiedUnsharedFolder, !listing.isIncomplete,
                      !ancestors.contains(where: { $0.instanceFileID == listing.subject.instanceFileID }) else {
                    throw WebDAVFailure.changed
                }
                try await former.recheck(using: dav)
                try await dav.recheckFolderCreationAncestors(ancestors)
                let confirmed = try await dav.inspect(former.path, collection: true)
                guard listing.subject.matchesFolder(confirmed), confirmed.isIdentifiedUnsharedFolder, await current() else {
                    throw WebDAVFailure.changed
                }
                return listing
            }
        } else if let former = displayed.personalFormerFolder(for: item.id) {
            guard let scope = connection.folderReadScope, let unshared = scope.unshared else { throw WebDAVFailure.changed }
            opened = try await run {
                guard await current() else { throw WebDAVFailure.changed }
                func checkTrash() async throws {
                    let report = try await dav.listSpaceTrash(on: provider)
                    guard !report.isIncomplete,
                          report.rows.filter({ $0.matchesListedEntry(former.entry) }).count == 1 else { throw WebDAVFailure.changed }
                }
                try await checkTrash()
                let listing = try await dav.list(former.path)
                guard listing.subject.path == former.path, unshared.admitsFolder(listing.subject), !listing.isIncomplete else {
                    throw WebDAVFailure.changed
                }
                let trail = try await dav.checkedFolderTrail(to: listing.subject, scope: scope)
                try await checkTrash()
                let confirmed = try await dav.checkedFolderTrail(to: listing.subject, scope: scope)
                guard trail.count == confirmed.count, zip(trail, confirmed).allSatisfy({ $0.matchesFolder($1) }), await current() else {
                    throw WebDAVFailure.changed
                }
                return listing
            }
        } else if let search {
            opened = try await listFolder(forSearchResult: search, in: displayed, using: connection, confirming: current)
        } else {
            guard let folder = displayed.separateFolder(for: item.id) else { throw WebDAVFailure.changed }
            opened = try await run {
                if provider.usesStandardDAV {
                    return try await dav.listCheckedStandardChild(folder.child, in: folder.parent, confirming: current)
                }
                if let scope = folder.scope {
                    guard await current() else { throw WebDAVFailure.changed }
                    do {
                        try await dav.checkProjectDownloadScope(scope)
                        let ancestors = try await dav.checkedFolderTrail(to: folder.parent, scope: .unshared(scope))
                        guard !ancestors.contains(where: { $0.fileID == folder.child.fileID }), await current() else { throw WebDAVFailure.changed }
                        let listing = try await dav.list(folder.child.path)
                        guard folder.child.matchesFolder(listing.subject), scope.admitsFolder(listing.subject), !listing.isIncomplete else {
                            throw WebDAVFailure.changed
                        }
                        let verified = try await dav.checkedFolderTrail(to: folder.child, scope: .unshared(scope))
                        guard verified.count == ancestors.count + 1, zip(ancestors, verified).allSatisfy({ $0.matchesFolder($1) })
                        else { throw WebDAVFailure.changed }
                        try await dav.checkProjectDownloadScope(scope)
                        guard await current() else { throw WebDAVFailure.changed }
                        return listing
                    } catch WebDAVFailure.folderDownloadUnavailable { throw WebDAVFailure.changed }
                }
                guard await current(), folder.parent.matchesFolder(try await dav.inspect(folder.parent.path, collection: true))
                else { throw WebDAVFailure.changed }
                let contents = try await dav.list(folder.child.path)
                guard folder.child.matchesFolder(contents.subject),
                      folder.parent.matchesFolder(try await dav.inspect(folder.parent.path, collection: true)),
                      folder.child.matchesFolder(try await dav.inspect(folder.child.path, collection: true)),
                      await current() else { throw WebDAVFailure.changed }
                return contents
            }
        }
        _ = try checkedFolderPage(expected)
        let child = WebDAVSession(http: http, serverChanges: displayed.opensFolderTabReadOnly ? .readOnly : connection.serverChanges,
                                  originalSaveProvider: originalSaveProvider)
        do {
            let contents = try await child.connect(provider: provider, project: connection.project, listing: { (dav, opened, nil, false) })
            guard await current() else { throw WebDAVFailure.changed }
            _ = try checkedFolderPage(expected)
            let selected = try search.flatMap { try contents.selection(forSearchResult: $0) }
            return (child, contents, selected)
        } catch {
            await child.disconnect()
            throw error
        }
    }

    public func openCurrentFolderInNewTab(from expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> (session: WebDAVSession, page: WebDAVFolderPage) {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canOpenCurrentFolderInNewTab, let subject = displayed.observedFolder else { throw WebDAVFailure.changed }
        let dav = connection.dav, provider = connection.provider
        let opened = try await run {
            func checkRoute() async throws -> [WebDAVResource] {
                guard await current() else { throw WebDAVFailure.changed }
                if provider.usesStandardDAV {
                    try await dav.checkStandardPrincipal()
                    return try await dav.checkedFolderTrail(to: subject, scope: .standard)
                }
                if connection.project != nil {
                    guard let scope = connection.fileDownloadScope else { throw WebDAVFailure.changed }
                    try await dav.checkProjectDownloadScope(scope)
                    return try await dav.checkedFolderTrail(to: subject, scope: .unshared(scope))
                }
                return [try await dav.inspect(subject.path, collection: true)]
            }
            let before = try await checkRoute()
            guard let leaf = before.last, displayed.matchesCurrentCollection(subject, leaf), await current()
            else { throw WebDAVFailure.changed }
            let contents = try await dav.list(subject.path)
            guard !contents.isIncomplete, displayed.matchesCurrentCollection(subject, contents.subject) else { throw WebDAVFailure.changed }
            let after = try await checkRoute()
            guard after.count == before.count, zip(before, after).allSatisfy({ displayed.matchesCurrentCollection($0, $1) }),
                  await current() else { throw WebDAVFailure.changed }
            return contents
        }
        _ = try checkedFolderPage(expected)
        let child = WebDAVSession(http: http, serverChanges: connection.serverChanges, originalSaveProvider: originalSaveProvider)
        do {
            let contents = try await child.connect(provider: provider, project: connection.project,
                listing: { (dav, opened, displayed.savedNickname, false) })
            guard displayed.permitsCurrentFolderTab(contents), await current() else { throw WebDAVFailure.changed }
            _ = try checkedFolderPage(expected)
            return (child, contents)
        } catch {
            await child.disconnect()
            throw error
        }
    }

    public func showFavorites(from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider.usesClassicFileAPIs, page.folder.isFiles else { throw WebDAVFailure.changed }
        return try await list(connection.favorites)
    }

    public func incomingClassicShares(in expected: WebDAVFolderPage) async throws -> ClassicIncomingShares {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canBrowseClassicIncomingShares else { throw WebDAVFailure.sharingUnavailable }
        let report = try await run { try await connection.dav.classicIncomingShares(on: displayed.id, provider: connection.provider) }
        _ = try checkedFolderPage(expected)
        return report
    }

    public func openIncomingClassicShare(_ id: UUID, in report: ClassicIncomingShares, from expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws
        -> (session: WebDAVSession, page: WebDAVFolderPage, selectedID: UUID?) {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canBrowseClassicIncomingShares, displayed.id == report.page, report.provider == connection.provider,
              let share = report.items.first(where: { $0.id == id }) else { throw WebDAVFailure.changed }
        let opened = try await run { try await connection.dav.listClassicIncomingMount(share.binding, confirming: current) }
        _ = try checkedFolderPage(expected)
        let child = WebDAVSession(http: http, serverChanges: .readOnly)
        do {
            let contents = try await child.connect(provider: connection.provider, listing: { (connection.dav, opened.listing, nil, false) })
            let selection = try contents.selection(forSearchResult: opened.member)
            guard await current() else { throw WebDAVFailure.changed }
            _ = try checkedFolderPage(expected)
            guard displayed.permitsIncomingShareTab(contents, for: share, selecting: selection) else { throw WebDAVFailure.changed }
            return (child, contents, selection)
        } catch {
            await child.disconnect()
            throw error
        }
    }

    public func incomingOpenCloudShares(in expected: WebDAVFolderPage) async throws -> OpenCloudIncomingShares {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canBrowseOpenCloudIncomingShares else { throw WebDAVFailure.sharingUnavailable }
        let report = try await run { try await connection.dav.openCloudIncomingShares() }
        _ = try checkedFolderPage(expected)
        return .init(items: report.items, isIncomplete: report.isIncomplete, pageID: displayed.id,
            account: connection.reconnectIdentity)
    }

    public func openCloudShareBrowserAddress(_ id: UUID, in report: OpenCloudIncomingShares, from expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> URL {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canBrowseOpenCloudIncomingShares, displayed.id == report.pageID, report.account == connection.reconnectIdentity,
              let binding = report.items.first(where: { $0.id == id })?.binding else { throw WebDAVFailure.changed }
        let address = try await run { try await connection.dav.openCloudIncomingShareAddress(binding, confirming: current) }
        guard await current() else { throw WebDAVFailure.changed }
        _ = try checkedFolderPage(expected)
        return address
    }

    public func showTrash(from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canBrowseTrash else { throw WebDAVFailure.trashUnavailable }
        return try await list(connection.trash)
    }

    public func restoreOwnCloudTrashFile(_ item: WebDAVItem, in expected: WebDAVFolderPage,
        history: OwnCloudTrashRestoreHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> OwnCloudTrashRestoreOutcome {
        let (connection, visible) = try checkedFolderPage(expected)
        guard connection.provider == .ownCloudServer, let source = visible.ownCloudRestoreSource(for: item) else {
            throw WebDAVFailure.trashUnavailable
        }
        let account = try WebDAVFolderIntent.accountBinding(connection.dav, provider: .ownCloudServer)
        return try await run(deliveringSettlement: true) {
            try await OwnCloudTrashRestoreWork.restore(source, using: connection.dav, account: account, history: history, confirming: current)
        }
    }

    public func pendingOwnCloudTrashRestores(in expected: WebDAVFolderPage, history: OwnCloudTrashRestoreHistory)
        async throws -> [OwnCloudTrashRestoreReview] {
        let (connection, visible) = try checkedFolderPage(expected)
        guard visible.canReviewOwnCloudRestores else { throw WebDAVFailure.trashUnavailable }
        let account = try WebDAVFolderIntent.accountBinding(connection.dav, provider: .ownCloudServer)
        let records = try await history.pending(account: account)
        _ = try checkedFolderPage(expected)
        return records
    }

    public func checkOwnCloudTrashRestore(_ review: OwnCloudTrashRestoreReview, in expected: WebDAVFolderPage,
        history: OwnCloudTrashRestoreHistory) async throws -> OwnCloudTrashRestoreState {
        let client = try checkedOwnCloudTrashRestore(review, in: expected)
        let state = try await run {
            let reservation = try await history.reserve(review)
            defer { withExtendedLifetime(reservation) {} }
            return try await OwnCloudTrashRestoreWork.proof(review.intent, using: client).state
        }
        _ = try checkedOwnCloudTrashRestore(review, in: expected)
        return state
    }

    public func forgetOwnCloudTrashRestore(_ review: OwnCloudTrashRestoreReview, in expected: WebDAVFolderPage,
        history: OwnCloudTrashRestoreHistory) async throws {
        _ = try checkedOwnCloudTrashRestore(review, in: expected)
        let reservation = try await history.reserve(review)
        _ = try checkedOwnCloudTrashRestore(review, in: expected)
        try await history.retire(reservation)
    }

    private func checkedOwnCloudTrashRestore(_ review: OwnCloudTrashRestoreReview, in expected: WebDAVFolderPage) throws -> WebDAVClient {
        let (connection, visible) = try checkedFolderPage(expected)
        guard visible.canReviewOwnCloudRestores, connection.provider == .ownCloudServer,
              try WebDAVFolderIntent.accountBinding(connection.dav, provider: .ownCloudServer) == review.intent.account else {
            throw WebDAVFailure.changed
        }
        return connection.dav
    }

    public func searchNames(_ text: String, from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canSearchNames || page.canSearchOwnCloudNames, let query = WebDAVClient.filenameQuery(text),
              let folderID = page.observedFolder?.fileID, let instanceID = page.observedFolder?.instanceFileID else {
            throw WebDAVFailure.searchUnavailable
        }
        let scope = WebDAVFolderLocation.SearchScope(filter: .name(query), folderID: folderID, instanceID: instanceID)
        return try await list(.init(connectionID: connection.id, provider: connection.provider,
            path: page.folder.path, name: "Search Results", section: .search(scope)))
    }

    public func showRecentFiles(from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canSearchNames, let folderID = page.observedFolder?.fileID, let instanceID = page.observedFolder?.instanceFileID
        else { throw WebDAVFailure.searchUnavailable }
        let scope = WebDAVFolderLocation.SearchScope(filter: .recentFiles, folderID: folderID, instanceID: instanceID)
        return try await list(.init(connectionID: connection.id, provider: .nextcloud,
            path: page.folder.path, name: "Recently Modified", section: .search(scope)))
    }

    public func searchSpaceNames(_ text: String, from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canSearchSpaceNames, let query = WebDAVClient.spaceFilenameQuery(text),
              let id = page.observedFolder?.spaceBrowserFileID else { throw WebDAVFailure.searchUnavailable }
        let scope = WebDAVFolderLocation.SearchScope(filter: .spaceName(query), folderID: id, instanceID: id)
        return try await list(.init(connectionID: connection.id, provider: connection.provider,
            path: [], name: "Search Results", section: .search(scope)))
    }

    public func assignedTags(in expected: WebDAVFolderPage) async throws -> NextcloudTagCatalog {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canBrowseTags, let folderID = page.observedFolder?.fileID, let instanceID = page.observedFolder?.instanceFileID
        else { throw WebDAVFailure.tagsUnavailable }
        let report = try await run {
            let client = connection.dav
            _ = try await client.inspectSearchFolder([], id: folderID, instanceID: instanceID)
            let report = try await client.assignedTags()
            _ = try await client.inspectSearchFolder([], id: folderID, instanceID: instanceID)
            return report
        }
        _ = try checkedFolderPage(expected)
        return .init(tags: report.tags.map { .init(id: UUID(), tag: $0) }, isIncomplete: report.isIncomplete, page: page.id)
    }

    public func inspectEditableTags(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> NextcloudFileTagReview {
        let (connection, page) = try checkedFolderPage(expected)
        guard let subject = page.tagResources(for: item.id) else { throw WebDAVFailure.tagsUnavailable }
        tagOffer = nil
        let rows = try await run { try await connection.dav.editableTags(on: subject.file, in: subject.parent) }
        _ = try checkedFolderPage(expected)
        let offer = UUID()
        tagOffer = offer
        return .init(fileName: subject.file.name,
            tags: rows.map { .init(id: UUID(), isAssigned: $0.assigned, tag: $0.0) }, offer: offer, page: page.id, item: item.id)
    }

    public func changeTag(_ entry: UUID, from review: NextcloudFileTagReview, in expected: WebDAVFolderPage,
                          confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudTagChangeOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard review.page == page.id, tagOffer == review.offer, let subject = page.tagResources(for: review.item),
              let choice = review.tags.first(where: { $0.id == entry }) else { throw WebDAVFailure.changed }
        tagOffer = nil
        return try await run(deliveringSettlement: true) {
            try await connection.dav.changeTag(choice.tag, assigned: choice.isAssigned, on: subject.file, in: subject.parent, confirming: current)
        }
    }

    public func showTaggedFiles(_ id: UUID, from catalog: NextcloudTagCatalog, in expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canBrowseTags, catalog.page == page.id, let tag = catalog.tags.first(where: { $0.id == id })?.tag,
              let folderID = page.observedFolder?.fileID, let instanceID = page.observedFolder?.instanceFileID
        else { throw WebDAVFailure.changed }
        let scope = WebDAVFolderLocation.SearchScope(filter: .systemTag(id: tag.id, name: tag.name), folderID: folderID, instanceID: instanceID)
        return try await list(.init(connectionID: connection.id, provider: .nextcloud, path: [], name: tag.name, section: .search(scope)))
    }

    public func openTaggedLocation(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> (page: WebDAVFolderPage, file: UUID?) {
        guard expected.folder.isTagSearch else { throw WebDAVFailure.changed }
        return try await openClassicSearchLocation(for: item, in: expected)
    }

    public func openClassicSearchLocation(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> (page: WebDAVFolderPage, file: UUID?) {
        let (connection, page) = try checkedFolderPage(expected)
        guard (connection.provider == .nextcloud && (page.folder.isTagSearch || page.folder.isRecentFiles) || page.folder.isOwnCloudNameSearch),
              let resource = page.searchResult(for: item.id) else { throw WebDAVFailure.changed }
        let listing = try await listFolder(forSearchResult: resource, in: page, using: connection, confirming: { true })
        _ = try checkedFolderPage(expected)
        let result = connection.page(for: listing)
        let selection = try result.selection(forSearchResult: resource)
        self.page = result
        return (result, selection)
    }

    public func openSpaceSearchLocation(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> (page: WebDAVFolderPage, file: UUID?) {
        let (connection, page) = try checkedFolderPage(expected)
        guard WebDAVClient.supportsSpaceNameSearch(on: connection.provider, project: connection.project != nil),
              page.folder.isSpaceNameSearch,
              let resource = page.items.first(where: { $0.id == item.id })?.resource, let id = resource.fileID,
              !resource.path.isEmpty else { throw WebDAVFailure.changed }
        let listing = try await listFolder(forSearchResult: resource, in: page, using: connection, confirming: { true })
        _ = try checkedFolderPage(expected)
        guard connection.dav.matchesSpaceResource(listing.subject) else { throw WebDAVFailure.changed }
        let result = connection.page(for: listing)
        let selected: UUID?
        if resource.isFolder {
            guard listing.subject.path == resource.path, listing.subject.spaceBrowserFileID == id else { throw WebDAVFailure.changed }
            selected = nil
        } else {
            guard resource.path.dropLast().elementsEqual(listing.subject.path), let current = result.items.first(where: {
                guard let file = $0.resource, file.path == resource.path, !file.isFolder, file.spaceBrowserFileID == id else { return false }
                return connection.project == nil || connection.fileDownloadScope?.admitsFile(file) == true
            }) else { throw WebDAVFailure.changed }
            selected = current.id
        }
        self.page = result
        return (result, selected)
    }

    private func listFolder(forSearchResult resource: WebDAVResource, in page: WebDAVFolderPage, using connection: Connection,
                            confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVListing {
        let path = resource.isFolder ? resource.path : Array(resource.path.dropLast())
        return try await run {
            guard await current() else { throw WebDAVFailure.changed }
            try await connection.checkSearchScope(page.folder)
            let listing = try await connection.dav.list(path)
            if connection.project != nil {
                guard let proof = connection.fileDownloadScope, proof.admitsFolder(listing.subject) else { throw WebDAVFailure.changed }
                _ = try await connection.dav.checkedFolderTrail(to: listing.subject, scope: .unshared(proof))
            }
            if page.folder.isOwnCloudNameSearch {
                let scope = WebDAVUnsharedExport.ownCloudServer
                guard scope.admitsFolder(listing.subject), !listing.isIncomplete else { throw WebDAVFailure.changed }
                _ = try await connection.dav.checkedFolderTrail(to: listing.subject, scope: .unshared(scope))
                if !resource.isFolder {
                    guard let file = listing.children.first(where: { $0.path == resource.path && !$0.isFolder }),
                          scope.admitsFile(file), file.fileID == resource.fileID, file.instanceFileID == resource.instanceFileID
                    else { throw WebDAVFailure.changed }
                }
            }
            try await connection.checkSearchScope(page.folder)
            guard await current() else { throw WebDAVFailure.changed }
            return listing
        }
    }

    public func setFavorite(_ enabled: Bool, on item: WebDAVItem, in expected: WebDAVFolderPage,
                            confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> WebDAVFavoriteOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard let row = page.favoriteResource(for: item) else { throw WebDAVFailure.changed }
        return try await run(deliveringSettlement: true) {
            try await connection.dav.setFavorite(enabled, on: row, confirming: current)
        }
    }

    public func nextcloudBrowserAddress(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> URL {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, !displayed.folder.isTrash, !displayed.folder.isMetadataSearch,
              let target = displayed.items.first(where: { $0.id == item.id })?.resource else { throw WebDAVFailure.changed }
        let address = try await run {
            try await connection.checkSearchScope(displayed.folder)
            let address = try await connection.dav.nextcloudBrowserAddress(for: target, requiringFavorite: displayed.folder.isFavorites)
            try await connection.checkSearchScope(displayed.folder)
            return address
        }
        _ = try checkedFolderPage(expected)
        return address
    }

    public func nextcloudFolderAddress(in expected: WebDAVFolderPage) async throws -> URL {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canOpenFolderInNextcloud, let target = displayed.observedFolder,
              target.isFolder, target.path == displayed.folder.path else { throw WebDAVFailure.changed }
        let address = try await run {
            try await connection.dav.nextcloudBrowserAddress(for: target, requiringFavorite: false)
        }
        _ = try checkedFolderPage(expected)
        return address
    }

    public func nextcloudTrashAddress(highlighting item: WebDAVItem? = nil, in expected: WebDAVFolderPage) async throws -> URL {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canOpenNextcloudTrashInBrowser else { throw WebDAVFailure.changed }
        let target = item.flatMap(displayed.nextcloudTrashLinkTarget(for:))
        guard item == nil || target != nil else { throw WebDAVFailure.changed }
        let address = try await run { try await connection.dav.nextcloudTrashBrowserAddress(highlighting: target) }
        _ = try checkedFolderPage(expected)
        return address
    }

    public func personalSpaceBrowserAddress(for item: WebDAVItem?, in expected: WebDAVFolderPage) async throws -> URL {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard let target = displayed.personalSpaceLinkResources(for: item) else { throw WebDAVFailure.changed }
        let project = connection.project == nil ? nil : connection.fileDownloadScope
        guard connection.project == nil || project != nil && project == displayed.personalFolderScope else { throw WebDAVFailure.changed }
        let address = try await run {
            try await connection.dav.personalSpaceBrowserAddress(for: target.item, in: target.parent,
                provider: connection.provider, project: project)
        }
        _ = try checkedFolderPage(expected)
        return address
    }

    /// Validate a row against the page that currently owns it before opening
    /// its child folder. Back and Forward use their previously checked routes.
    public func openFolder(_ item: WebDAVItem, from expected: WebDAVFolderPage) async throws -> WebDAVFolderPage {
        let (connection, page) = try checkedFolderPage(expected)
        guard !page.folder.isMetadataSearch, let row = page.items.first(where: { $0.id == item.id }), let resource = row.resource,
              let folder = row.folder else { throw WebDAVFailure.changed }
        if page.folder.isFiles { return try await list(folder) }
        let listing = try await run {
            try await connection.checkSearchScope(page.folder)
            let listed = try await connection.dav.list(folder.path)
            guard resource.matchesFolder(listed.subject), !page.folder.isFavorites || listed.subject.isFavorite == true else {
                throw WebDAVFailure.changed
            }
            try await connection.checkSearchScope(page.folder)
            return listed
        }
        let loaded = connection.page(for: listing)
        self.page = loaded
        return loaded
    }

    public func readText(_ item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> TextDocumentValue {
        let (connection, _, resource) = try checkedItem(item, in: expected)
        let body = try await run {
            try await connection.checkSearchScope(expected.folder)
            let body = try await connection.dav.readFile(resource, upTo: Self.maximumTextBytes, requiringFavorite: expected.folder.isFavorites)
            try await connection.checkSearchScope(expected.folder)
            return body
        }
        _ = try checkedItem(item, in: expected)
        do { return try TextDocumentValue.original(body) }
        catch { throw WebDAVFailure.unsupportedText }
    }

    public func validateTextSelection(_ item: WebDAVItem, in expected: WebDAVFolderPage) async throws {
        let (connection, _, file) = try checkedItem(item, in: expected)
        let binding = connection.dav.fileVersionBinding
        guard expected.folder.isFiles, file.canReadFile(upTo: Self.maximumTextBytes, binding: binding)
        else { throw WebDAVFailure.unsupportedText }
        try await run {
            let current = try await connection.dav.inspect(file.path, collection: false)
            guard file.matchesFileVersion(current, binding: binding) else { throw WebDAVFailure.changed }
        }
        _ = try checkedItem(item, in: expected)
    }

    public func readTextForEditing(_ item: WebDAVItem, in expected: WebDAVFolderPage) async throws
        -> (contents: TextDocumentValue, draft: WebDAVEditorDraft?) {
        try await readTextForDraft(item, in: expected, allowsOriginalSave: true)
    }

    private func readTextForDraft(_ item: WebDAVItem, in expected: WebDAVFolderPage, allowsOriginalSave: Bool) async throws
        -> (contents: TextDocumentValue, draft: WebDAVEditorDraft?) {
        let (connection, row, file) = try checkedItem(item, in: expected)
        if allowsOriginalSave, permitsOriginalSave(on: .openCloud), expected.allowsOpenCloudOriginalSave, let parent = expected.observedFolder,
           file.canUpdateOriginal(on: .openCloud), file.path.count == 1, WebDAVFolderIntent.validName(file.name) {
            let bytes: Data
            do { bytes = try await run { try await OpenCloudOriginalSave.readDraft(file, in: parent, using: connection.dav) } }
            catch WebDAVFailure.originalSaveUnavailable {
                return (try await readText(row, in: expected), nil)
            }
            _ = try checkedItem(row, in: expected)
            guard let contents = try? TextDocumentValue.original(bytes) else { throw WebDAVFailure.unsupportedText }
            return (contents, .init(folder: expected.folder, parent: parent, file: file, digest: WebDAVOriginalSaveIntent.digest(bytes)))
        }
        let ownCloud = connection.provider == .ownCloudServer && expected.canUploadOwnCloudFile
            && (allowsOriginalSave || expected.canDraftEarlierVersion(of: row))
        let originalSaveAllowed = allowsOriginalSave && (connection.provider != .ownCloudServer
            || permitsOriginalSave(on: .ownCloudServer) && file.canUpdateOriginal(on: .ownCloudServer))
        guard expected.canCreateFileCopy || ownCloud, let parent = expected.observedFolder,
              file.canReadOriginal(on: connection.provider), file.path.dropLast().elementsEqual(parent.path) else {
            return (try await readText(row, in: expected), nil)
        }
        let client = connection.dav
        let (body, bound) = try await run {
            if ownCloud, !(try await Self.matchesOwnedDraft(parent, file: file, using: client, requiresUpdate: originalSaveAllowed)) {
                guard allowsOriginalSave else { throw WebDAVFailure.changed }
                return (try await client.readFile(file, upTo: Self.maximumTextBytes), false)
            }
            try await Self.checkCopyParent(parent, using: client)
            let body = try await client.readFile(file, upTo: Self.maximumTextBytes,
                unsharedExport: ownCloud ? .ownCloudServer : .classic)
            try await Self.checkCopyParent(parent, using: client)
            if ownCloud {
                return (body, try await Self.matchesOwnedDraft(parent, file: file, using: client, requiresUpdate: originalSaveAllowed))
            }
            return (body, true)
        }
        _ = try checkedItem(row, in: expected)
        guard let contents = try? TextDocumentValue.original(body) else { throw WebDAVFailure.unsupportedText }
        return (contents, bound ? .init(folder: expected.folder, parent: parent, file: file,
            digest: Data(SHA256.hash(data: body)), allowsOriginalSave: originalSaveAllowed) : nil)
    }

    private static func matchesOwnedDraft(_ parent: WebDAVResource, file: WebDAVResource, using client: WebDAVClient,
                                          requiresUpdate: Bool) async throws -> Bool {
        do {
            guard let folder = try await client.inspectOwnedClassicResource(parent.path, folder: true, on: .ownCloudServer),
                  parent.matchesFolder(folder), folder.canCreateChildFile,
                  let current = try await client.inspectOwnedClassicResource(file.path, folder: false, on: .ownCloudServer),
                  current.canReadOriginal(on: .ownCloudServer), !requiresUpdate || current.canUpdateOriginal(on: .ownCloudServer),
                  file.matchesFileVersion(current) else { return false }
            return true
        } catch WebDAVFailure.changed { return false }
    }

    public func readDraftOriginal(_ draft: WebDAVEditorDraft, in expected: WebDAVFolderPage) async throws -> TextDocumentValue {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard draft.showsCurrentOriginal(in: displayed) else { throw WebDAVFailure.changed }
        let bytes = try await run { try await draft.readCurrentOriginal(using: connection.dav) }
        _ = try checkedFolderPage(expected)
        guard let value = try? TextDocumentValue.original(bytes) else { throw WebDAVFailure.unsupportedText }
        return value
    }

    public func oneDriveCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage) throws -> WebDAVCopySource {
        try copySource(item, in: expected, upTo: OneDriveUploadSelection.maximumBytes)
    }

    public func amazonS3CopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage) throws -> WebDAVCopySource {
        guard expected.folder.provider == .nextcloud else { throw WebDAVFailure.unsupportedFile }
        return try copySource(item, in: expected, upTo: S3UploadSource.maximumBytes)
    }

    public func dropboxCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage) throws -> WebDAVCopySource {
        guard expected.folder.provider == .nextcloud else { throw WebDAVFailure.unsupportedFile }
        return try copySource(item, in: expected, upTo: DropboxUploadSelection.maximumBytes)
    }

    public func nextcloudCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: WebDAVFolderPage)
        throws -> WebDAVCopySource {
        guard expected.canCopyToNextcloudFolder(item, destination: destination) else { throw WebDAVFailure.fileCopyUnavailable }
        return try copySource(item, in: expected, upTo: NextcloudUploadSource.maximumSingleFileBytes)
    }

    public func nextcloudFolderCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: WebDAVFolderPage)
        async throws -> NextcloudFolderCopySource {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCopyFolderToNextcloudFolder(item, destination: destination) else { throw WebDAVFailure.fileCopyUnavailable }
        return try await captureNextcloudFolderCopy(item, in: displayed, on: connection, destination: destination.id)
    }

    public func nextcloudFolderDuplicationSource(_ item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> NextcloudFolderCopySource {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canDuplicateNextcloudFolder(item) else { throw WebDAVFailure.fileCopyUnavailable }
        return try await captureNextcloudFolderCopy(item, in: displayed, on: connection, destination: displayed.id)
    }

    @_spi(ApplicationOwnership)
    public func oneDriveFolderCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: OneDrivePage)
        async throws -> NextcloudOneDriveFolderCopy {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCopyFolderToOneDrive(item), destination.canUploadFolder else { throw OneDriveFailure.changesUnavailable }
        let source: NextcloudFolderCopySource
        do {
            source = try await captureNextcloudFolderCopy(item, in: displayed, on: connection,
                destination: destination.id, maximumSubfolderDepth: 0)
        } catch WebDAVFailure.folderPaneCopyUnavailable {
            throw OneDriveFailure.invalidConnectedFolder
        }
        guard source.files.allSatisfy({ $0.bytes > 0 }),
              CloudUploadGroup.valid(source.files, minimum: 0, acceptsName: OneDrivePublicationIntent.validName,
                  matches: OneDrivePublicationIntent.matches) else { throw OneDriveFailure.invalidConnectedFolder }
        return .init(folder: source)
    }

    @_spi(ApplicationOwnership)
    public func dropboxFolderCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: DropboxPage)
        async throws -> NextcloudFolderCopySource {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCopyFolderToDropbox(item), destination.canCreateItems else { throw DropboxFailure.newItemsUnavailable }
        let source: NextcloudFolderCopySource
        do {
            source = try await captureNextcloudFolderCopy(item, in: displayed, on: connection,
                destination: destination.id, maximumSubfolderDepth: 0)
        } catch WebDAVFailure.folderPaneCopyUnavailable {
            throw DropboxFailure.invalidUploadFolder
        }
        guard CloudUploadGroup.valid(source.files, minimum: 0,
            acceptsName: { DropboxSession.acceptsNewName($0, kind: .uploadedFile) }, matches: DropboxPublicationIntent.matchesName)
        else { throw DropboxFailure.invalidUploadFolder }
        return source
    }

    @_spi(ApplicationOwnership)
    public func googleDriveFolderCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: GoogleDriveFolderPage)
        async throws -> NextcloudFolderCopySource {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCopyFolderToGoogleDrive(item), destination.canReceiveConnectedCopy else {
            throw WebDAVFailure.folderPaneCopyUnavailable
        }
        let source = try await captureNextcloudFolderCopy(item, in: displayed, on: connection,
            destination: destination.id, maximumSubfolderDepth: 0)
        guard source.logicalBytes <= 16 << 20,
              CloudUploadGroup.valid(source.files, minimum: 0, acceptsName: GoogleDriveCopyHistory.validName,
                matches: { $0.utf8.elementsEqual($1.utf8) }) else { throw WebDAVFailure.folderPaneCopyUnavailable }
        return source
    }

    private func captureNextcloudFolderCopy(_ item: WebDAVItem, in displayed: WebDAVFolderPage, on connection: Connection,
                                            destination: UUID, maximumSubfolderDepth: Int = 1) async throws -> NextcloudFolderCopySource {
        guard let selected = displayed.downloadFolderResources(for: item) else { throw WebDAVFailure.fileCopyUnavailable }
        let snapshot = try await run {
            try await connection.dav.captureFolderDownload(selected.folder, in: selected.parent, scope: .unshared(.classic),
                allowingStaging: false, maximumSubfolderDepth: maximumSubfolderDepth)
        }
        _ = try checkedFolderPage(displayed)
        let files = snapshot.files.compactMap { file -> CloudUploadGroup.File<WebDAVResource>? in
            guard let count = file.byteCount, (0...Int64(CloudUploadGroupReport.maximumFileBytes)).contains(count) else { return nil }
            return .init(name: file.name, bytes: Int(count), source: file)
        }
        let subfolders = snapshot.collections.dropFirst()
        guard subfolders.count <= NextcloudFolderCopySource.maximumSubfolders,
              subfolders.allSatisfy({ WebDAVFolderIntent.validName($0.name) && $0.path.dropLast().elementsEqual(snapshot.folder.path) }),
              files.count == snapshot.files.count, files.count <= CloudUploadGroupReport.maximumFiles,
              files.allSatisfy({ Self.acceptsFileCopyName($0.name) })
        else { throw WebDAVFailure.folderPaneCopyUnavailable }
        return .init(session: self, page: displayed, item: item, destinationPage: destination,
            maximumSubfolderDepth: maximumSubfolderDepth, snapshot: snapshot, files: files)
    }

    enum FolderCopyRead: Sendable { case none, all, file(Int) }

    func checkedNextcloudFolderCopy(_ source: NextcloudFolderCopySource, reading: FolderCopyRead, inWriter: Bool,
        boundary: ContinuousClock.Instant, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> [Data] {
        let (connection, displayed) = try checkedFolderPage(source.page)
        guard source.session === self, let selected = displayed.downloadFolderResources(for: source.item) else {
            throw WebDAVFailure.changed
        }
        let client = connection.dav
        let check: @Sendable () async throws -> [Data] = {
            func requireCurrent() async throws {
                try Task.checkCancellation()
                guard await current(), ContinuousClock.now < boundary else { throw WebDAVFailure.changed }
            }
            func recheck() async throws {
                try await requireCurrent()
                let fresh = try await client.captureFolderDownload(selected.folder, in: selected.parent, scope: .unshared(.classic),
                    allowingStaging: false, maximumSubfolderDepth: source.maximumSubfolderDepth)
                guard source.snapshot.matches(fresh) else { throw WebDAVFailure.changed }
                try await requireCurrent()
            }
            try await recheck()
            let indices: Range<Int>
            switch reading {
            case .none: return []
            case .all: indices = source.files.indices
            case .file(let index):
                guard source.files.indices.contains(index) else { throw WebDAVFailure.changed }
                indices = index..<(index + 1)
            }
            var contents: [Data] = []
            for index in indices {
                try await requireCurrent()
                let file = source.files[index]
                let bytes = try await client.readFile(file.source, upTo: file.bytes, unsharedExport: .classic, confirming: current)
                guard bytes.count == file.bytes else { throw WebDAVFailure.changed }
                contents.append(bytes)
            }
            try await recheck()
            return contents
        }
        // A duplicate already owns this session's one mutation slot.
        let result = if inWriter { try await check() } else { try await run(check) }
        _ = try checkedFolderPage(source.page)
        return result
    }

    private func copySource(_ item: WebDAVItem, in expected: WebDAVFolderPage, upTo limit: Int) throws -> WebDAVCopySource {
        let (_, page) = try checkedFolderPage(expected)
        guard let resources = page.copyResources(for: item, upTo: limit), let bytes = resources.file.byteCount else {
            throw WebDAVFailure.unsupportedFile
        }
        return .init(session: self, page: page, item: item, byteCount: Int(bytes))
    }

    fileprivate func readConnectedCopy(_ source: WebDAVCopySource) async throws -> Data {
        guard !source.requiresNextcloudCopyStaging else { throw WebDAVFailure.uploadStagingUnavailable }
        let (connection, page) = try checkedFolderPage(source.page)
        guard let resources = page.copyResources(for: source.item, upTo: source.byteCount),
              resources.file.byteCount == Int64(source.byteCount) else { throw WebDAVFailure.changed }
        let bytes = try await run {
            try await Self.checkCopyParent(resources.parent, using: connection.dav)
            let bytes = try await connection.dav.readFile(resources.file, upTo: source.byteCount, unsharedExport: .classic)
            try await Self.checkCopyParent(resources.parent, using: connection.dav)
            return bytes
        }
        _ = try checkedFolderPage(source.page)
        return bytes
    }

    private func stageConnectedNextcloudCopy(_ source: WebDAVCopySource, into spool: ProviderTransferSpool,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        receivedBytes: @escaping @Sendable (Int, Int) async -> Void) async throws -> ProviderStagedTransferBody {
        let (connection, page) = try checkedFolderPage(source.page)
        guard source.requiresNextcloudCopyStaging,
              let resources = page.copyResources(for: source.item, upTo: NextcloudUploadSource.maximumSingleFileBytes),
              resources.file.byteCount == Int64(source.byteCount) else { throw WebDAVFailure.changed }
        let staged = try await run {
            try await connection.dav.receiveCheckedFile(resources.file, in: resources.parent, into: spool,
                scope: .classic, whileCurrent: current, receivedBytes: receivedBytes)
            return try await spool.seal(expectedSHA256: nil)
        }
        _ = try checkedFolderPage(source.page)
        return staged
    }

    fileprivate func checkConnectedCopy(_ source: WebDAVCopySource) async throws {
        let (connection, page) = try checkedFolderPage(source.page)
        guard let resources = page.copyResources(for: source.item, upTo: source.byteCount),
              resources.file.byteCount == Int64(source.byteCount) else { throw WebDAVFailure.changed }
        try await run {
            try await Self.checkCopyParent(resources.parent, using: connection.dav)
            let file = try await connection.dav.inspect(resources.file.path, collection: false)
            guard file.canExportUnsharedFile, resources.file.matchesFileVersion(file) else { throw WebDAVFailure.changed }
        }
        _ = try checkedFolderPage(source.page)
    }

    private static func checkCopyParent(_ parent: WebDAVResource, using dav: WebDAVClient) async throws {
        let current = try await dav.inspect(parent.path, collection: true)
        guard current.isIdentifiedUnsharedFolder, parent.matchesFolder(current) else { throw WebDAVFailure.changed }
    }

    public func sharingDetails(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> NextcloudSharingDetails {
        let (connection, resource) = try nextcloudSharingSource(for: item, in: expected)
        let report = try await run { try await connection.dav.inspectNextcloudSharing(resource) }
        _ = try checkedFolderPage(expected)
        return report
    }

    public func nextcloudComments(for item: WebDAVItem, in expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> NextcloudComments {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, let source = page.nextcloudFileReportSource(for: item)
        else { throw WebDAVFailure.commentsUnavailable }
        let report = try await run {
            try await connection.dav.nextcloudComments(for: source.selected, in: source.parent, confirming: current)
        }
        _ = try checkedFolderPage(expected)
        return report
    }

    public func nextcloudItemActivity(for item: WebDAVItem, in expected: WebDAVFolderPage,
                                     confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> NextcloudItemActivity {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, let source = page.nextcloudFileReportSource(for: item)
        else { throw WebDAVFailure.itemActivityUnavailable }
        let report = try await run {
            try await connection.dav.nextcloudItemActivity(for: source.selected, in: source.parent, confirming: current)
        }
        _ = try checkedFolderPage(expected)
        return report
    }

    public func postNextcloudComment(_ message: String, on item: WebDAVItem, in expected: WebDAVFolderPage,
        confirming submit: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudComments.PostOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, page.canPostNextcloudComment(on: item),
              let source = page.nextcloudFileReportSource(for: item) else { throw WebDAVFailure.commentsUnavailable }
        return try await run(deliveringSettlement: true) {
            try await connection.dav.postNextcloudComment(message, for: source.selected, in: source.parent, confirming: submit)
        }
    }

    public func classicPublicLinkChoices(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> ClassicPublicLinkChoices {
        let (connection, page) = try checkedFolderPage(expected)
        guard let resource = page.classicPublicLinkResource(for: item) else { throw WebDAVFailure.sharingUnavailable }
        let links = try await run { try await connection.dav.classicPublicLinks(for: resource, on: connection.provider) }
        _ = try checkedFolderPage(expected)
        return .init(links, pageID: expected.id, itemID: item.id)
    }

    public func classicPublicLink(_ choice: UUID, from choices: ClassicPublicLinkChoices, for item: WebDAVItem,
                                  in expected: WebDAVFolderPage) async throws -> URL {
        guard choices.pageID == expected.id, choices.itemID == item.id,
              let link = choices.entries.first(where: { $0.id == choice })?.link else { throw WebDAVFailure.changed }
        let (connection, page) = try checkedFolderPage(expected)
        guard let resource = page.classicPublicLinkResource(for: item) else { throw WebDAVFailure.sharingUnavailable }
        let current = try await run { try await connection.dav.classicPublicLinks(for: resource, on: connection.provider) }
        _ = try checkedFolderPage(expected)
        guard current.contains(link) else { throw WebDAVFailure.changed }
        return link.address
    }

    private func nextcloudSharingSource(for item: WebDAVItem, in expected: WebDAVFolderPage) throws -> (Connection, WebDAVResource) {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, page.folder.isFiles,
              let row = page.items.first(where: { $0.id == item.id }), let resource = row.resource,
              resource.path.dropLast().elementsEqual(page.folder.path), resource.nextcloudBrowserFileID != nil
        else { throw WebDAVFailure.sharingUnavailable }
        return (connection, resource)
    }

    public func openCloudSharingDetails(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> OpenCloudReportedSharing {
        let (connection, page) = try checkedFolderPage(expected)
        guard let resources = page.openCloudSharingResources(for: item) else { throw WebDAVFailure.sharingUnavailable }
        let details = try await run { try await connection.dav.inspectOpenCloudSharing(resources.selected, parent: resources.parent) }
        _ = try checkedFolderPage(expected)
        return details
    }

    public func readImage(_ item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> CloudRasterSnapshot {
        let (connection, row, resource) = try checkedItem(item, in: expected)
        guard row.canPreviewImage else { throw ArchiveImagePreviewFailure.invalidImage }
        let snapshot = try await run {
            try await connection.checkSearchScope(expected.folder)
            let bytes = try await connection.dav.readFile(resource, upTo: CloudRasterSnapshot.maximumBytes,
                requiringFavorite: expected.folder.isFavorites)
            try await connection.checkSearchScope(expected.folder)
            return try await CloudRasterSnapshot.decode(bytes, named: row.name)
        }
        _ = try checkedItem(item, in: expected)
        return snapshot
    }

    public func versionHistory(for item: WebDAVItem, in expected: WebDAVFolderPage) async throws -> WebDAVVersionHistory {
        let (connection, selected, resource) = try checkedItem(item, in: expected)
        guard expected.canBrowseVersions(of: selected) else {
            throw WebDAVFailure.versionHistoryUnavailable
        }
        let report = try await run { try await connection.dav.listVersions(of: resource, on: connection.provider) }
        _ = try checkedItem(item, in: expected)
        let staging: WebDAVUnsharedExport? = if connection.provider != .ownCloudServer,
            let scope = connection.stagedDownloadScope, let parent = expected.observedFolder,
            scope.admitsFolder(parent), scope.admitsFile(resource), connection.provider == .nextcloud || !report.isIncomplete { scope }
        else { nil }
        return .init(fileName: selected.name, versions: report.rows, isIncomplete: report.isIncomplete,
                     canCompare: selected.canReadText, labelBefore: expected.canLabelNextcloudVersions(of: selected) ? resource.modifiedAt : nil,
                     stagedDownloadScope: staging,
                     itemID: selected.id, pageID: expected.id)
    }

    public func labelNextcloudVersion(id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage,
        as label: String, recording records: NextcloudVersionLabelHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudVersionLabelOutcome {
        let (connection, file, version) = try checkedVersion(id, from: history, in: expected, upTo: .max)
        guard expected.canReviewNextcloudVersionLabels, let selected = expected.items.first(where: { $0.id == history.itemID }),
              expected.canLabelNextcloudVersions(of: selected), history.canLabel(version), connection.provider == .nextcloud,
              let parent = expected.observedFolder, let parentID = parent.fileID, let parentInstance = parent.instanceFileID,
              let fileID = file.fileID, let instance = file.instanceFileID, let tag = version.etag, let bytes = version.byteCount,
              file.modifiedAt.map({ version.timestamp < $0 }) == true, NextcloudVersionLabelHistory.acceptsLabel(label)
        else { throw WebDAVFailure.versionLabelUnavailable }
        let after = NextcloudVersionLabelIntent.digest(label), before = version.label.map(NextcloudVersionLabelIntent.digest)
        guard before != after else { throw WebDAVFailure.versionLabelUnavailable }
        let client = connection.dav
        let intent = NextcloudVersionLabelIntent(formatVersion: 1, id: UUID(),
            account: try WebDAVFolderIntent.accountBinding(client, provider: .nextcloud), folder: parent.path,
            parentID: parentID, parentInstance: parentInstance, name: history.fileName, fileID: fileID, instance: instance,
            revision: version.id, revisionTag: tag, byteCount: bytes, before: before, after: after)
        try intent.validate()
        return try await run(deliveringSettlement: true) {
            @Sendable func requireOriginalLabel() async throws {
                guard let observed = try await client.inspectNextcloudVersionLabel(intent, matching: file),
                      observed.label.map(NextcloudVersionLabelIntent.digest) == before, await current() else { throw WebDAVFailure.changed }
            }
            guard await current() else { throw WebDAVFailure.changed }
            try await requireOriginalLabel()
            let held = try await records.add(intent)
            defer { withExtendedLifetime(held) {} }
            var submitted = false
            do {
                try await requireOriginalLabel()
                let request = try client.nextcloudVersionLabelRequest(label, for: intent)
                try Task.checkCancellation()
                submitted = true
                let accepted = try await client.submitNextcloudVersionLabel(request, for: intent)
                if !accepted {
                    return (try? await records.retire(held)) != nil ? .changed : .notSubmittedWithLocalRecord
                }
                guard let confirmed = try await client.inspectNextcloudVersionLabel(intent, matching: file),
                      confirmed.label.map(NextcloudVersionLabelIntent.digest) == after else { return .needsReview }
                return (try? await records.retire(held)) != nil ? .verified : .verifiedWithLocalRecord
            } catch {
                if submitted { return .needsReview }
                let retired = await Task.detached(priority: .utility) {
                    do { try await records.retire(held); return true }
                    catch { return false }
                }.value
                if !retired { return .notSubmittedWithLocalRecord }
                throw error
            }
        }
    }

    public func pendingNextcloudVersionLabels(in expected: WebDAVFolderPage, history: NextcloudVersionLabelHistory)
        async throws -> [NextcloudVersionLabelReview] {
        let (_, page, account) = try checkedNextcloudVersionLabelPage(expected)
        let records = try await history.pending(account: account)
        _ = try checkedNextcloudVersionLabelPage(expected)
        return page.folder.isRoot ? records : records.filter { $0.intent.folder == page.folder.path }
    }

    public func checkNextcloudVersionLabel(_ review: NextcloudVersionLabelReview, in expected: WebDAVFolderPage,
        history: NextcloudVersionLabelHistory) async throws -> NextcloudVersionLabelReviewState {
        let (connection, page, account) = try checkedNextcloudVersionLabelPage(expected)
        let intent = review.intent
        guard intent.account == account else { throw WebDAVFailure.changed }
        guard page.folder.path == intent.folder else { return .openOriginalFolder }
        guard page.observedFolder.map(intent.matchesParent) == true else { return .originalUnavailable }
        let outcome: NextcloudVersionLabelReviewState = try await run {
            let held = try await history.reserve(review)
            defer { withExtendedLifetime(held) {} }
            do {
                guard let version = try await connection.dav.inspectNextcloudVersionLabel(intent) else { return .originalUnavailable }
                return version.label.map(NextcloudVersionLabelIntent.digest) == intent.after ? .matchingLabel : .differentLabel
            } catch WebDAVFailure.changed { return .originalUnavailable }
        }
        _ = try checkedNextcloudVersionLabelPage(expected)
        return outcome
    }

    public func clearNextcloudVersionLabel(_ review: NextcloudVersionLabelReview, in expected: WebDAVFolderPage,
        history: NextcloudVersionLabelHistory) async throws {
        let (_, page, account) = try checkedNextcloudVersionLabelPage(expected)
        guard review.intent.account == account, page.folder.isRoot || page.folder.path == review.intent.folder
        else { throw WebDAVFailure.changed }
        try await run {
            let held = try await history.reserve(review)
            try Task.checkCancellation()
            try await history.retire(held)
        }
    }

    private func checkedNextcloudVersionLabelPage(_ expected: WebDAVFolderPage) throws -> (Connection, WebDAVFolderPage, Data) {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, page.canReviewNextcloudVersionLabels else { throw WebDAVFailure.versionLabelUnavailable }
        return (connection, page, try WebDAVFolderIntent.accountBinding(connection.dav, provider: .nextcloud))
    }

    public func readTextVersion(id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage)
        async throws -> TextDocumentValue {
        let (connection, resource, version) = try checkedVersion(id, from: history, in: expected)
        let bytes = try await run { try await connection.dav.readVersion(version, of: resource, on: connection.provider) }
        _ = try checkedVersion(id, from: history, in: expected)
        do { return try TextDocumentValue.original(bytes) }
        catch { throw WebDAVFailure.unsupportedText }
    }

    /// Seed a historical draft and bind its comparison/new-copy actions to
    /// the separately witnessed current original on the same checked page.
    public func readVersionForLocalDraft(id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage)
        async throws -> (contents: TextDocumentValue, original: WebDAVEditorDraft) {
        let (connection, resource, _) = try checkedVersion(id, from: history, in: expected)
        guard history.canCompare, resource.canReadOriginal(on: connection.provider), let page,
              let selected = page.items.first(where: { $0.id == history.itemID }), page.canDraftEarlierVersion(of: selected) else {
            throw WebDAVFailure.fileCopyUnavailable
        }
        let earlier = try await readTextVersion(id: id, from: history, in: expected)
        let current = try await readTextForDraft(selected, in: expected, allowsOriginalSave: false)
        _ = try checkedVersion(id, from: history, in: expected)
        guard let original = current.draft else { throw WebDAVFailure.changed }
        return (earlier, original)
    }

    public func compareTextVersion(id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage)
        async throws -> WebDAVVersionComparison {
        guard history.canCompare else { throw WebDAVFailure.unsupportedFile }
        let (connection, resource, version) = try checkedVersion(id, from: history, in: expected)
        let (saved, current) = try await run {
            try await connection.dav.compareVersion(version, to: resource, on: connection.provider, limit: Self.maximumTextBytes)
        }
        _ = try checkedVersion(id, from: history, in: expected)
        do { return .init(saved: try TextDocumentValue.original(saved), current: try TextDocumentValue.original(current)) }
        catch { throw WebDAVFailure.unsupportedText }
    }

    public func restoreEarlierNextcloudText(id: String, from versions: WebDAVVersionHistory, in expected: WebDAVFolderPage,
        history: WebDAVOriginalSaveHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws
        -> WebDAVOriginalSaveOutcome {
        let (connection, file, version) = try checkedVersion(id, from: versions, in: expected)
        let (_, displayed) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, permitsOriginalSave(on: .nextcloud), history.provider == .nextcloud,
              let item = displayed.items.first(where: { $0.id == versions.itemID }),
              displayed.canRestoreEarlierNextcloudText(of: item), let parent = displayed.observedFolder,
              versions.canRestoreText(version), let modified = file.modifiedAt, version.timestamp < modified else {
            throw WebDAVFailure.originalSaveUnavailable
        }
        guard await current() else { throw WebDAVFailure.changed }
        let result = try await run {
            try await connection.dav.compareVersion(version, to: file, on: .nextcloud, limit: Self.maximumTextBytes)
        }
        guard let saved = try? TextDocumentValue.original(result.0), (try? TextDocumentValue.original(result.1)) != nil else {
            throw WebDAVFailure.unsupportedText
        }
        guard await current() else { throw WebDAVFailure.changed }
        _ = try checkedVersion(id, from: versions, in: displayed)
        let opened = WebDAVEditorDraft(folder: displayed.folder, parent: parent, file: file, digest: WebDAVOriginalSaveIntent.digest(result.1))
        return try await saveOriginalDraft(saved, of: opened, in: displayed, history: history,
            earlierVersionID: version.id, confirming: current).outcome
    }

    public func prepareVersionDownload(id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        stagingIn stateDirectory: URL? = nil, receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let maximum = history.stagedDownloadScope == nil ? Self.maximumDownloadBytes : Self.maximumStagedDownloadBytes
        let (connection, resource, version) = try checkedVersion(id, from: history, in: expected, upTo: maximum)
        guard history.canDownload(version, stagingAvailable: stateDirectory != nil) else { throw WebDAVFailure.unsupportedFile }
        let name = destination.lastPathComponent, parent = destination.deletingLastPathComponent()
        let (target, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name])
            guard await current() else { throw FileOperationFailure.sourceChanged }
            if version.canDownload {
                let bytes = try await connection.dav.readVersion(version, of: resource, on: connection.provider, upTo: Self.maximumDownloadBytes)
                return (target, CloudDownloadProducer(body: bytes, access: access))
            }
            guard let scope = history.stagedDownloadScope, connection.stagedDownloadScope == scope,
                  let stateDirectory, let folder = expected.observedFolder, let count = version.byteCount else { throw WebDAVFailure.changed }
            let spool = try await ProviderTransferSpool.openWebDAVDownload(in: stateDirectory, expectedBytes: Int(count),
                provider: connection.provider, kind: .earlierVersion)
            do {
                let staged = try await connection.dav.receiveStagedVersion(version, of: resource, in: folder,
                    on: connection.provider, scope: scope, into: spool,
                    whileCurrent: current, receivedBytes: receivedBytes)
                return (target, CloudDownloadProducer(staged: staged, access: access))
            } catch {
                await spool.closeAndDrain()
                throw error
            }
        }
        return try await prepareCheckedDownload(producer, in: target, named: name, using: operations) {
            _ = try checkedVersion(id, from: history, in: expected, upTo: maximum)
            guard await current() else { throw FileOperationFailure.sourceChanged }
        }
    }

    public func copyEarlierVersionOnServer(id: String, from versions: WebDAVVersionHistory, named name: String,
        in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let limit = CloudUploadGroupReport.maximumFileBytes
        let (connection, original, version) = try checkedVersion(id, from: versions, in: expected, upTo: limit)
        let (_, displayed) = try checkedFolderPage(expected)
        guard !versions.isIncomplete, version.canCopyOnServer, let byteCount = version.byteCount,
              history.provider == connection.provider,
              let scope = displayed.earlierVersionCopyScope(itemID: versions.itemID), scope.provider == connection.provider,
              let parent = displayed.observedFolder, Self.acceptsUnusedSiblingName(name, differingFrom: original.name)
        else { throw WebDAVFailure.fileCopyUnavailable }
        let read: @Sendable () async throws -> Data = {
            guard await current() else { throw WebDAVFailure.changed }
            try await Self.checkCopyParent(parent, using: connection.dav)
            let bytes = try await connection.dav.readVersion(version, of: original, on: scope.provider, upTo: limit, unsharedExport: scope)
            try await Self.checkCopyParent(parent, using: connection.dav)
            guard await current() else { throw WebDAVFailure.changed }
            return bytes
        }
        if scope == .ownCloudServer {
            return try await run(deliveringSettlement: true) {
                try await Self.publishCheckedOwnCloudFile(named: name, byteCount: Int(byteCount), in: displayed,
                    on: connection.dav, history: history, confirming: current, distinctFrom: original,
                    reading: read, preparingSource: { try Task.checkCancellation() })
            }
        }
        return try await createFileCopy(named: name, in: displayed, history: history, confirming: current, distinctFrom: original,
            reading: read, confirmingSource: { bytes in
                guard try await read() == bytes else { throw WebDAVFailure.changed }
            })
    }

    private func checkedVersion(_ id: String, from history: WebDAVVersionHistory, in expected: WebDAVFolderPage,
                                upTo limit: Int = WebDAVSession.maximumTextBytes) throws
        -> (Connection, WebDAVResource, WebDAVVersion) {
        try Task.checkCancellation()
        guard history.pageID == expected.id, let connection,
              connection.id == expected.folder.connectionID, expected.folder.isFiles,
              let page, page.id == expected.id, let selected = page.items.first(where: { $0.id == history.itemID }),
              page.canBrowseVersions(of: selected), let item = selected.resource,
              let version = history.versions.first(where: { $0.id == id && $0.canRead(upTo: limit) })
        else { throw WebDAVFailure.changed }
        return (connection, item, version)
    }

    public func checkStorage(in expected: WebDAVFolderPage) async throws -> WebDAVStorageStatus {
        guard let connection, connection.id == expected.folder.connectionID, connection.provider == expected.folder.provider,
              let page, page.id == expected.id, page.canCheckStorage, let folder = page.observedFolder
        else { throw WebDAVFailure.changed }
        return try await run {
            let observations = try await connection.dav.inspectStorage(page.folder.path)
            let matches = connection.provider.usesStandardDAV ? folder.matchesCollectionPath(observations) : folder.matchesFolder(observations)
            guard matches else { throw WebDAVFailure.changed }
            return .init(available: observations.quotaAvailable, usedBytes: observations.quotaUsed, provider: connection.provider)
        }
    }

    public func inspectFolderDownload(_ item: WebDAVItem, in expected: WebDAVFolderPage,
                                      allowingStaging: Bool = false) async throws -> WebDAVFolderDownload {
        let (connection, displayed) = try checkedFolderPage(expected)
        if let selected = displayed.trashFolderDownload(for: item) {
            let snapshot = try await run { try await connection.dav.captureNextcloudTrashFolder(selected) }
            _ = try checkedFolderPage(expected)
            return .init(pageID: displayed.id, itemID: item.id, contents: .trash(snapshot))
        }
        guard let source = displayed.downloadFolderResources(for: item),
              let scope = connection.folderReadScope else {
            throw WebDAVFailure.folderDownloadUnavailable
        }
        let supportsStaging = connection.canStageFolderRead(scope)
        let inventory: WebDAVFolderDownloadSnapshot
        do {
            inventory = try await run {
                try await connection.dav.captureFolderDownload(source.folder, in: source.parent, scope: scope,
                    allowingStaging: allowingStaging && supportsStaging)
            }
        } catch WebDAVFailure.folderDownloadSizeLimit where supportsStaging && !allowingStaging {
            throw WebDAVFailure.downloadStagingUnavailable
        }
        _ = try checkedFolderPage(expected)
        return .init(pageID: expected.id, itemID: item.id, contents: .live(inventory))
    }

    public func prepareFolderDownload(_ download: WebDAVFolderDownload, in expected: WebDAVFolderPage,
        to destination: URL, using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
        observing directorySelection: FileOperationSelection? = nil,
        stagingIn stateDirectory: URL? = nil,
        progress: (@MainActor @Sendable (Int) -> Void)? = nil,
        receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedDirectoryPlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (connection, displayed) = try checkedFolderPage(expected)
        guard download.pageID == displayed.id, let item = displayed.items.first(where: { $0.id == download.itemID }) else {
            throw WebDAVFailure.changed
        }
        if case .trash(let snapshot) = download.contents {
            guard displayed.trashFolderDownload(for: item) == snapshot.selected else { throw WebDAVFailure.changed }
            let name = destination.lastPathComponent
            let (target, producer): (LocalFilePublicationDirectory, CloudFolderDownloadProducer) = try await run {
                let target = try await operations.observeLocalPublicationDirectory(destination.deletingLastPathComponent(), chosenCloudRoots: chosenCloudRoots)
                try await operations.checkLocalFolderDownload(target, name: name,
                    longestPathBytes: snapshot.manifest.longestPathBytes, observing: directorySelection)
                func checkTree() async throws {
                    guard await current(),
                          try await connection.dav.captureNextcloudTrashFolder(snapshot.selected) == snapshot else {
                        throw WebDAVFailure.changed
                    }
                }
                try await checkTree()
                var contents: [CloudDownloadProducer] = []
                for (index, member) in snapshot.files.enumerated() {
                    let body = try await connection.dav.readNextcloudTrashTreeFile(member, in: snapshot.selected, confirming: current)
                    contents.append(.init(body: body, access: access))
                    await progress?(index + 1)
                }
                try await checkTree()
                return (target, .init(manifest: snapshot.manifest, contents: contents, access: access))
            }
            return try await prepareCheckedFolderDownload(producer, in: target, named: name, on: expected, using: operations, confirming: current)
        }
        guard case .live(let snapshot) = download.contents,
              let source = displayed.downloadFolderResources(for: item),
              let scope = connection.folderReadScope,
              snapshot.scope == scope else { throw WebDAVFailure.changed }
        let staging: URL?
        if download.requiresStaging {
            guard connection.canStageFolderRead(scope), let stateDirectory else {
                throw WebDAVFailure.downloadStagingUnavailable
            }
            staging = stateDirectory
        } else { staging = nil }
        let name = destination.lastPathComponent
        let (target, producer): (LocalFilePublicationDirectory, CloudFolderDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let parent = destination.deletingLastPathComponent()
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalFolderDownload(target, name: name,
                longestPathBytes: snapshot.manifest.longestPathBytes, observing: directorySelection)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            func checkInventory() async throws {
                let fresh = try await connection.dav.captureFolderDownload(source.folder, in: source.parent, scope: scope,
                    allowingStaging: staging != nil)
                guard snapshot.matches(fresh) else { throw WebDAVFailure.changed }
            }
            try await checkInventory()
            var contents: [CloudDownloadProducer] = []
            do {
                var completed = 0
                let total = Int(download.logicalBytes)
                for (index, item) in snapshot.files.enumerated() {
                    guard await current(), let length = item.byteCount,
                          let parent = snapshot.collections.first(where: { item.path.dropLast().elementsEqual($0.path) })
                    else { throw FileOperationFailure.sourceChanged }
                    let member: CloudDownloadProducer
                    if let staging, length > 0 {
                        let spool = try await ProviderTransferSpool.openWebDAVDownload(in: staging, expectedBytes: Int(length),
                            provider: connection.provider, kind: .folderMember)
                        do {
                            let before = completed
                            let report: @Sendable (Int, Int) async -> Void = { count, _ in await receivedBytes?(before + count, total) }
                            if let unshared = scope.unshared {
                                try await connection.dav.receiveCheckedFile(item, in: parent, into: spool, scope: unshared,
                                    whileCurrent: current, receivedBytes: report, folderMember: true)
                            } else {
                                try await connection.dav.receiveStandardFile(item, in: parent, into: spool, whileCurrent: current,
                                    receivedBytes: report, folderMember: true)
                            }
                            let body = try await spool.seal(expectedSHA256: nil)
                            member = CloudDownloadProducer(staged: body, access: access)
                        } catch {
                            await spool.closeAndDrain()
                            throw error
                        }
                    } else {
                        let body = if let unshared = scope.unshared {
                            try await connection.dav.readFile(item, upTo: CloudDownloadProducer.maximumBufferedBytes,
                                unsharedExport: unshared, projectParent: parent, confirming: current)
                        } else {
                            try await connection.dav.readStandardFolderFile(item, in: parent, whileCurrent: current)
                        }
                        member = CloudDownloadProducer(body: body, access: access)
                    }
                    contents.append(member)
                    completed += Int(length)
                    await progress?(index + 1)
                }
                try await checkInventory()
                return (target, .init(manifest: snapshot.manifest, contents: contents, access: access))
            } catch {
                for member in contents { await member.closeAndDrain() }
                throw error
            }
        }
        return try await prepareCheckedFolderDownload(producer, in: target, named: name, on: expected, using: operations, confirming: current)
    }

    private func prepareCheckedFolderDownload(_ producer: CloudFolderDownloadProducer, in target: LocalFilePublicationDirectory,
        named name: String, on expected: WebDAVFolderPage, using operations: RecoverableFileOperations,
        confirming current: @MainActor @Sendable () -> Bool) async throws -> ReceivedDirectoryPlan {
        let plan: ReceivedDirectoryPlan
        do {
            _ = try checkedFolderPage(expected)
            plan = try await operations.prepareLocalFolderDownload(target, name: name) { check in
                try check()
                return producer
            }
        } catch {
            await producer.closeAndDrain()
            throw error
        }
        do {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            _ = try checkedFolderPage(expected)
            return plan
        } catch {
            await operations.discardUnusedReceivedDirectory(plan)
            throw error
        }
    }

    public func prepareDownload(_ item: WebDAVItem, in expected: WebDAVFolderPage,
                                to destination: URL, using operations: RecoverableFileOperations,
                                chosenCloudRoots: [URL], retaining access: any Sendable,
                                observing directorySelection: FileOperationSelection? = nil,
                                stagingIn stateDirectory: URL? = nil,
                                receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                confirming current: @escaping @MainActor @Sendable () -> Bool = { true }) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (connection, listed, resource) = try checkedItem(item, in: expected)
        guard listed.canDownload else { throw WebDAVFailure.unsupportedFile }
        let name = destination.lastPathComponent
        let parent = destination.deletingLastPathComponent()
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: directorySelection)
            try await connection.checkSearchScope(expected.folder)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            if listed.requiresDownloadStaging {
                guard let stateDirectory else { throw WebDAVFailure.downloadStagingUnavailable }
                guard expected.folder.isFiles, !expected.isIncomplete, let folder = expected.observedFolder,
                      let length = resource.byteCount else { throw WebDAVFailure.changed }
                let scope = connection.fileDownloadScope
                guard scope != nil || connection.provider.usesStandardDAV else { throw WebDAVFailure.changed }
                let spool = try await ProviderTransferSpool.openWebDAVDownload(in: stateDirectory, expectedBytes: Int(length),
                    provider: connection.provider, kind: .selectedFile)
                do {
                    if let scope {
                        try await connection.dav.receiveCheckedFile(resource, in: folder, into: spool,
                            scope: scope, whileCurrent: current, receivedBytes: receivedBytes)
                    } else {
                        try await connection.dav.receiveStandardFile(resource, in: folder, into: spool,
                            whileCurrent: current, receivedBytes: receivedBytes)
                    }
                    let body = try await spool.seal(expectedSHA256: nil)
                    return (target, CloudDownloadProducer(staged: body, access: access))
                } catch {
                    await spool.closeAndDrain()
                    throw error
                }
            }
            let body: Data
            if connection.project != nil {
                guard let scope = connection.fileDownloadScope, let folder = expected.observedFolder else { throw WebDAVFailure.changed }
                body = try await connection.dav.readFile(resource, upTo: Self.maximumDownloadBytes,
                    unsharedExport: scope, projectParent: folder, confirming: current)
            } else {
                body = try await connection.dav.readFile(resource, upTo: Self.maximumDownloadBytes,
                    requiringFavorite: expected.folder.isFavorites)
            }
            try await connection.checkSearchScope(expected.folder)
            return (target, CloudDownloadProducer(body: body, access: access))
        }
        return try await prepareCheckedDownload(producer, in: directory, named: name, using: operations) {
            _ = try checkedItem(item, in: expected)
            guard await current() else { throw FileOperationFailure.sourceChanged }
        }
    }

    public func prepareTrashCopy(_ item: WebDAVItem, in expected: WebDAVFolderPage, to destination: URL,
                                 using operations: RecoverableFileOperations, chosenCloudRoots: [URL], retaining access: any Sendable,
                                 stagingIn stateDirectory: URL? = nil,
                                 receivedBytes: (@Sendable (Int, Int) async -> Void)? = nil,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> ReceivedFilePlan {
        guard destination.isFileURL else { throw FileOperationFailure.invalidRequest }
        let (connection, selected) = try checkedTrashFile(item, in: expected, allowingStaging: true)
        let name = destination.lastPathComponent, parent = destination.deletingLastPathComponent()
        let (directory, producer): (LocalFilePublicationDirectory, CloudDownloadProducer) = try await run(
            discarding: { await $0.1.closeAndDrain() }
        ) {
            let target = try await operations.observeLocalPublicationDirectory(parent, chosenCloudRoots: chosenCloudRoots)
            try await operations.checkLocalDownloadDestinations(target, names: [name], observing: nil)
            guard await current() else { throw FileOperationFailure.sourceChanged }
            if selected.canDownloadCopy {
                return (target, CloudDownloadProducer(body: try await connection.dav.readTrashCopy(selected, confirming: current),
                    access: access))
            }
            guard let stateDirectory, let count = selected.byteCount.flatMap(Int.init(exactly:)) else {
                throw WebDAVFailure.downloadStagingUnavailable
            }
            let spool = try await ProviderTransferSpool.openWebDAVDownload(in: stateDirectory, expectedBytes: count,
                provider: .nextcloud, kind: .trashFile)
            do {
                let staged = try await connection.dav.receiveStagedTrashCopy(selected, into: spool,
                    whileCurrent: current, receivedBytes: receivedBytes)
                return (target, CloudDownloadProducer(staged: staged, access: access))
            } catch {
                await spool.closeAndDrain()
                throw error
            }
        }
        return try await prepareCheckedDownload(producer, in: directory, named: name, using: operations) {
            guard await current() else { throw FileOperationFailure.sourceChanged }
            _ = try checkedTrashFile(item, in: expected, allowingStaging: true)
        }
    }

    public func nextcloudTrashCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage,
                                         to destination: WebDAVFolderPage) throws -> NextcloudTrashCopySource {
        _ = try checkedTrashFile(item, in: expected)
        guard expected.canCopyTrashToNextcloudFolder(item, destination: destination)
        else { throw WebDAVFailure.fileCopyUnavailable }
        return .init(session: self, page: expected, item: item)
    }

    private func readConnectedTrashCopy(_ source: NextcloudTrashCopySource,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        let (connection, selected) = try checkedTrashFile(source.item, in: source.page)
        let bytes = try await run { try await connection.dav.readTrashCopy(selected, confirming: current) }
        _ = try checkedTrashFile(source.item, in: source.page)
        return bytes
    }

    public func observeTrashFormerFolder(_ item: WebDAVItem, in expected: WebDAVFolderPage,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> NextcloudTrashFormerFolder {
        let (connection, entry) = try checkedTrashFile(item, in: expected)
        guard expected.canCopyTrashToFormerFolder(item), let path = entry.formerParent else {
            throw WebDAVFailure.fileCopyUnavailable
        }
        let client = connection.dav
        let location = try await run {
            guard await current() else { throw WebDAVFailure.changed }
            try await client.checkNextcloudTrashItem(entry)
            let ancestors = try await client.folderCreationAncestors(of: path)
            let listing = try await client.list(path)
            let folder = connection.page(for: listing)
            guard folder.canCreateFileCopy, listing.subject.path == path else { throw WebDAVFailure.fileCopyUnavailable }
            try await client.recheckFolderCreationAncestors(ancestors)
            try await Self.checkFileCopyParent(listing.subject, client: client)
            try await client.checkNextcloudTrashItem(entry)
            guard await current() else { throw WebDAVFailure.changed }
            return NextcloudTrashFormerFolder(pageID: expected.id, entry: entry, folder: folder, ancestors: ancestors)
        }
        _ = try checkedTrashFile(item, in: expected)
        return location
    }

    public func copyTrashFile(_ item: WebDAVItem, to location: NextcloudTrashFormerFolder, named name: String,
        in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let (connection, entry) = try checkedTrashFile(item, in: expected)
        guard expected.canCopyTrashToFormerFolder(item), location.pageID == expected.id, location.entry == entry,
              location.folder.folder.connectionID == connection.id, let parent = location.folder.observedFolder,
              entry.formerParent == parent.path else { throw WebDAVFailure.changed }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            try await client.recheckFolderCreationAncestors(location.ancestors)
            try await Self.checkFileCopyParent(parent, client: client)
            return try await Self.publishCheckedFileCopy(named: name, in: location.folder, client: client, history: history,
                confirming: current, reading: { try await client.readTrashCopy(entry, confirming: current) }, confirmingSource: { bytes in
                    guard try await client.readTrashCopy(entry, confirming: current) == bytes else { throw WebDAVFailure.changed }
                    try await client.recheckFolderCreationAncestors(location.ancestors)
                    try await Self.checkFileCopyParent(parent, client: client)
                })
        }
    }

    private func prepareCheckedDownload(_ producer: CloudDownloadProducer, in directory: LocalFilePublicationDirectory, named name: String,
        using operations: RecoverableFileOperations, validate: () async throws -> Void) async throws -> ReceivedFilePlan {
        let plan: ReceivedFilePlan
        do {
            try await validate()
            plan = try await operations.prepareLocalDownload(directory, name: name) { check in
                try check()
                return producer
            }
        } catch {
            await producer.closeAndDrain()
            throw error
        }
        do {
            try await validate()
            return plan
        } catch {
            await operations.discardUnusedReceivedFile(plan)
            throw error
        }
    }

    public func createFolder(named name: String, in expected: WebDAVFolderPage, history: WebDAVFolderHistory,
                             confirming current: @escaping @MainActor @Sendable () -> Bool = { true })
        async throws -> WebDAVFolderCreationOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        let request = try Self.folderCreationIntent(named: name, in: displayed, on: connection)
        let personalFolder: WebDAVUnsharedExport?
        if displayed.allowsPersonalFolderCreation {
            guard let scope = displayed.personalFolderScope, let parent = displayed.observedFolder,
                  scope.admitsFolder(parent), connection.dav.credential.appCredential != nil else {
                throw WebDAVFailure.folderCreationUnavailable
            }
            personalFolder = scope
        } else { personalFolder = nil }
        return try await run(deliveringSettlement: true) {
            try await Self.publishCheckedFolder(request, on: connection.dav, history: history, confirming: current,
                personalFolder: personalFolder).outcome
        }
    }

    private static func folderCreationIntent(named name: String, in displayed: WebDAVFolderPage, on connection: Connection)
        throws -> WebDAVFolderIntent {
        guard displayed.canCreateFolder, let folder = displayed.observedFolder, let parentID = folder.fileID else {
            throw WebDAVFailure.folderCreationUnavailable
        }
        guard WebDAVFolderIntent.validName(name), WebDAVServer.wireSegment(name) != nil else {
            throw FileOperationFailure.invalidRequest
        }
        guard !displayed.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) }) else {
            throw WebDAVFailure.nameInUse
        }
        return .init(account: try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider),
            parentID: parentID, parentInstanceID: folder.instanceFileID, parentPath: folder.path, name: name)
    }

    /// Return a destination witness only when one creation and its empty listing agree.
    private static func publishCheckedFolder(_ intent: WebDAVFolderIntent, on client: WebDAVClient,
        history: WebDAVFolderHistory, confirming current: @MainActor @Sendable () -> Bool,
        personalFolder: WebDAVUnsharedExport? = nil, acceptingCreated: @Sendable (WebDAVResource) -> Bool = { _ in true },
        revalidating scope: @Sendable () async throws -> Void = {}) async throws
        -> (outcome: WebDAVFolderCreationOutcome, listing: WebDAVListing?) {
        let parentPath = intent.route
        guard let child = WebDAVServer.wireSegment(intent.name) else { throw FileOperationFailure.invalidRequest }
        let destination = parentPath + [child]
        func matchesParent(_ parent: WebDAVResource) -> Bool {
            intent.matchesParent(parent) && (personalFolder?.admitsFolder(parent) ?? true)
        }
        func checkNestedPersonalBinding() async throws {
            if !parentPath.isEmpty, let personalFolder {
                try await client.checkAppTokenPersonalSpace(personalFolder)
            }
        }
        let receipt = try await history.add(intent)
        var submitted = false
        do {
            try await checkNestedPersonalBinding()
            let ancestors = try await client.folderCreationAncestors(of: parentPath)
            guard !ancestors.contains(where: { $0.instanceFileID == intent.parentInstanceID }),
                  personalFolder.map({ personal in ancestors.allSatisfy(personal.admitsFolder) }) != false
            else { throw WebDAVFailure.changed }
            let parent = try await client.inspect(parentPath, collection: true)
            guard matchesParent(parent), parent.canCreateChildFolder else { throw WebDAVFailure.changed }
            guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
            try await client.recheckFolderCreationAncestors(ancestors, in: personalFolder)
            let confirmed = try await client.inspect(parentPath, collection: true)
            guard matchesParent(confirmed), confirmed.canCreateChildFolder else { throw WebDAVFailure.changed }
            try await scope()
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            submitted = true
            let response = try await client.createEmptyFolder(destination)
            if response.status == 405 || response.status == 412 {
                guard try await client.inspectIfPresent(destination) != nil else { return (.needsReview, nil) }
                try await checkNestedPersonalBinding()
                try await client.recheckFolderCreationAncestors(ancestors, in: personalFolder)
                guard try matchesParent(await client.inspect(parentPath, collection: true)) else { return (.needsReview, nil) }
                return await Self.retireFolderRecord(receipt, in: history) ? (.nameInUse, nil) : (.refusedWithLocalRecord, nil)
            }
            guard response.status == 201 else { return (.needsReview, nil) }
            if let personalFolder {
                // Personal-space servers can acknowledge creation without an object ID.
                // Confirm the visible name without granting a follow-on writer.
                let report = try await client.list(destination)
                guard report.subject.path == destination, personalFolder.admitsFolder(report.subject),
                      report.subject.instanceFileID != intent.parentInstanceID,
                      !ancestors.contains(where: { $0.instanceFileID == report.subject.instanceFileID }),
                      response.createdFileID.map({ $0 == report.subject.instanceFileID }) ?? true,
                      report.children.isEmpty, !report.isIncomplete else { return (.needsReview, nil) }
                try await checkNestedPersonalBinding()
                try await client.recheckFolderCreationAncestors(ancestors, in: personalFolder)
                guard try matchesParent(await client.inspect(parentPath, collection: true)) else { return (.needsReview, nil) }
                try Task.checkCancellation()
                let retired = await Self.retireFolderRecord(receipt, in: history)
                return (.acceptedByServer(localRecordRetained: !retired), nil)
            }
            guard let produced = response.createdFileID, WebDAVResource.validFileID(produced) else { return (.needsReview, nil) }
            let result = try await client.list(destination)
            guard result.subject.instanceFileID == produced, let childID = result.subject.fileID,
                  childID != intent.parentID, result.children.isEmpty, !result.isIncomplete,
                  acceptingCreated(result.subject) else { return (.needsReview, nil) }
            try await client.recheckFolderCreationAncestors(ancestors)
            guard try matchesParent(await client.inspect(parentPath, collection: true)) else { return (.needsReview, nil) }
            let verified = await Self.retireFolderRecord(receipt, in: history)
            return (verified ? .created : .createdWithLocalRecord, result)
        } catch {
            if submitted { return (.needsReview, nil) }
            guard await Self.retireFolderRecord(receipt, in: history) else { return (.refusedWithLocalRecord, nil) }
            throw error
        }
    }

    public func pendingFolderReviews(in expected: WebDAVFolderPage, history: WebDAVFolderHistory) async throws -> [WebDAVFolderReview] {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.allowsFolderChanges, displayed.folder.isFiles else {
            throw WebDAVFailure.changed
        }
        let account = try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider)
        let activity = try await history.pending(account: account)
        _ = try checkedFolderPage(expected)
        return activity.filter { $0.intent.route.starts(with: displayed.folder.path) }
    }

    public func verifyFolderReview(_ review: WebDAVFolderReview, in expected: WebDAVFolderPage,
                                   history: WebDAVFolderHistory) async throws -> WebDAVFolderReviewState {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.allowsFolderChanges, displayed.folder.isFiles,
              let folder = displayed.observedFolder else { throw WebDAVFailure.changed }
        let client = connection.dav
        let intent = review.intent
        guard try WebDAVFolderIntent.accountBinding(client, provider: connection.provider) == intent.account else {
            throw WebDAVFailure.changed
        }
        guard intent.route == folder.path else { return .parentNotOpen }
        guard intent.matchesParent(folder), let child = WebDAVServer.wireSegment(intent.name) else {
            throw WebDAVFailure.changed
        }
        return try await run {
            let receipt = try await history.reserve(review)
            defer { withExtendedLifetime(receipt) {} }
            if !intent.route.isEmpty, connection.provider.usesPersonalSpace {
                guard let scope = displayed.personalFolderScope, scope.admitsFolder(folder) else { throw WebDAVFailure.changed }
                try await client.checkAppTokenPersonalSpace(scope)
                let ancestors = try await client.checkedFolderTrail(to: folder, scope: .unshared(scope))
                let observed = try await client.inspectIfPresent(intent.route + [child])
                if let observed, !(observed.isFolder ? scope.admitsFolder(observed) : scope.admitsFile(observed)) {
                    throw WebDAVFailure.changed
                }
                try await client.checkAppTokenPersonalSpace(scope)
                let current = try await client.checkedFolderTrail(to: folder, scope: .unshared(scope))
                guard current.elementsEqual(ancestors, by: { $0.matchesFolder($1) }) else { throw WebDAVFailure.changed }
                guard let observed else { return .nameVacant }
                return observed.isFolder ? .folderVisible : .fileVisible
            }
            guard try intent.matchesParent(await client.inspect(intent.route, collection: true)) else { throw WebDAVFailure.changed }
            let observed = try await client.inspectIfPresent(intent.route + [child])
            guard try intent.matchesParent(await client.inspect(intent.route, collection: true)) else { throw WebDAVFailure.changed }
            guard let observed else { return .nameVacant }
            return observed.isFolder ? .folderVisible : .fileVisible
        }
    }

    public func forgetFolderReview(_ review: WebDAVFolderReview, in expected: WebDAVFolderPage, history: WebDAVFolderHistory)
        async throws {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.allowsFolderChanges, displayed.folder.isFiles,
              try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider) == review.intent.account,
              review.intent.route.starts(with: displayed.folder.path) else {
            throw WebDAVFailure.changed
        }
        try await run {
            let reservation = try await history.reserve(review)
            try await history.retire(reservation)
        }
    }

    public static func acceptsFileCopyName(_ name: String) -> Bool { WebDAVFolderIntent.validName(name) }

    public static func acceptsUnusedSiblingName(_ name: String, differingFrom original: String) -> Bool {
        acceptsFileCopyName(name) && !WebDAVFolderIntent.matchesName(name, original)
    }

    public func publishDraftCopy(_ contents: TextDocumentValue, named name: String, of draft: WebDAVEditorDraft,
                                 in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        let bytes = contents.encoded
        guard displayed.canCreateFileCopy || displayed.canUploadOwnCloudFile,
              draft.showsOriginal(in: displayed) else { throw WebDAVFailure.changed }
        guard bytes.count <= Self.maximumTextBytes, Self.acceptsUnusedSiblingName(name, differingFrom: draft.name) else {
            throw FileOperationFailure.invalidRequest
        }
        if connection.provider == .ownCloudServer {
            return try await run(deliveringSettlement: true) {
                try await Self.publishCheckedOwnCloudFile(named: name, byteCount: bytes.count, in: displayed,
                    on: connection.dav, history: history, confirming: current, distinctFrom: draft.file,
                    reading: {
                        _ = try await draft.readOriginal(using: connection.dav)
                        return bytes
                    }, preparingSource: { try Task.checkCancellation() })
            }
        }
        return try await createFileCopy(named: name, in: displayed, history: history, confirming: current,
            reading: { bytes }, confirmingSource: { _ in
                _ = try await draft.readOriginal(using: connection.dav)
            })
    }

    public func saveOriginalDraft(_ contents: TextDocumentValue, of draft: WebDAVEditorDraft,
        in expected: WebDAVFolderPage, history: WebDAVOriginalSaveHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVOriginalSaveResult {
        try await saveOriginalDraft(contents, of: draft, in: expected, history: history, earlierVersionID: nil, confirming: current)
    }

    private func saveOriginalDraft(_ contents: TextDocumentValue, of draft: WebDAVEditorDraft,
        in expected: WebDAVFolderPage, history: WebDAVOriginalSaveHistory, earlierVersionID: String?,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVOriginalSaveResult {
        let (connection, page) = try checkedFolderPage(expected)
        let bytes = contents.encoded, provider = connection.provider
        guard permitsOriginalSave(on: provider), history.provider == provider,
              draft.canReviewOriginalSave(in: page), bytes.count <= Self.maximumTextBytes,
              let parentID = draft.parent.fileID, let parentInstance = draft.parent.instanceFileID,
              let fileID = draft.file.fileID, let fileInstance = draft.file.instanceFileID,
              let tag = draft.file.etag, tag.isStrong else { throw WebDAVFailure.originalSaveUnavailable }
        let digest = WebDAVOriginalSaveIntent.digest(bytes)
        guard digest != draft.digest else { return .init(outcome: .noChanges, continuingDraft: nil) }
        let client = connection.dav
        let intent = WebDAVOriginalSaveIntent(version: earlierVersionID == nil ? 1 : 2, id: UUID(),
            account: try WebDAVFolderIntent.accountBinding(client, provider: provider), folder: draft.parent.path,
            parentID: parentID, parentInstanceID: parentInstance, fileID: fileID, fileInstanceID: fileInstance, name: draft.name,
            openedValidator: WebDAVOriginalSaveIntent.digest(Data(tag.value.utf8)), openedDigest: draft.digest,
            submittedDigest: digest, earlierVersionID: earlierVersionID)
        return try await run(deliveringSettlement: true) {
            let result = if provider == .openCloud {
                try await OpenCloudOriginalSave(client: client, intent: intent).perform(opened: draft.file, edited: bytes,
                    history: history, confirming: current)
            } else {
                try await WebDAVOriginalSave(client: client, intent: intent, provider: provider).perform(opened: draft.file, edited: bytes,
                    history: history, confirming: current)
            }
            let next = result.unlockedFile.flatMap { file -> WebDAVEditorDraft? in
                guard file.canUpdateOriginal(on: provider), let freshTag = file.etag, freshTag.isStrong, freshTag != tag else { return nil }
                return .init(folder: draft.folder, parent: draft.parent, file: file, digest: digest)
            }
            return .init(outcome: result.outcome, continuingDraft: next)
        }
    }

    public func pendingOriginalSaves(in expected: WebDAVFolderPage, history: WebDAVOriginalSaveHistory) async throws
        -> [WebDAVOriginalSaveReview] {
        let (connection, page) = try checkedFolderPage(expected)
        let provider = connection.provider
        guard permitsOriginalSave(on: provider), history.provider == provider, page.allowsOriginalSaveActivity else {
            throw WebDAVFailure.originalSaveUnavailable
        }
        let reviews = try await history.pending(account: WebDAVFolderIntent.accountBinding(connection.dav, provider: provider))
        _ = try checkedFolderPage(expected)
        return page.folder.isRoot ? reviews : reviews.filter { $0.intent.folder == page.folder.path }
    }

    public func checkOriginalSave(_ review: WebDAVOriginalSaveReview, in expected: WebDAVFolderPage,
        history: WebDAVOriginalSaveHistory) async throws -> WebDAVOriginalSaveState {
        let (connection, page) = try checkedOriginalSaveReview(review, in: expected, history: history)
        let intent = review.intent
        guard page.folder.path == intent.folder, page.observedFolder.map(intent.matchesParent) == true else { return .parentNotOpen }
        let state = try await run {
            let record = try await history.reserve(review)
            defer { withExtendedLifetime(record) {} }
            if connection.provider == .openCloud {
                return try await OpenCloudOriginalSave(client: connection.dav, intent: intent).checkCurrent()
            }
            return try await WebDAVOriginalSave(client: connection.dav, intent: intent, provider: connection.provider).checkCurrent()
        }
        _ = try checkedFolderPage(expected)
        return state
    }

    public func clearOriginalSave(_ review: WebDAVOriginalSaveReview, in expected: WebDAVFolderPage,
        history: WebDAVOriginalSaveHistory) async throws {
        _ = try checkedOriginalSaveReview(review, in: expected, history: history)
        let record = try await history.reserve(review)
        _ = try checkedOriginalSaveReview(review, in: expected, history: history)
        try await history.retire(record)
    }

    private func permitsOriginalSave(on provider: WebDAVProvider) -> Bool {
        guard originalSaveProvider == provider else { return false }
        return switch provider {
        case .nextcloud: true
        case .ownCloudServer, .openCloud: serverChanges == .qualifiedWrites
        default: false
        }
    }

    private func checkedOriginalSaveReview(_ review: WebDAVOriginalSaveReview, in expected: WebDAVFolderPage,
                                           history: WebDAVOriginalSaveHistory) throws
        -> (Connection, WebDAVFolderPage) {
        let (connection, page) = try checkedFolderPage(expected)
        let provider = connection.provider
        guard permitsOriginalSave(on: provider), history.provider == provider, page.allowsOriginalSaveActivity,
              page.folder.isRoot || review.intent.folder == page.folder.path,
              try WebDAVFolderIntent.accountBinding(connection.dav, provider: provider) == review.intent.account else {
            throw WebDAVFailure.changed
        }
        return (connection, page)
    }

    public func uploadFileCopy(_ source: NextcloudUploadSource, named name: String, in expected: WebDAVFolderPage,
                               excluding roots: [URL], history: WebDAVFileCopyHistory,
                               stagingIn stateDirectory: URL? = nil,
                               reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
                               confirming current: @escaping @MainActor @Sendable () -> Bool)
        async throws -> WebDAVFileCopyOutcome {
        let classic = expected.folder.provider == .ownCloudServer
        if classic {
            guard source.byteCount > 0 else { throw WebDAVFailure.responseLimit }
            if source.byteCount <= Self.maximumOwnCloudUploadBytes {
                return try await createOwnCloudFileCopy(source, named: name, in: expected, excluding: roots,
                    history: history, confirming: current, reporting: progress)
            }
        }
        if classic || source.byteCount > NextcloudUploadSource.maximumBytes {
            guard let stateDirectory else { throw WebDAVFailure.uploadStagingUnavailable }
            return try await stageAndPublishFileCopy(named: name, in: expected, byteCount: source.byteCount, history: history,
                stagingIn: stateDirectory, confirming: current, reporting: progress) { spool in
                    try await source.stage(excluding: roots, into: spool)
                } confirmingSource: {
                    try await source.validate(excluding: roots)
                }
        }
        return try await createFileCopy(named: name, in: expected, history: history, confirming: current,
            reading: { try await source.read(excluding: roots) }, confirmingSource: { bytes in
                guard try await source.read(excluding: roots) == bytes else { throw WebDAVFailure.changed }
            })
    }

    private func createOwnCloudFileCopy(_ source: NextcloudUploadSource?, named name: String, in expected: WebDAVFolderPage,
        excluding roots: [URL], history: WebDAVFileCopyHistory, confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> WebDAVFileCopyOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        return try await run(deliveringSettlement: true) {
            try await Self.publishCheckedOwnCloudFile(named: name, byteCount: source?.byteCount ?? 0, in: page,
                on: connection.dav, history: history, confirming: current, reporting: progress,
                reading: { try await source?.read(excluding: roots) ?? Data() },
                preparingSource: { if let source { try await source.validate(excluding: roots) } })
        }
    }

    private static func publishCheckedOwnCloudFile(named name: String, byteCount: Int, in page: WebDAVFolderPage,
        on client: WebDAVClient, history: WebDAVFileCopyHistory, confirming current: @MainActor @Sendable () -> Bool,
        distinctFrom original: WebDAVResource? = nil,
        reporting progress: @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
        reading read: @Sendable () async throws -> Data, preparingSource: @Sendable () async throws -> Void,
        recheckingScope: @Sendable () async throws -> Void = {}) async throws -> WebDAVFileCopyOutcome {
        guard history.provider == .ownCloudServer, page.canUploadOwnCloudFile,
              let parent = page.observedFolder, let parentID = parent.fileID, let parentInstanceID = parent.instanceFileID
        else { throw WebDAVFailure.fileCopyUnavailable }
        let route = WebDAVChunkedUpload.ownCloudServer
        guard (0...maximumOwnCloudUploadBytes).contains(byteCount) else { throw WebDAVFailure.responseLimit }
        guard Self.acceptsFileCopyName(name), let child = WebDAVServer.wireSegment(name) else { throw FileOperationFailure.invalidRequest }
        guard !page.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) }) else { throw WebDAVFailure.nameInUse }
        let target = parent.path + [child]
        let account = try WebDAVFolderIntent.accountBinding(client, provider: .ownCloudServer)
        let ancestors = try await client.folderCreationAncestors(of: parent.path)
        guard !ancestors.contains(where: { $0.instanceFileID == parentInstanceID }) else { throw WebDAVFailure.changed }
        func recheckParent() async throws {
            try await recheckingScope()
            try await client.recheckFolderCreationAncestors(ancestors)
            try await checkFileCopyParent(parent, client: client)
        }
        func checkDestination() async throws {
            try await recheckParent()
            guard try await client.inspectIfPresent(target) == nil else { throw WebDAVFailure.nameInUse }
            guard await current() else { throw WebDAVFailure.changed }
        }
        try await checkDestination()
        let data = try await read()
        guard data.count == byteCount else { throw WebDAVFailure.changed }
        let intent = WebDAVFileCopyIntent(version: 1, id: UUID(), account: account, path: parent.path, parentID: parentID,
            parentInstanceID: parentInstanceID, name: name, bytes: data.count, digest: Data(SHA256.hash(data: data)))
        let record = try await history.add(intent)
        func send(_ step: WebDAVChunkedUpload.Step) async throws -> WebDAVHTTPResponse {
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            return try await client.sendChunkedUpload(step, id: intent.id, to: target, byteCount: data.count, via: route)
        }
        var staged = false
        do {
            try await preparingSource()
            try await checkDestination()
            staged = true
            guard try await send(.start).status == 201 else { return .needsReview }
            for (index, offset) in stride(from: 0, to: data.count, by: route.chunkBytes).enumerated() {
                let end = min(offset + route.chunkBytes, data.count)
                guard try await send(.part(number: index + 1, bytes: data.subdata(in: offset..<end))).status == 201
                else { return .needsReview }
                await progress(end, data.count)
            }
            let tag = try await client.checkedChunkedUploadTag(intent.id, byteCount: data.count, via: route)
            guard try await read() == data else { throw WebDAVFailure.changed }
            try await checkDestination()
            let sent = try await send(.publish(stagedTag: tag))
            let scope = WebDAVUnsharedExport.ownCloudServer
            guard sent.status == 201, let id = sent.createdFileID, WebDAVResource.validFileID(id),
                  let result = try await client.inspectIfPresent(target), result.instanceFileID == id, scope.admitsFile(result),
                  original.map({ $0.fileID != result.fileID && $0.instanceFileID != result.instanceFileID }) != false,
                  result.byteCount == Int64(data.count),
                  try await client.readFile(result, upTo: maximumOwnCloudUploadBytes, unsharedExport: scope) == data
            else { return .needsReview }
            try await recheckParent()
            return await retireFileCopy(record, in: history) ? .created : .createdWithLocalRecord
        } catch {
            if staged { return .needsReview }
            guard await retireFileCopy(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    private func stageAndPublishFileCopy(named name: String, in expected: WebDAVFolderPage, byteCount: Int,
        history: WebDAVFileCopyHistory, stagingIn stateDirectory: URL, distinctFrom original: WebDAVResource? = nil,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void,
        verifying readback: (@Sendable (Int, Int) async -> Void)? = nil,
        staging stage: @escaping @Sendable (ProviderTransferSpool) async throws -> ProviderStagedTransferBody,
        confirmingSource validate: @escaping @Sendable () async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        let route: WebDAVChunkedUpload = page.folder.provider == .ownCloudServer ? .ownCloudServer : .nextcloud
        guard history.provider == route.provider, page.folder.provider == route.provider,
              route == .ownCloudServer ? page.canUploadOwnCloudFile && original == nil : page.canCreateFileCopy,
              let folder = page.observedFolder,
              let parentID = folder.fileID, let parentInstanceID = folder.instanceFileID,
              route.stagedByteRange.contains(byteCount) else { throw WebDAVFailure.fileCopyUnavailable }
        guard Self.acceptsFileCopyName(name), let child = WebDAVServer.wireSegment(name) else { throw FileOperationFailure.invalidRequest }
        guard !page.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) }) else { throw WebDAVFailure.nameInUse }
        let client = connection.dav, target = folder.path + [child]
        let account = try WebDAVFolderIntent.accountBinding(client, provider: route.provider)
        return try await run(deliveringSettlement: true) {
            let ancestors = try await client.folderCreationAncestors(of: folder.path)
            guard !ancestors.contains(where: { $0.instanceFileID == parentInstanceID }) else { throw WebDAVFailure.changed }
            try await Self.checkFileCopyParent(folder, client: client)
            guard try await client.inspectIfPresent(target) == nil else { throw WebDAVFailure.nameInUse }
            guard await current() else { throw WebDAVFailure.changed }
            let spool = try await ProviderTransferSpool.openWebDAVUpload(in: stateDirectory, expectedBytes: byteCount, route: route)
            do {
                let staged = try await stage(spool)
                guard staged.length == byteCount else { throw WebDAVFailure.changed }
                let intent = WebDAVFileCopyIntent(version: route.stagedRecordVersion, id: UUID(), account: account, path: folder.path, parentID: parentID,
                    parentInstanceID: parentInstanceID, name: name, bytes: staged.length, digest: staged.digest)
                let outcome = try await Self.publishChunkedFileCopy(staged, intent: intent, target: target, distinctFrom: original,
                    folder: folder, ancestors: ancestors, on: client, route: route, history: history, confirming: current, reporting: progress,
                    verifying: readback, confirmingSource: validate)
                await spool.closeAndDrain()
                return outcome
            } catch {
                await spool.closeAndDrain()
                throw error
            }
        }
    }

    private static func publishChunkedFileCopy(_ staged: ProviderStagedTransferBody, intent: WebDAVFileCopyIntent,
        target: [String], distinctFrom original: WebDAVResource?, folder: WebDAVResource, ancestors: [WebDAVResource],
        on client: WebDAVClient, route: WebDAVChunkedUpload, history: WebDAVFileCopyHistory,
        confirming current: @MainActor @Sendable () -> Bool,
        reporting progress: @MainActor @Sendable (Int, Int) -> Void, verifying readback: (@Sendable (Int, Int) async -> Void)?,
        confirmingSource validate: @Sendable () async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        func checkDestination() async throws {
            try await client.recheckFolderCreationAncestors(ancestors)
            guard try await client.inspectIfPresent(target) == nil else { throw WebDAVFailure.nameInUse }
            let parent = try await client.inspect(folder.path, collection: true)
            guard folder.matchesFolder(parent), parent.canCreateChildFile, await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
        }
        func send(_ step: WebDAVChunkedUpload.Step) async throws -> WebDAVHTTPResponse {
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            return try await client.sendChunkedUpload(step, id: intent.id, to: target, byteCount: staged.length, via: route)
        }

        let record = try await history.add(intent)
        var began = false
        do {
            try await checkDestination()
            try await validate()
            began = true
            let begin = try await send(.start)
            guard begin.status == 201 else { return .needsReview }
            let chunkSize = route.chunkBytes
            for (index, offset) in stride(from: 0, to: staged.length, by: chunkSize).enumerated() {
                guard await current() else { throw WebDAVFailure.changed }
                let end = min(offset + chunkSize, staged.length)
                let bytes = try await staged.readUploadPart(offset..<end, maximumBytes: chunkSize)
                let reply = try await send(.part(number: index + 1, bytes: bytes))
                guard reply.status == 201 else { return .needsReview }
                await progress(end, staged.length)
            }
            guard await current() else { throw WebDAVFailure.changed }
            let stagedTag = try await client.checkedChunkedUploadTag(intent.id, byteCount: staged.length, via: route)
            try await checkDestination()
            try await validate()
            let reply = try await send(.publish(stagedTag: stagedTag))
            guard reply.status == 201, let id = reply.createdFileID, WebDAVResource.validFileID(id),
                  let file = try await client.inspectIfPresent(target), file.instanceFileID == id,
                  route.exportScope.admitsFile(file), file.byteCount == Int64(staged.length),
                  original.map({ file.fileID != $0.fileID && file.instanceFileID != $0.instanceFileID }) != false,
                  try await client.hashStagedFileCopy(file, in: folder, route: route, whileCurrent: current,
                    receivedBytes: readback) == staged.digest
            else { return .needsReview }
            try await client.recheckFolderCreationAncestors(ancestors)
            try await Self.checkFileCopyParent(folder, client: client)
            return await Self.retireFileCopy(record, in: history) ? .created : .createdWithLocalRecord
        } catch {
            // The provider expires an abandoned staging folder. A local
            // receipt never grants another chunk, publish or provider delete.
            if began { return .needsReview }
            guard await Self.retireFileCopy(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    public func copyFromOneDrive(_ source: OneDriveNextcloudSource, named name: String, in expected: WebDAVFolderPage,
                                 history: WebDAVFileCopyHistory,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        try await copyFromConnectedFile(named: name, in: expected, history: history, confirming: current,
            reading: { try await source.read() }, revalidating: { try await source.revalidate() })
    }

    public func copyIncomingFolder(_ source: NextcloudIncomingFolderCopy, named name: String, in expected: WebDAVFolderPage,
        folders: WebDAVFolderHistory, copies: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> NextcloudFolderUploadReport {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCreateFileCopy, displayed.id == source.destinationPage,
              let parent = displayed.observedFolder, let segment = WebDAVServer.wireSegment(name) else { throw WebDAVFailure.changed }
        let intent = try Self.folderCreationIntent(named: name, in: displayed, on: connection)
        guard source.files.isEmpty || WebDAVFolderIntent.supportsParent(intent.route + [segment])
        else { throw WebDAVFailure.folderCreationUnavailable }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            let deadline = ContinuousClock.now + .seconds(90)
            let created = try await Self.publishCheckedFolder(intent, on: client, history: folders, confirming: current,
                revalidating: {
                    try await source.validate(before: deadline, confirming: current)
                    try await Self.checkFileCopyParent(parent, client: client)
                })
            guard created.outcome == .created, let folder = created.listing else {
                return .init(folder: created.outcome, contents: nil, needsSubfolderReview: false)
            }
            let target = connection.page(for: folder)
            let checkTarget: @Sendable () async throws -> Void = {
                try await Self.checkFileCopyParent(parent, client: client)
                try await Self.checkFileCopyParent(folder.subject, client: client)
            }
            let group = await CloudUploadGroup.perform(source.files, checkingSlot: { file in
                guard await current(), target.canCreateFileCopy, let child = WebDAVServer.wireSegment(file.name)
                else { throw WebDAVFailure.fileCopyUnavailable }
                try await checkTarget()
                guard try await client.inspectIfPresent(folder.subject.path + [child]) == nil else { throw WebDAVFailure.nameInUse }
            }, reporting: progress, writing: { file in
                let outcome = try await Self.publishCheckedFileCopy(named: file.name, in: target, client: client,
                    history: copies, confirming: current, reading: {
                        try await checkTarget()
                        return try await source.readFile(at: file.source, before: deadline, confirming: current)
                    }, confirmingSource: { _ in
                        try await source.validate(before: deadline, confirming: current)
                        try await checkTarget()
                    })
                return Self.uploadGroupOutcome(outcome)
            }, message: { error in
                if let issue = error as? GoogleDriveFailure { return issue.userMessage }
                if let issue = error as? OneDriveFailure { return issue.userMessage }
                if let issue = error as? DropboxFailure { return issue.userMessage }
                return (error as? WebDAVFailure ?? .unavailable).userMessage
            })
            return .init(folder: created.outcome, contents: group, needsSubfolderReview: false)
        }
    }

    public func copyFromAmazonS3(_ source: S3NextcloudCopySource, named name: String, in expected: WebDAVFolderPage,
                                history: WebDAVFileCopyHistory,
                                stagingIn stateDirectory: URL? = nil,
                                reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        if source.requiresStaging {
            guard let stateDirectory else { throw WebDAVFailure.uploadStagingUnavailable }
            let bytes = source.byteCount
            return try await stageAndPublishFileCopy(named: name, in: expected, byteCount: bytes, history: history,
                stagingIn: stateDirectory, confirming: current, reporting: { sent, _ in progress(bytes + sent, 3 * bytes) },
                verifying: { read, _ in await progress(2 * bytes + read, 3 * bytes) }, staging: { spool in
                    try await source.stage(into: spool, confirming: current) { read, _ in await progress(read, 3 * bytes) }
                }, confirmingSource: { try await source.revalidate() })
        }
        return try await copyFromConnectedFile(named: name, in: expected, history: history, confirming: current,
            reading: { try await source.read() }, revalidating: { try await source.revalidate() })
    }

    public func copyFromDropbox(_ source: DropboxCopySource, named name: String, in expected: WebDAVFolderPage,
                                history: WebDAVFileCopyHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        guard source.requiresUnshared, (1...NextcloudUploadSource.maximumBytes).contains(source.byteCount)
        else { throw WebDAVFailure.unsupportedFile }
        return try await copyFromConnectedFile(named: name, in: expected, history: history, confirming: current,
            reading: { try await source.read() }, revalidating: { try await source.revalidate() })
    }

    public func copyFromNextcloud(_ source: WebDAVCopySource, named name: String, in expected: WebDAVFolderPage,
                                  history: WebDAVFileCopyHistory,
                                  stagingIn stateDirectory: URL? = nil,
                                  reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void = { _, _ in },
                                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        guard source.session !== self, source.page.canCopyToNextcloudFolder(source.item, destination: expected),
              let file = source.page.copyResources(for: source.item, upTo: NextcloudUploadSource.maximumSingleFileBytes)?.file
        else { throw WebDAVFailure.fileCopyUnavailable }
        if source.requiresNextcloudCopyStaging {
            guard let stateDirectory else { throw WebDAVFailure.uploadStagingUnavailable }
            let bytes = source.byteCount
            return try await stageAndPublishFileCopy(named: name, in: expected, byteCount: bytes, history: history,
                stagingIn: stateDirectory, distinctFrom: file, confirming: current,
                reporting: { sent, _ in progress(bytes + sent, 3 * bytes) },
                verifying: { read, _ in await progress(2 * bytes + read, 3 * bytes) }, staging: { spool in
                    try await source.session.stageConnectedNextcloudCopy(source, into: spool, confirming: current) { read, _ in
                        await progress(read, 3 * bytes)
                    }
                }, confirmingSource: { try await source.revalidate() })
        }
        return try await copyFromConnectedFile(named: name, in: expected, history: history, confirming: current,
            sourceIdentity: file, reading: { try await source.read() }, revalidating: { try await source.revalidate() })
    }

    public func ownCloudPaneCopySource(_ item: WebDAVItem, in expected: WebDAVFolderPage,
                                       to destination: WebDAVFolderPage) throws -> OwnCloudPaneCopySource {
        let (_, page) = try checkedFolderPage(expected)
        guard page.canCopyToOwnCloudFolder(item, destination: destination) else { throw WebDAVFailure.fileCopyUnavailable }
        return .init(session: self, page: page, item: item, destination: destination.id)
    }

    public func copyFromOwnCloud(_ source: OwnCloudPaneCopySource, named name: String, in expected: WebDAVFolderPage,
                                 history: WebDAVFileCopyHistory,
                                 confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard history.provider == .ownCloudServer, source.session !== self, source.destination == displayed.id,
              let resources = source.page.ownCloudPaneCopyResources(for: source.item, to: displayed)
        else { throw WebDAVFailure.fileCopyUnavailable }
        let client = connection.dav
        let scope = WebDAVUnsharedExport.ownCloudServer
        return try await run(deliveringSettlement: true) {
            try await source.session.requireCurrentOwnCloudPaneSource(source, destination: displayed)
            let ancestors = try await client.folderCreationAncestors(of: resources.parent.path)
            guard !ancestors.contains(where: { $0.instanceFileID == resources.parent.instanceFileID })
            else { throw WebDAVFailure.changed }
            @Sendable func readSource() async throws -> Data {
                try await source.session.requireCurrentOwnCloudPaneSource(source, destination: displayed)
                try await client.recheckFolderCreationAncestors(ancestors)
                let before = try await client.inspect(resources.parent.path, collection: true)
                guard resources.parent.matchesFolder(before), scope.admitsFolder(before) else { throw WebDAVFailure.changed }
                let bytes = try await client.readFile(resources.file, upTo: Self.maximumOwnCloudDuplicateBytes,
                    unsharedExport: scope, confirming: current)
                let after = try await client.inspect(resources.parent.path, collection: true)
                guard resources.parent.matchesFolder(after), scope.admitsFolder(after) else { throw WebDAVFailure.changed }
                try await client.recheckFolderCreationAncestors(ancestors)
                try await source.session.requireCurrentOwnCloudPaneSource(source, destination: displayed)
                return bytes
            }
            return try await Self.publishCheckedFileCopy(named: name, in: displayed, client: client, history: history,
                confirming: current, duplicating: resources.file, distinctFrom: resources.file, reading: readSource,
                confirmingSource: { bytes in
                    guard try await readSource() == bytes else { throw WebDAVFailure.changed }
                })
        }
    }

    private func requireCurrentOwnCloudPaneSource(_ source: OwnCloudPaneCopySource, destination: WebDAVFolderPage) throws {
        let (_, page) = try checkedFolderPage(source.page)
        guard source.session === self, source.destination == destination.id,
              page.canCopyToOwnCloudFolder(source.item, destination: destination) else { throw WebDAVFailure.changed }
    }

    public func copyFromNextcloudTrash(_ source: NextcloudTrashCopySource, named name: String, in expected: WebDAVFolderPage,
        history: WebDAVFileCopyHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard source.session !== self, source.page.canCopyTrashToNextcloudFolder(source.item, destination: page),
              let parent = page.observedFolder else { throw WebDAVFailure.fileCopyUnavailable }
        let read: @Sendable () async throws -> Data = { try await source.session.readConnectedTrashCopy(source, confirming: current) }
        return try await createFileCopy(named: name, in: page, history: history, confirming: current, reading: read) { bytes in
            guard try await read() == bytes else { throw WebDAVFailure.changed }
            try await Self.checkFileCopyParent(parent, client: connection.dav)
        }
    }

    public func copyFolderFromNextcloud(_ source: NextcloudFolderCopySource, named name: String, in expected: WebDAVFolderPage,
        folders: WebDAVFolderHistory, copies: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> NextcloudFolderUploadReport {
        let (connection, displayed) = try checkedFolderPage(expected)
        let duplicate = source.session === self
        guard source.destinationPage == displayed.id,
              duplicate
                ? source.page.id == displayed.id && displayed.canDuplicateNextcloudFolder(source.item)
                : source.page.canCopyFolderToNextcloudFolder(source.item, destination: displayed),
              let parent = displayed.observedFolder, let segment = WebDAVServer.wireSegment(name)
        else { throw WebDAVFailure.fileCopyUnavailable }
        let intent = try Self.folderCreationIntent(named: name, in: displayed, on: connection)
        let intended = intent.route + [segment]
        let subfolders = source.snapshot.collections.dropFirst()
        let from = source.snapshot.folder.path
        guard source.files.isEmpty && subfolders.isEmpty || WebDAVFolderIntent.supportsParent(intended),
              source.files.allSatisfy({ file in
                  WebDAVFolderIntent.supportsParent(intended + file.source.path.dropFirst(from.count).dropLast())
              }) else { throw WebDAVFailure.folderCreationUnavailable }
        let originalObjects = source.snapshot.ancestors + source.snapshot.collections + source.snapshot.files
        let originalFileIDs = Set(originalObjects.compactMap(\.fileID))
        let originalInstanceIDs = Set(originalObjects.compactMap(\.instanceFileID))
        let acceptsDistinctFolder: @Sendable (WebDAVResource) -> Bool = { item in
            guard item.isIdentifiedUnsharedFolder, let id = item.fileID, let instance = item.instanceFileID else { return false }
            return !originalFileIDs.contains(id) && !originalInstanceIDs.contains(instance)
        }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            let boundary = ContinuousClock.now + .seconds(60)
            try await Self.checkFileCopyParent(parent, client: client)
            guard try await client.inspectIfPresent(intended) == nil else { throw WebDAVFailure.nameInUse }
            let contents = try await source.session.checkedNextcloudFolderCopy(source, reading: .all, inWriter: duplicate,
                boundary: boundary, confirming: current)
            guard contents.count == source.files.count else { throw WebDAVFailure.changed }
            let checkSource: @Sendable () async throws -> Void = {
                _ = try await source.session.checkedNextcloudFolderCopy(source, reading: .none, inWriter: duplicate,
                    boundary: boundary, confirming: current)
            }
            let created = try await Self.publishCheckedFolder(intent, on: client, history: folders, confirming: current,
                acceptingCreated: acceptsDistinctFolder,
                revalidating: {
                    try await checkSource()
                    try await Self.checkFileCopyParent(parent, client: client)
                })
            guard created.outcome == .created, let folder = created.listing else {
                return .init(folder: created.outcome, contents: nil, needsSubfolderReview: false)
            }
            let root = connection.page(for: folder)
            var members = subfolders.map {
                CloudUploadGroup.File(name: $0.name + "/", bytes: 0, source: FolderCopyMember.folder($0))
            }
            members += zip(source.files, contents).map { file, bytes in
                let path = file.source.path.dropFirst(from.count).compactMap(\.removingPercentEncoding).joined(separator: "/")
                return CloudUploadGroup.File(name: path, bytes: file.bytes, source: FolderCopyMember.file(file.source, bytes))
            }
            var destinations: [[String]: WebDAVFolderPage] = [from: root]
            var needsFolderReview = false
            let group = await CloudUploadGroup.perform(members, checkingSlot: { _ in
                guard await current(), root.canCreateFileCopy, subfolders.isEmpty || root.canCreateFolder
                else { throw WebDAVFailure.fileCopyUnavailable }
            }, reporting: progress, writing: { member in
                switch member.source {
                case .folder(let child):
                    let request = try Self.folderCreationIntent(named: child.name, in: root, on: connection)
                    let occupied = destinations.values.compactMap(\.observedFolder)
                    let result = try await Self.publishCheckedFolder(request, on: client, history: folders, confirming: current,
                        acceptingCreated: { candidate in
                            acceptsDistinctFolder(candidate) && occupied.allSatisfy {
                                $0.fileID != candidate.fileID && $0.instanceFileID != candidate.instanceFileID
                            }
                        }, revalidating: {
                            try await checkSource()
                            try await Self.checkFileCopyParent(parent, client: client)
                            try await Self.checkFileCopyParent(folder.subject, client: client)
                        })
                    switch result.outcome {
                    case .created:
                        guard let listing = result.listing else { throw WebDAVFailure.changed }
                        destinations[child.path] = connection.page(for: listing)
                        return .verified
                    case .nameInUse: throw WebDAVFailure.nameInUse
                    case .acceptedByServer: throw WebDAVFailure.changed
                    case .createdWithLocalRecord: needsFolderReview = true; return .verifiedWithRecord
                    case .refusedWithLocalRecord: needsFolderReview = true; return .stoppedWithRecord
                    case .needsReview: needsFolderReview = true; return .unconfirmed
                    }
                case .file(let remote, let body):
                    let sourceParent = Array(remote.path.dropLast())
                    guard let target = destinations[sourceParent], let targetFolder = target.observedFolder else {
                        throw WebDAVFailure.changed
                    }
                    let checkTarget: @Sendable () async throws -> Void = {
                        try await Self.checkFileCopyParent(parent, client: client)
                        try await Self.checkFileCopyParent(folder.subject, client: client)
                        if sourceParent != from { try await Self.checkFileCopyParent(targetFolder, client: client) }
                    }
                    let outcome = try await Self.publishCheckedFileCopy(named: remote.name, in: target, client: client,
                        history: copies, confirming: current, distinctFrom: remote, reading: {
                            try await Self.checkFileCopyParent(parent, client: client)
                            return body
                        }, confirmingSource: { _ in
                            try await checkSource()
                            try await checkTarget()
                        })
                    return Self.uploadGroupOutcome(outcome)
                }
            }, message: { ($0 as? WebDAVFailure ?? .unavailable).userMessage })
            return .init(folder: created.outcome, contents: group, needsSubfolderReview: needsFolderReview)
        }
    }

    private enum FolderCopyMember: Sendable {
        case folder(WebDAVResource)
        case file(WebDAVResource, Data)
    }

    private func copyFromConnectedFile(named name: String, in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool, sourceIdentity: WebDAVResource? = nil,
        reading: @escaping @Sendable () async throws -> Data,
        revalidating: @escaping @Sendable () async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard let parent = page.observedFolder, page.canCreateFileCopy else { throw WebDAVFailure.fileCopyUnavailable }
        return try await createFileCopy(named: name, in: page, history: history, confirming: current,
            distinctFrom: sourceIdentity, reading: reading) { _ in
            try await revalidating()
            try await Self.checkFileCopyParent(parent, client: connection.dav)
        }
    }

    public func uploadFileCopies(_ sources: [NextcloudUploadSource], in expected: WebDAVFolderPage,
                                excluding roots: [URL], history: WebDAVFileCopyHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool,
                                reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> CloudUploadGroupReport {
        let (connection, displayed) = try checkedFolderPage(expected)
        guard displayed.canCreateFileCopy, let folder = displayed.observedFolder else { throw WebDAVFailure.fileCopyUnavailable }
        let files = sources.map { CloudUploadGroup.File(name: $0.name, bytes: $0.byteCount, source: $0) }
        guard CloudUploadGroup.valid(files, acceptsName: Self.acceptsFileCopyName, matches: WebDAVFolderIntent.matchesName)
        else { throw WebDAVFailure.invalidUploadGroup }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            try await Self.checkFileCopyParent(folder, client: client)
            return await CloudUploadGroup.perform(files, checkingSlot: { file in
                guard await current() else { throw WebDAVFailure.changed }
                guard let child = WebDAVServer.wireSegment(file.name) else { throw WebDAVFailure.invalidUploadGroup }
                guard !displayed.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, file.name) }),
                      try await client.inspectIfPresent(folder.path + [child]) == nil else { throw WebDAVFailure.nameInUse }
                try await file.source.validate(excluding: roots)
            }, reporting: progress, writing: { file in
                let read: @Sendable () async throws -> Data = { try await file.source.read(excluding: roots) }
                let outcome = try await Self.publishCheckedFileCopy(named: file.name, in: displayed,
                    client: client, history: history, confirming: current, reading: read, confirmingSource: { bytes in
                        guard try await read() == bytes else { throw WebDAVFailure.changed }
                    })
                return Self.uploadGroupOutcome(outcome)
            }, message: { ($0 as? WebDAVFailure ?? .unavailable).userMessage })
        }
    }

    public func uploadLocalFolder(_ source: NextcloudUploadFolder, named name: String, in expected: WebDAVFolderPage,
        excluding roots: [URL], folders: WebDAVFolderHistory, copies: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool,
        reporting progress: @escaping @MainActor @Sendable (Int, Int) -> Void) async throws -> NextcloudFolderUploadReport {
        let (connection, displayed) = try checkedFolderPage(expected)
        let classic = displayed.folder.provider == .ownCloudServer
        guard copies.provider == connection.provider, classic ? displayed.canUploadOwnCloudFolder : displayed.canCreateFileCopy
        else { throw WebDAVFailure.fileCopyUnavailable }
        let request = try Self.folderCreationIntent(named: name, in: displayed, on: connection)
        guard let nameSegment = WebDAVServer.wireSegment(name) else { throw FileOperationFailure.invalidRequest }
        let intended = request.route + [nameSegment]
        let local = source.folder
        let members = try Self.folderUploadMembers(in: local, parent: [], displayPrefix: "")
        guard members.allSatisfy({ WebDAVFolderIntent.supportsParent(intended + $0.source.parent) })
        else { throw WebDAVFailure.invalidUploadGroup }
        let client = connection.dav
        return try await run(deliveringSettlement: true) {
            try await source.validate(excluding: roots)
            let created = try await Self.publishCheckedFolder(request, on: client, history: folders, confirming: current,
                acceptingCreated: { !classic || $0.isIdentifiedUnsharedFolder },
                revalidating: { try await source.validate(excluding: roots) })
            guard let folder = created.listing else { return .init(folder: created.outcome, contents: nil, needsSubfolderReview: false) }
            let root = connection.page(for: folder)
            let checkRoot: @Sendable () async throws -> Void = {
                guard await current() else { throw WebDAVFailure.changed }
                let parent = try await client.inspect(request.route, collection: true)
                guard request.matchesParent(parent), !classic || parent.isIdentifiedUnsharedFolder else { throw WebDAVFailure.changed }
                try await Self.checkFileCopyParent(folder.subject, client: client)
            }
            var destinations: [[String]: WebDAVFolderPage] = [[]: root]
            var needsFolderReview = false
            let group = await CloudUploadGroup.perform(members, checkingSlot: { _ in
                guard await current(), classic ? root.canUploadOwnCloudFile : root.canCreateFileCopy,
                      local.subfolders.isEmpty || root.canCreateFolder
                else { throw WebDAVFailure.fileCopyUnavailable }
            }, reporting: progress, writing: { member in
                let parent = member.source.parent
                guard let target = destinations[parent] else { throw WebDAVFailure.changed }
                let checkedFolders = try (1..<(parent.count + 1)).map { length in
                    guard let folder = destinations[Array(parent.prefix(length))]?.observedFolder else { throw WebDAVFailure.changed }
                    return folder
                }
                let createsFolder: Bool = if case .folder = member.source { true } else { false }
                let checkTarget: @Sendable () async throws -> Void = {
                    try await checkRoot()
                    for folder in checkedFolders {
                        let observed = try await client.inspect(folder.path, collection: true)
                        guard folder.matchesFolder(observed), !classic || observed.isIdentifiedUnsharedFolder,
                              folder.path != target.folder.path
                            || (createsFolder ? observed.canCreateChildFolder : observed.canCreateChildFile) else { throw WebDAVFailure.changed }
                    }
                }
                switch member.source {
                case .folder(let child, let key, _):
                    let childRequest = try Self.folderCreationIntent(named: child.name, in: target, on: connection)
                    let occupied = destinations.values.compactMap(\.observedFolder)
                    let result = try await Self.publishCheckedFolder(childRequest, on: client, history: folders, confirming: current,
                        acceptingCreated: { candidate in
                            (!classic || candidate.isIdentifiedUnsharedFolder)
                                && request.parentID != candidate.fileID && request.parentInstanceID != candidate.instanceFileID
                                && occupied.allSatisfy { $0.fileID != candidate.fileID && $0.instanceFileID != candidate.instanceFileID }
                        },
                        revalidating: {
                            try await source.validate(excluding: roots)
                            try await checkTarget()
                        })
                    switch result.outcome {
                    case .created:
                        guard let listing = result.listing else { throw WebDAVFailure.changed }
                        destinations[parent + [key]] = connection.page(for: listing)
                        return .verified
                    case .nameInUse: throw WebDAVFailure.nameInUse
                    case .createdWithLocalRecord: needsFolderReview = true; return .verifiedWithRecord
                    case .acceptedByServer: throw WebDAVFailure.changed
                    case .refusedWithLocalRecord: needsFolderReview = true; return .stoppedWithRecord
                    case .needsReview: needsFolderReview = true; return .unconfirmed
                    }
                case .file(let file, let local, _):
                    let read: @Sendable () async throws -> Data = {
                        try await source.read(file.source, from: local, excluding: roots)
                    }
                    let outcome: WebDAVFileCopyOutcome
                    if classic {
                        outcome = try await Self.publishCheckedOwnCloudFile(named: file.name, byteCount: file.bytes, in: target,
                            on: client, history: copies, confirming: current, reading: read, preparingSource: {
                                try await source.validate(excluding: roots)
                            }, recheckingScope: checkTarget)
                    } else {
                        outcome = try await Self.publishCheckedFileCopy(named: file.name, in: target, client: client,
                            history: copies, confirming: current, reading: {
                                try await checkTarget()
                                return try await read()
                            }, confirmingSource: { expectedBytes in
                                guard try await read() == expectedBytes else { throw WebDAVFailure.changed }
                                try await checkTarget()
                            })
                    }
                    return Self.uploadGroupOutcome(outcome)
                }
            }, message: { ($0 as? WebDAVFailure ?? .unavailable).userMessage })
            return .init(folder: created.outcome, contents: group, needsSubfolderReview: needsFolderReview)
        }
    }

    private enum LocalFolderMember: Sendable {
        case folder(ResidentUploadFolder, key: String, parent: [String])
        case file(CloudUploadGroup.File<ResidentLocalFileSource>, in: ResidentUploadFolder, parent: [String])

        var parent: [String] {
            switch self {
            case .folder(_, _, let path), .file(_, _, let path): path
            }
        }
    }

    private static func folderUploadMembers(in folder: ResidentUploadFolder, parent: [String], displayPrefix: String) throws
        -> [CloudUploadGroup.File<LocalFolderMember>] {
        var members = folder.files.map {
            CloudUploadGroup.File<LocalFolderMember>(name: displayPrefix + $0.name, bytes: $0.bytes, source: .file($0, in: folder, parent: parent))
        }
        for child in folder.subfolders {
            guard let key = WebDAVServer.wireSegment(child.name) else { throw WebDAVFailure.invalidUploadGroup }
            let path = displayPrefix + child.name + "/"
            members.append(.init(name: path, bytes: 0, source: .folder(child, key: key, parent: parent)))
            members += try folderUploadMembers(in: child, parent: parent + [key], displayPrefix: path)
        }
        return members
    }

    private static func uploadGroupOutcome(_ outcome: WebDAVFileCopyOutcome) -> CloudUploadGroup.Outcome {
        switch outcome {
        case .created: .verified
        case .createdWithLocalRecord: .verifiedWithRecord
        case .needsReview: .unconfirmed
        case .stoppedWithLocalRecord: .stoppedWithRecord
        }
    }

    public func createEmptyTextFile(named name: String, in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
                                    confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        guard Self.acceptsFileCopyName(name) else { throw FileOperationFailure.invalidRequest }
        if expected.folder.provider == .ownCloudServer {
            return try await createOwnCloudFileCopy(nil, named: name, in: expected, excluding: [],
                history: history, confirming: current, reporting: { _, _ in })
        }
        return try await createFileCopy(named: name, in: expected, history: history, confirming: current,
            reading: { Data() }, confirmingSource: { _ in })
    }

    public func duplicateNextcloudFile(_ item: WebDAVItem, named name: String, in expected: WebDAVFolderPage,
        history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        guard expected.folder.provider == .nextcloud else { throw WebDAVFailure.fileCopyUnavailable }
        return try await duplicateFile(item, named: name, in: expected, history: history, confirming: current)
    }

    public func duplicateFile(_ item: WebDAVItem, named name: String, in expected: WebDAVFolderPage,
        history: WebDAVFileCopyHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileCopyOutcome {
        let (connection, page) = try checkedFolderPage(expected)
        guard history.provider == connection.provider else { throw WebDAVFailure.fileCopyUnavailable }
        guard let file = page.duplicationResource(for: item) else { throw WebDAVFailure.unsupportedFile }
        guard Self.acceptsUnusedSiblingName(name, differingFrom: file.name) else { throw FileOperationFailure.invalidRequest }
        let scope: WebDAVUnsharedExport = connection.provider == .ownCloudServer ? .ownCloudServer : .classic
        let limit = scope == .ownCloudServer ? Self.maximumOwnCloudDuplicateBytes : NextcloudUploadSource.maximumBytes
        let read: @Sendable () async throws -> Data = {
            try await connection.dav.readFile(file, upTo: limit, unsharedExport: scope)
        }
        return try await createFileCopy(named: name, in: page, history: history, confirming: current, duplicating: file,
            reading: read, confirmingSource: { expected in
                guard try await read() == expected else { throw WebDAVFailure.changed }
            })
    }

    private func createFileCopy(named name: String, in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory,
                                confirming current: @escaping @MainActor @Sendable () -> Bool,
                                duplicating original: WebDAVResource? = nil,
                                distinctFrom sourceIdentity: WebDAVResource? = nil,
                                reading source: @escaping @Sendable () async throws -> Data,
                                confirmingSource: @escaping @Sendable (Data) async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        return try await run(deliveringSettlement: true) {
            try await Self.publishCheckedFileCopy(named: name, in: displayed, client: connection.dav, history: history,
                confirming: current, duplicating: original, distinctFrom: sourceIdentity ?? original,
                reading: source, confirmingSource: confirmingSource)
        }
    }

    private static func checkFileCopyParent(_ folder: WebDAVResource, client: WebDAVClient) async throws {
        let observed = try await client.inspect(folder.path, collection: true)
        guard folder.matchesFolder(observed), observed.canCreateChildFile else { throw WebDAVFailure.changed }
    }

    private static func publishCheckedFileCopy(named name: String, in displayed: WebDAVFolderPage,
        client: WebDAVClient, history: WebDAVFileCopyHistory, confirming current: @MainActor @Sendable () -> Bool,
        duplicating original: WebDAVResource? = nil, distinctFrom sourceIdentity: WebDAVResource? = nil,
        reading source: @Sendable () async throws -> Data,
        confirmingSource: @Sendable (Data) async throws -> Void) async throws -> WebDAVFileCopyOutcome {
        let provider = displayed.folder.provider
        let classicDuplicate = displayed.allowsOwnCloudDuplicate && original != nil
        let scope: WebDAVUnsharedExport = classicDuplicate ? .ownCloudServer : .classic
        let maximum = classicDuplicate ? Self.maximumOwnCloudDuplicateBytes : NextcloudUploadSource.maximumBytes
        guard history.provider == provider, displayed.canCreateFileCopy || classicDuplicate, let folder = displayed.observedFolder,
              let parentID = folder.fileID, let parentInstanceID = folder.instanceFileID else { throw WebDAVFailure.fileCopyUnavailable }
        guard Self.acceptsFileCopyName(name), let child = WebDAVServer.wireSegment(name) else { throw FileOperationFailure.invalidRequest }
        guard !displayed.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) }) else { throw WebDAVFailure.nameInUse }
        let path = folder.path, destination = path + [child]
        let crossesFolders = original.map { !$0.path.dropLast().elementsEqual(path) } ?? false
        guard !crossesFolders || classicDuplicate else { throw WebDAVFailure.fileCopyUnavailable }
        let account = try WebDAVFolderIntent.accountBinding(client, provider: provider)
        let ancestors = try await client.folderCreationAncestors(of: path)
        guard !ancestors.contains(where: { $0.instanceFileID == parentInstanceID }) else { throw WebDAVFailure.changed }
        try await checkFileCopyParent(folder, client: client)
        guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
        guard await current() else { throw WebDAVFailure.changed }
        let bytes = try await source()
        guard bytes.count <= maximum else { throw WebDAVFailure.responseLimit }
        let version = bytes.count <= CloudUploadGroupReport.maximumFileBytes ? 1 : 2
        let intent = WebDAVFileCopyIntent(version: version, id: UUID(), account: account, path: path, parentID: parentID,
            parentInstanceID: parentInstanceID, name: name, bytes: bytes.count, digest: Data(SHA256.hash(data: bytes)))
        let record = try await history.add(intent)
        var submitted = false
        do {
            try await client.recheckFolderCreationAncestors(ancestors)
            try await checkFileCopyParent(folder, client: client)
            guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
            try await confirmingSource(bytes)
            if crossesFolders {
                try await client.recheckFolderCreationAncestors(ancestors)
                try await checkFileCopyParent(folder, client: client)
                guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
            }
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            submitted = true
            let reply: WebDAVHTTPResponse
            if let original { reply = try await client.duplicateFile(original, to: destination, scope: scope, withinParent: !crossesFolders) }
            else { reply = try await client.createFileCopy(destination, bytes: bytes) }
            if reply.status == 412 {
                // The named item could belong to a different request,
                // including a prior delivery whose response was lost.
                return .needsReview
            }
            guard reply.status == 201, let offeredID = reply.createdFileID, WebDAVResource.validFileID(offeredID),
                  let result = try await client.inspectIfPresent(destination), result.instanceFileID == offeredID,
                  scope.admitsFile(result), result.byteCount == Int64(bytes.count) else { return .needsReview }
            if let sourceIdentity, result.fileID == sourceIdentity.fileID || result.instanceFileID == sourceIdentity.instanceFileID {
                return .needsReview
            }
            guard try await client.readFile(result, upTo: maximum, unsharedExport: scope) == bytes
            else { return .needsReview }
            if classicDuplicate, let original {
                let stillOriginal = try await client.inspect(original.path, collection: false)
                guard scope.admitsFile(stillOriginal), original.matchesFileVersion(stillOriginal) else { return .needsReview }
            }
            try await client.recheckFolderCreationAncestors(ancestors)
            try await checkFileCopyParent(folder, client: client)
            return await Self.retireFileCopy(record, in: history) ? .created : .createdWithLocalRecord
        } catch {
            if submitted { return .needsReview }
            guard await Self.retireFileCopy(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    public func pendingFileCopies(in expected: WebDAVFolderPage, history: WebDAVFileCopyHistory) async throws -> [WebDAVFileCopyReview] {
        let (connection, page) = try checkedFolderPage(expected)
        guard history.provider == connection.provider, page.canReviewFileCopies else { throw WebDAVFailure.fileCopyUnavailable }
        let account = try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider)
        let result = try await history.pending(account: account)
        _ = try checkedFolderPage(expected)
        return result.filter { $0.intent.path.starts(with: page.folder.path) }
    }

    public func checkFileCopy(_ review: WebDAVFileCopyReview, in expected: WebDAVFolderPage,
                              history: WebDAVFileCopyHistory) async throws -> WebDAVFileCopyState {
        let (client, page) = try checkedFileCopyReview(review, in: expected, history: history)
        let intent = review.intent
        let ownCloud = page.folder.provider == .ownCloudServer
        let route: WebDAVChunkedUpload = ownCloud ? .ownCloudServer : .nextcloud
        let scope = route.exportScope
        let maximum = ownCloud ? Self.maximumOwnCloudDuplicateBytes : NextcloudUploadSource.maximumBytes
        guard page.folder.path == intent.path else { return .parentNotOpen }
        guard let folder = page.observedFolder, intent.matchesParent(folder), let child = WebDAVServer.wireSegment(intent.name)
        else { throw WebDAVFailure.changed }
        return try await run {
            let record = try await history.reserve(review)
            defer { withExtendedLifetime(record) {} }
            let ancestors = try await client.folderCreationAncestors(of: intent.path)
            guard try intent.matchesParent(await client.inspect(intent.path, collection: true)) else { throw WebDAVFailure.changed }
            let observed = try await client.inspectIfPresent(intent.path + [child])
            let state: WebDAVFileCopyState
            if let observed {
                if scope.admitsFile(observed), observed.byteCount == Int64(intent.bytes), observed.etag?.isStrong == true {
                    if intent.version == route.stagedRecordVersion {
                        let digest = try await client.hashStagedFileCopy(observed, in: folder, route: route)
                        state = digest == intent.digest ? .matchingBytes : .otherItem
                    } else {
                        let bytes = try await client.readFile(observed, upTo: maximum, unsharedExport: scope)
                        state = intent.matches(bytes) ? .matchingBytes : .otherItem
                    }
                } else { state = .otherItem }
            } else { state = .nameVacant }
            try await client.recheckFolderCreationAncestors(ancestors)
            guard try intent.matchesParent(await client.inspect(intent.path, collection: true)) else { throw WebDAVFailure.changed }
            return state
        }
    }

    public func clearFileCopy(_ review: WebDAVFileCopyReview, in expected: WebDAVFolderPage,
                              history: WebDAVFileCopyHistory) async throws {
        _ = try checkedFileCopyReview(review, in: expected, history: history)
        try await run { try await history.retire(history.reserve(review)) }
    }

    private func checkedFileCopyReview(_ review: WebDAVFileCopyReview, in expected: WebDAVFolderPage,
                                       history: WebDAVFileCopyHistory) throws -> (WebDAVClient, WebDAVFolderPage) {
        let (connection, page) = try checkedFolderPage(expected)
        guard history.provider == connection.provider, page.canReviewFileCopies, review.intent.path.starts(with: page.folder.path),
              try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider) == review.intent.account else {
            throw WebDAVFailure.changed
        }
        let route: WebDAVChunkedUpload = connection.provider == .ownCloudServer ? .ownCloudServer : .nextcloud
        guard route.readsRecord(version: review.intent.version) else { throw WebDAVFailure.activityUnavailable }
        return (connection.dav, page)
    }

    private static func retireFileCopy(_ receipt: WebDAVFileCopyHistory.Reservation, in history: WebDAVFileCopyHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(receipt); return true }
            catch { return false }
        }.value
    }

    public func renameNextcloudFile(_ item: WebDAVItem, to name: String, in expected: WebDAVFolderPage,
        history: WebDAVFileRenameHistory, confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileRenameOutcome {
        guard expected.folder.provider == .nextcloud else { throw WebDAVFailure.renameUnavailable }
        return try await renameFile(item, to: name, in: expected, history: history, confirming: current)
    }

    public func renameFile(_ item: WebDAVItem, to name: String, in expected: WebDAVFolderPage, history: WebDAVFileRenameHistory,
        confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileRenameOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        let provider = connection.provider
        guard history.provider == provider, let file = displayed.renameResource(for: item), let folder = displayed.observedFolder,
              let parentID = folder.fileID, let parentInstanceID = folder.instanceFileID,
              let fileID = file.fileID, let fileInstanceID = file.instanceFileID, let size = file.byteCount, let tag = file.etag
        else { throw WebDAVFailure.renameUnavailable }
        guard Self.acceptsUnusedSiblingName(name, differingFrom: file.name), let child = WebDAVServer.wireSegment(name)
        else { throw FileOperationFailure.invalidRequest }
        guard !displayed.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, name) })
        else { throw WebDAVFailure.nameInUse }
        let client = connection.dav, destination = folder.path + [child]
        let account = try WebDAVFolderIntent.accountBinding(client, provider: provider)
        let intent = WebDAVFileRenameIntent(version: 1, id: UUID(), account: account, path: folder.path,
            parentID: parentID, parentInstanceID: parentInstanceID, fileID: fileID, fileInstanceID: fileInstanceID,
            previous: file.name, proposed: name, byteCount: size, validator: WebDAVFileRenameIntent.digest(tag))
        return try await run(deliveringSettlement: true) {
            let ancestors = try await client.folderCreationAncestors(of: folder.path)
            guard !ancestors.contains(where: { $0.instanceFileID == parentInstanceID }) else { throw WebDAVFailure.changed }
            func checkParent() async throws {
                try await client.recheckFolderCreationAncestors(ancestors)
                let parent = try await client.inspect(folder.path, collection: true)
                guard intent.matchesParent(parent), parent.canCreateChildFile else { throw WebDAVFailure.changed }
            }
            func checkRename() async throws -> WebDAVResource {
                try await checkParent()
                guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
                let current = try await client.inspect(file.path, collection: false)
                guard current.canRenameFile(on: provider), intent.matchesOrigin(current, on: provider) else { throw WebDAVFailure.changed }
                return current
            }
            return try await Self.performFileLocationChange(intent, history: history, confirming: current, checking: checkRename) { currentSource in
                let result = try await client.renameFile(currentSource, to: destination, on: provider)
                guard result.status == 201, result.createdFileID == fileInstanceID,
                      try await client.inspectIfPresent(file.path) == nil,
                      let target = try await client.inspectIfPresent(destination), intent.matchesTarget(target, on: provider) else { return false }
                try await checkParent()
                return true
            }
        }
    }

    public func moveNextcloudFile(_ item: WebDAVItem, in expected: WebDAVFolderPage, to receiving: WebDAVFolderPage,
                                  history: WebDAVFileRenameHistory,
                                  confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileRenameOutcome {
        guard expected.folder.provider == .nextcloud else { throw WebDAVFailure.renameUnavailable }
        return try await moveFile(item, in: expected, to: receiving, history: history, confirming: current)
    }

    public func moveFile(_ item: WebDAVItem, in expected: WebDAVFolderPage, to receiving: WebDAVFolderPage,
                         history: WebDAVFileRenameHistory,
                         confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> WebDAVFileRenameOutcome {
        let (connection, displayed) = try checkedFolderPage(expected)
        let provider = connection.provider
        guard history.provider == provider, let selected = displayed.moveSource(for: item, to: receiving),
              let parentID = selected.original.fileID, let parentInstanceID = selected.original.instanceFileID,
              let receiverID = selected.target.fileID, let receiverInstanceID = selected.target.instanceFileID,
              let fileID = selected.file.fileID, let fileInstanceID = selected.file.instanceFileID,
              let size = selected.file.byteCount, let tag = selected.file.etag, let name = selected.file.path.last else {
            throw WebDAVFailure.renameUnavailable
        }
        guard !receiving.items.contains(where: { WebDAVFolderIntent.matchesName($0.name, selected.file.name) }) else { throw WebDAVFailure.nameInUse }
        let client = connection.dav, destination = selected.target.path + [name]
        let account = try WebDAVFolderIntent.accountBinding(client, provider: provider)
        let intent = WebDAVFileRenameIntent(version: 2, id: UUID(), account: account, path: selected.original.path,
            parentID: parentID, parentInstanceID: parentInstanceID, fileID: fileID, fileInstanceID: fileInstanceID,
            previous: selected.file.name, proposed: selected.file.name, byteCount: size, validator: WebDAVFileRenameIntent.digest(tag),
            receivingParent: .init(path: selected.target.path, id: receiverID, instanceID: receiverInstanceID))
        return try await run(deliveringSettlement: true) {
            guard await current() else { throw WebDAVFailure.changed }
            let parents = try await Self.ownedMoveParents(intent, on: provider, using: client)
            func checkParents() async throws {
                _ = try await Self.ownedMoveParents(intent, on: provider, using: client, matching: parents)
            }
            return try await Self.performFileLocationChange(intent, history: history, confirming: current, checking: {
                try await checkParents()
                guard try await client.inspectIfPresent(destination) == nil else { throw WebDAVFailure.nameInUse }
                guard let source = try await client.inspectOwnedClassicResource(selected.file.path, folder: false, on: provider),
                      source.canMoveFile(on: provider), intent.matchesOrigin(source, on: provider) else { throw WebDAVFailure.changed }
                return source
            }) { source in
                let result = try await client.moveFile(source, to: destination, on: provider)
                guard result.status == 201, result.createdFileID == fileInstanceID,
                      try await client.inspectIfPresent(source.path) == nil,
                      let target = try await client.inspectOwnedClassicResource(destination, folder: false, on: provider),
                      intent.matchesTarget(target, on: provider)
                else { return false }
                try await checkParents()
                return true
            }
        }
    }

    private static func performFileLocationChange(_ intent: WebDAVFileRenameIntent, history: WebDAVFileRenameHistory,
        confirming current: @MainActor @Sendable () -> Bool, checking check: () async throws -> WebDAVResource,
        submitting submit: (WebDAVResource) async throws -> Bool) async throws -> WebDAVFileRenameOutcome {
        _ = try await check()
        guard await current() else { throw WebDAVFailure.changed }
        let record = try await history.add(intent)
        var submitted = false
        do {
            let source = try await check()
            guard await current() else { throw WebDAVFailure.changed }
            try Task.checkCancellation()
            submitted = true
            guard try await submit(source) else { return .needsReview }
            return await retireRenameRecord(record, in: history) ? .renamed : .renamedWithLocalRecord
        } catch {
            if submitted { return .needsReview }
            guard await retireRenameRecord(record, in: history) else { return .stoppedWithLocalRecord }
            throw error
        }
    }

    private static func ownedMoveParents(_ intent: WebDAVFileRenameIntent, on provider: WebDAVProvider, using client: WebDAVClient,
        matching expected: [[String]: WebDAVResource]? = nil) async throws -> [[String]: WebDAVResource] {
        let original = intent.originalParent, destination = intent.targetParent
        let paths = Set([original.path, destination.path].flatMap { path in
            (0...path.count).map { Array(path.prefix($0)) }
        }).sorted { $0.count == $1.count ? $0.lexicographicallyPrecedes($1) : $0.count < $1.count }
        var parents: [[String]: WebDAVResource] = [:], identities: Set<String> = []
        for path in paths {
            guard let folder = try await client.inspectOwnedClassicResource(path, folder: true, on: provider), let id = folder.instanceFileID,
                  identities.insert(id).inserted,
                  expected.map({ $0[path]?.matchesFolder(folder) == true }) != false,
                  path != original.path || original.matches(folder),
                  path != destination.path || destination.matches(folder) && folder.canCreateChildFile
            else { throw WebDAVFailure.changed }
            parents[path] = folder
        }
        return parents
    }

    public func pendingFileRenames(in expected: WebDAVFolderPage, history: WebDAVFileRenameHistory) async throws -> [WebDAVFileRenameReview] {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canReviewFileRenames, history.provider == connection.provider else { throw WebDAVFailure.renameUnavailable }
        let result = try await history.pending(account: WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider))
        _ = try checkedFolderPage(expected)
        return result.filter { record in
            (!record.intent.isMove || connection.provider.usesClassicFileAPIs)
                && (page.folder.isRoot || record.intent.involves(page.folder.path))
        }
    }

    public func checkFileRename(_ review: WebDAVFileRenameReview, in expected: WebDAVFolderPage,
                                history: WebDAVFileRenameHistory) async throws -> WebDAVFileRenameState {
        let (client, page) = try checkedFileRename(review, in: expected, history: history)
        let provider = page.folder.provider
        let intent = review.intent
        guard let from = WebDAVServer.wireSegment(intent.previous), let to = WebDAVServer.wireSegment(intent.proposed)
        else { throw WebDAVFailure.activityUnavailable }
        if intent.isMove {
            guard let shown = page.observedFolder, intent.originalParent.matches(shown) || intent.targetParent.matches(shown)
            else { return .parentNotOpen }
            let outcome: WebDAVFileRenameState = try await run {
                let record = try await history.reserve(review)
                defer { withExtendedLifetime(record) {} }
                let parents = try await Self.ownedMoveParents(intent, on: provider, using: client)
                let original = try await client.inspectOwnedClassicResource(intent.path + [from], folder: false, on: provider, allowsMissing: true)
                let moved = try await client.inspectOwnedClassicResource(intent.targetParent.path + [to], folder: false, on: provider, allowsMissing: true)
                _ = try await Self.ownedMoveParents(intent, on: provider, using: client, matching: parents)
                if original == nil, let moved, intent.matchesTarget(moved, on: provider) { return .newNameVisible }
                if let original, intent.matchesOrigin(original, on: provider), moved?.instanceFileID != intent.fileInstanceID { return .originalVisible }
                return .changed
            }
            _ = try checkedFileRename(review, in: expected, history: history)
            return outcome
        }
        guard page.folder.path == intent.path, let parent = page.observedFolder, intent.matchesParent(parent)
        else { return .parentNotOpen }
        let outcome: WebDAVFileRenameState = try await run {
            let record = try await history.reserve(review)
            defer { withExtendedLifetime(record) {} }
            let ancestors = provider == .ownCloudServer ? try await client.folderCreationAncestors(of: parent.path) : []
            try await Self.checkCopyParent(parent, using: client)
            let original = try await client.inspectIfPresent(intent.path + [from])
            let renamed = try await client.inspectIfPresent(intent.path + [to])
            try await Self.checkCopyParent(parent, using: client)
            try await client.recheckFolderCreationAncestors(ancestors)
            if original == nil, let renamed, intent.matchesTarget(renamed, on: provider) { return .newNameVisible }
            if let original, intent.matchesOrigin(original, on: provider),
               renamed?.instanceFileID != intent.fileInstanceID { return .originalVisible }
            return .changed
        }
        _ = try checkedFileRename(review, in: expected, history: history)
        return outcome
    }

    public func clearFileRename(_ review: WebDAVFileRenameReview, in expected: WebDAVFolderPage,
                                 history: WebDAVFileRenameHistory) async throws {
        _ = try checkedFileRename(review, in: expected, history: history)
        let record = try await history.reserve(review)
        _ = try checkedFileRename(review, in: expected, history: history)
        try await history.retire(record)
    }

    private func checkedFileRename(_ review: WebDAVFileRenameReview, in expected: WebDAVFolderPage, history: WebDAVFileRenameHistory)
        throws -> (WebDAVClient, WebDAVFolderPage) {
        let (connection, page) = try checkedFolderPage(expected)
        guard page.canReviewFileRenames, history.provider == connection.provider,
              !review.intent.isMove || connection.provider.usesClassicFileAPIs,
              page.folder.isRoot || review.intent.involves(page.folder.path),
              try WebDAVFolderIntent.accountBinding(connection.dav, provider: connection.provider) == review.intent.account
        else { throw WebDAVFailure.changed }
        return (connection.dav, page)
    }

    private static func retireRenameRecord(_ record: WebDAVFileRenameHistory.Reservation, in history: WebDAVFileRenameHistory) async -> Bool {
        await Task.detached(priority: .utility) {
            do { try await history.retire(record); return true }
            catch { return false }
        }.value
    }

    private func checkedFolderPage(_ expected: WebDAVFolderPage) throws -> (Connection, WebDAVFolderPage) {
        try Task.checkCancellation()
        guard let connection, connection.id == expected.folder.connectionID, connection.provider == expected.folder.provider,
              let page, page.id == expected.id else { throw WebDAVFailure.changed }
        return (connection, page)
    }

    private static func retireFolderRecord(_ receipt: WebDAVFolderHistory.Reservation, in history: WebDAVFolderHistory) async -> Bool {
        // Once the provider outcome is known, local cleanup can drain even
        // if the originating window has stopped waiting for it.
        await Task.detached(priority: .utility) {
            do { try await history.retire(receipt); return true }
            catch { return false }
        }.value
    }

    private func checkedTrashFile(_ item: WebDAVItem, in expected: WebDAVFolderPage, allowingStaging: Bool = false)
        throws -> (Connection, NextcloudTrashEntry) {
        let (connection, page) = try checkedFolderPage(expected)
        guard connection.provider == .nextcloud, page.folder.isTrash,
              let row = page.items.first(where: { $0.id == item.id }), let selected = row.trashed,
              selected.canDownloadCopy || allowingStaging && !page.isIncomplete && selected.canDownloadStagedCopy
        else { throw WebDAVFailure.unsupportedFile }
        return (connection, selected)
    }

    private func checkedItem(_ item: WebDAVItem, in expected: WebDAVFolderPage) throws -> (Connection, WebDAVItem, WebDAVResource) {
        try Task.checkCancellation()
        guard let connection, connection.id == expected.folder.connectionID,
              let page, page.id == expected.id, !page.folder.isMetadataSearch, let row = page.items.first(where: { $0.id == item.id }),
              let resource = row.resource, !resource.isFolder else {
            throw WebDAVFailure.changed
        }
        return (connection, row, resource)
    }

    public func disconnect() async {
        generation = UUID()
        connection = nil
        page = nil
        tagOffer = nil
        pending?.cancel()
        await pending?.drain()
    }

    private func run<Value: Sendable>(deliveringSettlement: Bool = false, discarding discard: (@Sendable (Value) async -> Void)? = nil,
                                     _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try Task.checkCancellation()
        guard pending == nil else { throw WebDAVFailure.busy }
        let generation = generation, id = UUID()
        let worker = Task { try await work() }
        pending = .init(id: id, cancel: { worker.cancel() }, drain: { _ = await worker.result })
        defer { if pending?.id == id { pending = nil } }
        return try await withTaskCancellationHandler {
            let result = try await worker.value
            do {
                if !deliveringSettlement { try Task.checkCancellation() }
                guard self.generation == generation else { throw WebDAVFailure.changed }
                return result
            } catch {
                await discard?(result)
                throw error
            }
        } onCancel: { worker.cancel() }
    }
}
