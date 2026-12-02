import CoreFoundation
import Darwin
import ExplorerCore
@_spi(ApplicationOwnership) import FileOperations
import Foundation

/// An explicitly chosen local folder's identity, for inspecting a listed
/// child's availability. This value carries no access or mutation grant.
@_spi(ApplicationOwnership)
public struct CloudFolderObservation: Equatable, Sendable {
    public static let maximumSearchRevealItems = 16
    public let url: URL
    private let identity: EntrySnapshot
    public let rootURL: URL
    private let rootIdentity: EntrySnapshot

    public var metadataSearchFolder: CloudSearchFolder {
        .init(directory: url, identity: identity.listedIdentity, root: rootURL, rootIdentity: rootIdentity.listedIdentity)
    }

    var isICloudDriveRoot: Bool {
        rootURL.pathComponents.suffix(3).elementsEqual(["Library", "Mobile Documents", "com~apple~CloudDocs"])
    }

    static func observe(_ url: URL) throws -> Self {
        guard InlineFilePreview.isLocalURL(url), url.path != "/", !AutomaticMetadataPolicy.excludes(url) else {
            throw LocalStorageError.unavailable
        }
        let parent = try DirectoryAnchor(url, resolve: false)
        try requireResidentLocal(parent)
        try parent.validate()
        return atRoot(url, parent.identity)
    }

    private static func atRoot(_ url: URL, _ identity: EntrySnapshot) -> Self {
        Self(url: url, identity: identity, rootURL: url, rootIdentity: identity)
    }

    /// Stable identity for an explicitly remembered drive root. The bookmark
    /// supplies the URL and access. This record only binds it to the same folder.
    @_spi(ApplicationOwnership) public struct RememberedRoot: Codable, Equatable, Sendable {
        private let path: Data
        private let volume: UUID
        private let inode: ino_t
        private let birthSeconds: Int
        private let birthNanoseconds: Int

        fileprivate init(in directory: DirectoryAnchor) throws {
            var facts = stat(), filesystem = statfs()
            guard fstatfs(directory.fd, &filesystem) == 0,
                  withUnsafeBytes(of: &filesystem.f_fstypename, { $0.prefix { $0 != 0 }.elementsEqual("apfs".utf8) }),
                  fstat(directory.fd, &facts) == 0, EntrySnapshot(facts).sameObject(as: directory.identity),
                  facts.st_flags & UInt32(SF_DATALESS | SF_FIRMLINK) == 0,
                  facts.st_ino > 0, facts.st_birthtimespec.tv_sec > 0 else { throw LocalStorageError.unavailable }
            path = Data(directory.url.path.utf8)
            volume = try ConnectionWorkspaceVolumeIdentity.read(directory.fd)
            inode = facts.st_ino
            birthSeconds = facts.st_birthtimespec.tv_sec
            birthNanoseconds = facts.st_birthtimespec.tv_nsec
            try directory.validate()
        }

        func open(_ url: URL) throws -> CloudFolderObservation {
            guard path.elementsEqual(url.path.utf8) else { throw LocalStorageError.unavailable }
            let anchor = try DirectoryAnchor(url, resolve: false)
            try CloudFolderObservation.requireResidentLocal(anchor)
            guard try Self(in: anchor) == self else { throw LocalStorageError.unavailable }
            return CloudFolderObservation.atRoot(url, anchor.identity)
        }
    }

    func rememberedRoot() throws -> RememberedRoot {
        guard url == rootURL else { throw LocalStorageError.unavailable }
        let (root, _) = try openCurrentDirectory()
        return try .init(in: root)
    }

    /// This tests the shape of a navigation request only. The worker must
    /// still prove the original root, current folder, and requested neighbor.
    public func isAdjacent(_ candidate: URL) -> Bool {
        guard InlineFilePreview.isLocalURL(candidate), candidate.path != "/", candidate.path != url.path,
              !AutomaticMetadataPolicy.excludes(candidate) else { return false }
        return candidate.deletingLastPathComponent().path.utf8.elementsEqual(url.path.utf8)
            || (url.path != rootURL.path && url.deletingLastPathComponent().path.utf8.elementsEqual(candidate.path.utf8))
    }

    public func isAncestor(_ candidate: URL) -> Bool {
        !AutomaticMetadataPolicy.excludes(candidate) && DirectoryAnchor.isCloudAncestor(candidate, of: url, within: rootURL)
    }

    func ancestorFolder(_ candidate: URL, check: () throws -> Void) throws -> Self {
        try check()
        guard isAncestor(candidate) else { throw LocalStorageError.unavailable }
        let (root, current) = try openCurrentDirectory()
        let target = try root.openDescendant(candidate, requiringResident: true)
        try Self.requireResidentLocal(target)
        try check()
        try current.validate()
        try target.validate()
        try root.validate()
        return Self(url: target.url, identity: target.identity, rootURL: rootURL, rootIdentity: rootIdentity)
    }

    func neighboringFolder(_ candidate: URL, matching row: FileEntry?, check: () throws -> Void) throws -> Self {
        try check()
        guard isAdjacent(candidate) else { throw LocalStorageError.unavailable }
        let (root, current) = try openCurrentDirectory()
        let child = try root.openCloudNeighbor(candidate, from: current, matching: row)
        try Self.requireResidentLocal(child)
        try check()
        try current.validate()
        try child.validate()
        try root.validate()
        return Self(url: candidate, identity: child.identity, rootURL: rootURL, rootIdentity: rootIdentity)
    }

    func destinationForSearchResults(_ entries: [FileEntry], enteringDirectory: Bool, check: () throws -> Void) throws -> Self {
        try check()
        guard (1...Self.maximumSearchRevealItems).contains(entries.count), let first = entries.first,
              Set(entries.map(\.url)).count == entries.count,
              !enteringDirectory || (entries.count == 1 && first.kind == .directory),
              let listedParent = first.listedSearchParent else { throw LocalStorageError.unavailable }
        let parentURL = first.url.deletingLastPathComponent()
        guard entries.allSatisfy({ entry in
            InlineFilePreview.isLocalURL(entry.url) && !AutomaticMetadataPolicy.excludes(entry.url)
                && entry.url.deletingLastPathComponent().path.utf8.elementsEqual(parentURL.path.utf8)
                && entry.listedSearchParent == listedParent
        }) else { throw LocalStorageError.unavailable }
        let (root, current) = try openCurrentDirectory()
        let parent = try current.openDescendant(parentURL, requiringResident: true)
        guard parent.identity.listedIdentity == listedParent else { throw LocalStorageError.unavailable }
        try Self.requireResidentLocal(parent)
        try parent.validate()
        let children = try entries.map { entry -> (name: String, observed: stat) in
            try check()
            let name = entry.url.lastPathComponent
            var observed = stat()
            guard fstatat(parent.fd, name, &observed, AT_SYMLINK_NOFOLLOW) == 0,
                  observed.st_dev == parent.device, observed.st_flags & UInt32(SF_FIRMLINK) == 0,
                  entry.kind == .directory ? entry.matchesListedDirectory(observed)
                    : entry.listedIdentity != nil && entry.matchesListedFile(observed) else { throw LocalStorageError.unavailable }
            return (name, observed)
        }
        let directory: DirectoryAnchor
        if enteringDirectory, let child = children.first {
            directory = try parent.openDescendant(first.url, requiringResident: true)
            let values = try directory.url.resourceValues(forKeys: [.isPackageKey])
            guard directory.identity.sameObject(as: EntrySnapshot(child.observed)), values.isPackage != true else {
                throw LocalStorageError.unavailable
            }
        } else {
            directory = parent
        }
        for child in children {
            try check()
            try Self.validateChild(named: child.name, in: parent, matching: child.observed)
        }
        try directory.validate()
        try current.validate()
        try root.validate()
        return Self(url: directory.url, identity: directory.identity, rootURL: rootURL, rootIdentity: rootIdentity)
    }

    func openCurrentDirectory() throws -> (root: DirectoryAnchor, current: DirectoryAnchor) {
        let root = try DirectoryAnchor(rootURL, resolve: false)
        guard root.identity.sameObject(as: rootIdentity) else { throw LocalStorageError.unavailable }
        let current = try root.openDescendant(url, requiringResident: true)
        guard current.identity.sameObject(as: identity) else { throw LocalStorageError.unavailable }
        try Self.requireResidentLocal(root)
        if current !== root { try Self.requireResidentLocal(current) }
        try root.validate()
        return (root, current)
    }

    func revalidate() throws {
        let directory = try openCurrentDirectory()
        try directory.current.validate()
        try directory.root.validate()
    }

    private static func requireResidentLocal(_ anchor: DirectoryAnchor) throws {
        var facts = stat()
        guard anchor.isOnLocalVolume, fstat(anchor.fd, &facts) == 0,
              facts.st_flags & UInt32(SF_FIRMLINK | SF_DATALESS) == 0 else {
            throw LocalStorageError.unavailable
        }
    }

    func availability(of entry: FileEntry, check: () throws -> Void) throws -> LocalCloudAvailability? {
        try withCurrentFile(entry, check: check) { parent, before in
            try LocalCloudAvailability.inspectNative(at: entry.url, matching: before, in: parent,
                includeSyncStatus: true, includeDownloadSelection: false)?.availability
        }
    }

    func textCopySelection(at url: URL, parent: DirectoryAnchor, file: EntrySnapshot) -> LocalTextPreviewCopySource {
        .init(url: url, parent: parent.identity, file: file, chosenRoot: (rootURL, rootIdentity))
    }

    func mediaCopySelection(_ entry: FileEntry, check: () throws -> Void) throws -> SyncedMediaCopySource {
        guard SyncedMediaCopySource.supports(entry) else { throw LocalStorageError.unavailable }
        return try withCurrentFile(entry, check: check) { parent, observed in
            try SyncedMediaCopySource(entry, parent: parent, root: (rootURL, rootIdentity), file: observed, inICloudDrive: isICloudDriveRoot)
        }
    }

    func withCurrentFile<Result>(_ entry: FileEntry, check: () throws -> Void,
                                 perform: (DirectoryAnchor, stat) throws -> Result) throws -> Result {
        try check()
        let file = entry.url
        guard InlineFilePreview.isLocalURL(file), entry.kind == .file, entry.listedIdentity != nil,
              file.deletingLastPathComponent().path.utf8.elementsEqual(url.path.utf8),
              !AutomaticMetadataPolicy.excludes(file) else { throw LocalStorageError.unavailable }
        let (root, parent) = try openCurrentDirectory()
        var before = stat()
        let name = file.lastPathComponent
        guard fstatat(parent.fd, name, &before, AT_SYMLINK_NOFOLLOW) == 0,
              before.st_dev == parent.device, before.st_flags & UInt32(SF_FIRMLINK) == 0,
              entry.matchesListedFile(before) else { throw LocalStorageError.unavailable }
        let result = try perform(parent, before)
        try check()
        try Self.validateChild(named: name, in: parent, matching: before)
        if root !== parent { try root.validate() }
        return result
    }

    static func validateChild(named name: String, in parent: DirectoryAnchor, matching before: stat) throws {
        try parent.validate()
        var after = stat()
        guard fstatat(parent.fd, name, &after, AT_SYMLINK_NOFOLLOW) == 0,
              EntrySnapshot(before) == EntrySnapshot(after), before.st_flags == after.st_flags else {
            throw LocalStorageError.unavailable
        }
    }
}

/// A manual Properties snapshot. It contains no account, share-party or error details.
public struct LocalCloudAvailability: Equatable, Sendable {
    public enum Download: Equatable, Sendable {
        case onlineOnly, localData, current, olderCopy, requested, downloading, failed, unknown
    }
    public enum Upload: Equatable, Sendable { case waiting, uploading, uploaded, failed }
    public enum SyncSupport: Equatable, Sendable { case unavailable, pause, pauseAndFailOnConflict }

    public struct Sharing: Equatable, Sendable {
        public enum Role: Equatable, Sendable { case owner, participant }
        public enum Access: Equatable, Sendable { case readOnly, readWrite }
        public let role: Role?
        public let access: Access?

        init?(isShared: Bool?, role reportedRole: URLUbiquitousSharedItemRole?,
              access reportedAccess: URLUbiquitousSharedItemPermissions?) {
            guard isShared == true else { return nil }
            role = switch reportedRole {
            case .owner: .owner
            case .participant: .participant
            default: nil
            }
            access = switch reportedAccess {
            case .readOnly: .readOnly
            case .readWrite: .readWrite
            default: nil
            }
        }

        static func read(at url: URL) throws -> Self? {
            var fresh = url
            fresh.removeAllCachedResourceValues()
            let values = try fresh.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsExcludedFromSyncKey,
                .ubiquitousItemIsSharedKey, .ubiquitousSharedItemCurrentUserRoleKey, .ubiquitousSharedItemCurrentUserPermissionsKey])
            guard values.isUbiquitousItem == true, values.ubiquitousItemIsExcludedFromSync != true else { return nil }
            return .init(isShared: values.ubiquitousItemIsShared, role: values.ubiquitousSharedItemCurrentUserRole,
                         access: values.ubiquitousSharedItemCurrentUserPermissions)
        }
    }

    public let isICloud: Bool
    public let download: Download
    public let upload: Upload?
    public let hasConflicts: Bool
    public let isSyncPaused: Bool?
    public let syncSupport: SyncSupport?
    public let isExcludedFromSync: Bool
    public let sharing: Sharing?

    #if DEBUG
    @_spi(ApplicationOwnership)
    public static func simulatedICloudDownload(_ download: Download) -> Self {
        .init(isICloud: true, download: download, upload: nil, hasConflicts: false,
              isSyncPaused: nil, syncSupport: nil, isExcludedFromSync: false, sharing: nil)
    }
    #endif

    @_spi(ApplicationOwnership)
    public struct Inspection: Sendable {
        public let availability: LocalCloudAvailability
        public let downloadSelection: InlineOnlineFile?
        public let versionSelection: ICloudVersionSelection?
        public let downloadRemoval: ICloudDownloadRemoval?
    }

    /// Call on the existing Properties worker. Never admit a body read.
    public static func observe(at url: URL, matching observed: stat) -> Self? {
        try? inspect(at: url, matching: observed, readItem: NativeItem.read)?.availability
    }

    @_spi(ApplicationOwnership)
    public static func inspect(at url: URL, matching observed: stat, includeSyncStatus: Bool = false,
                               includeDownloadRemoval: Bool = false) -> Inspection? {
        try? inspectNative(at: url, matching: observed, includeSyncStatus: includeSyncStatus, includeDownloadSelection: true,
            includeDownloadRemoval: includeDownloadRemoval)
    }

    static func observePublishedCopy(_ publication: ICloudTextCopyPublication, check: () throws -> Void,
                                     read: (URL, stat, DirectoryAnchor) throws -> Self? = { url, facts, parent in
                                         try inspectNative(at: url, matching: facts, in: parent, includeSyncStatus: true,
                                                           includeDownloadSelection: false)?.availability
                                     }) throws -> Self? {
        try withoutMaterialization {
            try check()
            let url = publication.destination
            let parent = try DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            let name = url.lastPathComponent
            let descriptorFlags = UInt32(SF_FIRMLINK)
            var before = stat()
            try parent.validate()
            guard fstatat(parent.fd, name, &before, AT_SYMLINK_NOFOLLOW) == 0,
                  before.st_flags & descriptorFlags == 0, publication.matches(parent: parent.identity, file: before) else {
                throw LocalStorageError.unavailable
            }
            let status = try read(url, before, parent)
            try check()
            var after = stat()
            try parent.validate()
            guard fstatat(parent.fd, name, &after, AT_SYMLINK_NOFOLLOW) == 0,
                  EntrySnapshot(after) == EntrySnapshot(before), after.st_flags == before.st_flags else {
                throw LocalStorageError.unavailable
            }
            return status
        }
    }

    static func inspectNative(at url: URL, matching observed: stat, in folder: DirectoryAnchor? = nil, includeSyncStatus: Bool,
                              includeDownloadSelection: Bool, includeDownloadRemoval: Bool = false) throws -> Inspection? {
        var sharingReader: ((URL) throws -> Sharing?)?
        if includeSyncStatus && includeDownloadSelection {
            sharingReader = { item in try Sharing.read(at: item) }
        }
        return try inspect(at: url, matching: observed, readItem: NativeItem.read, in: folder, includeDownloadSelection: includeDownloadSelection,
                    includeVersionSelection: includeSyncStatus && includeDownloadSelection,
                    includeDownloadRemoval: includeDownloadRemoval,
                    readSharing: sharingReader,
                    readSyncState: { url in
            guard includeSyncStatus || includeDownloadSelection else { return nil }
            return try ICloudSyncState.read(at: url, includingSupport: includeSyncStatus)
        })
    }

    internal static func observe(at url: URL, matching observed: stat,
                                 readICloud: (URL) throws -> ICloudItem?) throws -> Self? {
        try inspect(at: url, matching: observed, readItem: { try readICloud($0).map(NativeItem.iCloud) })?.availability
    }

    internal static func inspect(at url: URL, matching observed: stat,
                                 readItem: (URL) throws -> NativeItem?,
                                 in folder: DirectoryAnchor? = nil,
                                 includeDownloadSelection: Bool = true,
                                 includeVersionSelection: Bool = false,
                                 includeDownloadRemoval: Bool = false,
                                 readSharing: ((URL) throws -> Sharing?)? = nil,
                                 readSyncState: ((URL) throws -> ICloudSyncState?)? = nil) throws -> Inspection? {
        let kind = observed.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR, url.isFileURL, url.path != "/",
              url.query == nil, url.fragment == nil, !url.path.utf8.contains(0),
              !AutomaticMetadataPolicy.excludes(url), observed.st_flags & UInt32(SF_FIRMLINK) == 0 else { return nil }
        return try withoutMaterialization { () -> Inspection? in
            let parent = try folder ?? DirectoryAnchor(url.deletingLastPathComponent(), resolve: false)
            guard parent.isOnLocalVolume, observed.st_dev == parent.device else { return nil }
            let name = url.lastPathComponent
            let expected = EntrySnapshot(observed)
            func matchesSelection() throws -> Bool {
                try parent.validate()
                var value = stat()
                return fstatat(parent.fd, name, &value, AT_SYMLINK_NOFOLLOW) == 0
                    && EntrySnapshot(value) == expected && value.st_flags == observed.st_flags
            }
            guard try matchesSelection() else { return nil }
            let fresh = parent.url.appendingPathComponent(name, isDirectory: kind == S_IFDIR)
            let native = try? readItem(fresh)
            let sharing: Sharing? = if case .iCloud = native { try? readSharing?(fresh) } else { nil }
            let syncState: ICloudSyncState? = if case .iCloud = native, kind == S_IFREG { try? readSyncState?(fresh) }
                else { nil }
            let canRemoveDownload: Bool = if includeDownloadRemoval, kind == S_IFREG, case .iCloud(let item) = native,
                ICloudDownloadRemoval.isEligible(item, isSyncPaused: syncState?.isPaused) {
                (try? fresh.resourceValues(forKeys: [.isAliasFileKey]))?.isAliasFile == false
            } else { false }
            guard try matchesSelection() else { return nil }
            let onlineOnly = observed.st_flags & UInt32(SF_DATALESS) != 0
            if case .iCloud(let iCloud) = native {
                let selection = includeDownloadSelection
                    ? InlineOnlineFile.iCloudRequest(at: fresh, in: parent, observing: observed, item: iCloud,
                                                   isSyncPaused: syncState?.isPaused) : nil
                let availability = iCloud.summary(onlineOnly: onlineOnly, syncState: syncState, sharing: sharing)
                let includesEarlierVersions = !onlineOnly && iCloud.status == .current
                let versions = includeVersionSelection && kind == S_IFREG && iCloud.hasConflicts != nil
                    && (includesEarlierVersions || iCloud.hasConflicts == true)
                    ? ICloudVersionSelection(url: fresh, parent: parent, observing: observed, includesEarlierVersions: includesEarlierVersions) : nil
                let removal = canRemoveDownload
                    ? ICloudDownloadRemoval(at: fresh, in: parent, observing: observed, item: iCloud, isSyncPaused: syncState?.isPaused) : nil
                return .init(availability: availability, downloadSelection: selection, versionSelection: versions, downloadRemoval: removal)
            }
            let excluded = native?.isExcludedFromSync == true
            guard excluded || onlineOnly || KnownCloudLocation.contains(fresh) else { return nil }
            let download: Download = if onlineOnly { excluded ? .unknown : .onlineOnly } else { .localData }
            let status = Self(isICloud: false, download: download, upload: nil,
                              hasConflicts: false, isSyncPaused: nil, syncSupport: nil, isExcludedFromSync: excluded, sharing: nil)
            return .init(availability: status, downloadSelection: nil, versionSelection: nil, downloadRemoval: nil)
        }
    }

    internal struct ICloudSyncState {
        let isPaused: Bool?
        let support: SyncSupport?

        init(isPaused: Bool?, support: SyncSupport? = nil) {
            self.isPaused = isPaused
            self.support = support
        }

        static func read(at url: URL, includingSupport: Bool = false) throws -> Self? {
            guard #available(macOS 26, *) else { return nil }
            var keys: Set<URLResourceKey> = [.ubiquitousItemIsSyncPausedKey]
            if includingSupport { keys.insert(.ubiquitousItemSupportedSyncControlsKey) }
            let values = try url.resourceValues(forKeys: keys)
            let support = Self.support(from: values.allValues[.ubiquitousItemSupportedSyncControlsKey] as? NSNumber)
            return .init(isPaused: values.ubiquitousItemIsSyncPaused, support: support)
        }

        @available(macOS 26, *)
        static func support(from value: NSNumber?) -> SyncSupport? {
            guard let value, CFGetTypeID(value) != CFBooleanGetTypeID(), let raw = UInt(value.stringValue) else { return nil }
            let supported = NSFileManagerSupportedSyncControls(rawValue: raw)
            guard supported.contains(.pauseSync) else { return .unavailable }
            return supported.contains(.failUploadOnConflict) ? .pauseAndFailOnConflict : .pause
        }
    }

    internal enum NativeItem {
        case iCloud(ICloudItem)
        case excluded

        var isExcludedFromSync: Bool {
            if case .excluded = self { return true }
            return false
        }

        static func read(at url: URL) throws -> Self? {
            let values = try url.resourceValues(forKeys: ICloudItem.downloadKeys.union([
                .ubiquitousItemIsUploadedKey, .ubiquitousItemIsUploadingKey, .ubiquitousItemUploadingErrorKey
            ]))
            return read(from: values)
        }

        static func read(from values: URLResourceValues) -> Self? {
            if values.ubiquitousItemIsExcludedFromSync == true { return .excluded }
            return ICloudItem.read(from: values).map(Self.iCloud)
        }
    }

    internal struct ICloudItem {
        static let downloadKeys: Set<URLResourceKey> = [
            .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemDownloadRequestedKey,
            .ubiquitousItemIsDownloadingKey, .ubiquitousItemDownloadingErrorKey, .ubiquitousItemHasUnresolvedConflictsKey,
            .ubiquitousItemIsExcludedFromSyncKey
        ]

        var status: URLUbiquitousItemDownloadingStatus?
        var downloadRequested: Bool?
        var isDownloading: Bool?
        var downloadFailed = false
        var isUploaded: Bool?
        var isUploading: Bool?
        var uploadFailed = false
        var hasConflicts: Bool?
        var isExcludedFromSync: Bool?

        func summary(onlineOnly: Bool, syncState: ICloudSyncState? = nil, sharing: Sharing? = nil) -> LocalCloudAvailability {
            let download: Download
            if downloadFailed { download = .failed }
            else if isDownloading == true { download = .downloading }
            else if status == .current && !onlineOnly { download = .current }
            else if downloadRequested == true { download = .requested }
            else if onlineOnly || status == .notDownloaded { download = .onlineOnly }
            else if status == .downloaded { download = .olderCopy }
            else { download = .unknown }

            let upload: Upload?
            if uploadFailed { upload = .failed }
            else if isUploading == true { upload = .uploading }
            else if isUploaded == true { upload = .uploaded }
            else if isUploaded == false && isUploading == false { upload = .waiting }
            else { upload = nil }
            return .init(isICloud: true, download: download, upload: upload, hasConflicts: hasConflicts == true,
                         isSyncPaused: syncState?.isPaused, syncSupport: syncState?.support, isExcludedFromSync: false, sharing: sharing)
        }

        static func read(from values: URLResourceValues) -> Self? {
            guard values.isUbiquitousItem == true, values.ubiquitousItemIsExcludedFromSync != true else { return nil }
            return Self(status: values.ubiquitousItemDownloadingStatus, downloadRequested: values.ubiquitousItemDownloadRequested,
                        isDownloading: values.ubiquitousItemIsDownloading, downloadFailed: values.ubiquitousItemDownloadingError != nil,
                        isUploaded: values.ubiquitousItemIsUploaded, isUploading: values.ubiquitousItemIsUploading,
                        uploadFailed: values.ubiquitousItemUploadingError != nil, hasConflicts: values.ubiquitousItemHasUnresolvedConflicts,
                        isExcludedFromSync: values.ubiquitousItemIsExcludedFromSync)
        }
    }
}
