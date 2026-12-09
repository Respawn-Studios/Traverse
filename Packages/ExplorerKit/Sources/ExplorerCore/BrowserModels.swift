import Darwin
import Foundation

/// An in-memory folder route minted by an authenticated Google Drive session.
/// The identifiers select that session's checked route, independently of its name.
public struct GoogleDriveFolderLocation: Hashable, Sendable, Identifiable, CustomStringConvertible {
    public let browserID: UUID
    public let id: UUID
    public let name: String

    package init(browserID: UUID, id: UUID, name: String) {
        self.browserID = browserID
        self.id = id
        self.name = Self.visibleName(name)
    }

    public static func visibleName(_ name: String) -> String {
        String(String.UnicodeScalarView(name.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? "\u{fffd}" : $0
        }))
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.browserID == rhs.browserID && lhs.id == rhs.id
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(browserID)
        hasher.combine(id)
    }

    public var description: String { "<Google Drive folder>" }
}

public enum WebDAVProvider: String, Hashable, Sendable {
    case nextcloud
    case ownCloudServer
    case ownCloudInfiniteScale
    case openCloud
    case pydioCells
    case standard
    case koofr
    case hetznerStorageBox
    case pCloud
    case kDrive
    case synology
    case fastmail

    public var name: String {
        switch self {
        case .nextcloud: "Nextcloud"
        case .ownCloudServer: "ownCloud Server"
        case .ownCloudInfiniteScale: "ownCloud Infinite Scale"
        case .openCloud: "OpenCloud"
        case .pydioCells: "Pydio Cells"
        case .standard: "WebDAV Server"
        case .koofr: "Koofr"
        case .hetznerStorageBox: "Hetzner Storage Box"
        case .pCloud: "pCloud"
        case .kDrive: "Infomaniak kDrive"
        case .synology: "Synology NAS"
        case .fastmail: "Fastmail Files"
        }
    }

    public var usesPersonalSpace: Bool { self == .ownCloudInfiniteScale || self == .openCloud }
    public var usesClassicFileAPIs: Bool { self == .nextcloud || self == .ownCloudServer }
    public var supportsCheckedFolderDownload: Bool { usesClassicFileAPIs || usesPersonalSpace || usesStandardDAV }
    public var usesNamedWebDAV: Bool { [.koofr, .hetznerStorageBox, .pCloud, .kDrive, .fastmail].contains(self) }
    public var usesStandardDAV: Bool { self == .standard || self == .pydioCells || self == .synology || usesNamedWebDAV }
    public var supportsSavedConnection: Bool { self != .pydioCells && !usesNamedWebDAV }
}

/// An in-memory folder on one authenticated WebDAV connection.
public struct WebDAVFolderLocation: Hashable, Sendable, CustomStringConvertible, CustomReflectable {
    package struct SearchScope: Hashable, Sendable {
        package enum Filter: Hashable, Sendable {
            case name(String)
            case spaceName(String)
            case systemTag(id: String, name: String)
            case recentFiles
        }
        package let filter: Filter
        package let folderID: String
        package let instanceID: String

        package init(filter: Filter, folderID: String, instanceID: String) {
            self.filter = filter
            self.folderID = folderID
            self.instanceID = instanceID
        }
    }

    package enum Section: Hashable, Sendable { case files, favorites, trash, search(SearchScope) }

    public let connectionID: UUID
    public let provider: WebDAVProvider
    public let name: String
    package let path: [String]
    package let section: Section

    package init(connectionID: UUID, provider: WebDAVProvider, path: [String], name: String, section: Section = .files) {
        self.connectionID = connectionID
        self.provider = provider
        self.path = path
        self.name = name
        self.section = section
    }

    public var isFiles: Bool { section == .files }
    public var isFavorites: Bool { section == .favorites }
    public var isTrash: Bool { section == .trash }
    public var isSearch: Bool { if case .search = section { true } else { false } }
    public var isTagSearch: Bool {
        if case .search(let scope) = section, case .systemTag = scope.filter { true } else { false }
    }
    public var isSpaceNameSearch: Bool {
        if case .search(let scope) = section, case .spaceName = scope.filter { true } else { false }
    }
    public var isOwnCloudNameSearch: Bool {
        if provider == .ownCloudServer, case .search(let scope) = section, case .name = scope.filter { true } else { false }
    }
    public var isRecentFiles: Bool {
        if case .search(let scope) = section, case .recentFiles = scope.filter { true } else { false }
    }
    public var isMetadataSearch: Bool { isTagSearch || isSpaceNameSearch || isOwnCloudNameSearch || isRecentFiles }
    public var isRoot: Bool { path.isEmpty && isFiles }
    public var description: String { "<WebDAV folder>" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public static func == (left: Self, right: Self) -> Bool {
        left.connectionID == right.connectionID && left.provider == right.provider && left.path == right.path
            && left.section == right.section
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(connectionID)
        hasher.combine(provider)
        hasher.combine(path)
        hasher.combine(section)
    }
}

/// One checked Dropbox folder route in an active account session. This is
/// browser navigation state and is never written to local workspace history.
public struct DropboxFolderLocation: Hashable, Sendable, CustomStringConvertible, CustomReflectable {
    package struct Segment: Hashable, Sendable {
        package let fileID: String
        package let displayName: String
        package let wirePath: String
        package init(id: String, name: String, path: String) {
            fileID = id
            displayName = name
            wirePath = path
        }
    }

    public let connectionID: UUID
    package let segments: [Segment]
    public let nameSearch: String?

    package init(connectionID: UUID, segments: [Segment], nameSearch: String? = nil) {
        self.connectionID = connectionID
        self.segments = segments
        self.nameSearch = nameSearch
    }

    public var isRoot: Bool { segments.isEmpty && nameSearch == nil }
    public var name: String { nameSearch == nil ? (segments.last?.displayName ?? "Dropbox") : "Name Search" }
    public var description: String { "<Dropbox folder>" }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

public enum BrowserLocation: Hashable, Sendable {
    case computer
    case directory(URL)
    case smb(SMBBrowserLocation)
    case sftp(SFTPBrowserLocation)
    case googleDrive(GoogleDriveFolderLocation)
    case webDAV(WebDAVFolderLocation)
    case dropbox(DropboxFolderLocation)
    case oneDrive(OneDriveFolderLocation)
    case seafile(SeafileLocation)
    case s3Bucket(S3BucketLocation)
    case kDriveAPI(KDriveFolderLocation)
    case pCloudAPI(PCloudFolderLocation)
    case koofrAPI(KoofrFolderLocation)
    case archive(ArchiveLocation)
    public var isRemote: Bool {
        switch self {
        case .smb, .sftp, .googleDrive, .webDAV, .dropbox, .oneDrive, .seafile, .s3Bucket, .kDriveAPI, .pCloudAPI, .koofrAPI: true
        default: false
        }
    }
    public var isArchive: Bool { if case .archive = self { true } else { false } }

    private static func directoryIdentity(_ url: URL) -> String {
        let standardized = url.standardizedFileURL
        let normalized = standardized.absoluteString
        // Foundation distinguishes a directory hint's trailing slash even when
        // both URLs name the same location. Keep exact case and symlink paths.
        return normalized.hasSuffix("/") && standardized.path != "/" ? String(normalized.dropLast()) : normalized
    }

    public static func == (left: BrowserLocation, right: BrowserLocation) -> Bool {
        switch (left, right) {
        case (.computer, .computer): true
        case (.directory(let lhs), .directory(let rhs)): directoryIdentity(lhs) == directoryIdentity(rhs)
        case (.smb(let lhs), .smb(let rhs)): lhs == rhs
        case (.sftp(let lhs), .sftp(let rhs)): lhs == rhs
        case (.googleDrive(let lhs), .googleDrive(let rhs)): lhs == rhs
        case (.webDAV(let lhs), .webDAV(let rhs)): lhs == rhs
        case (.dropbox(let lhs), .dropbox(let rhs)): lhs == rhs
        case (.oneDrive(let lhs), .oneDrive(let rhs)): lhs == rhs
        case (.seafile(let lhs), .seafile(let rhs)): lhs == rhs
        case (.s3Bucket(let lhs), .s3Bucket(let rhs)): lhs == rhs
        case (.kDriveAPI(let lhs), .kDriveAPI(let rhs)): lhs == rhs
        case (.pCloudAPI(let lhs), .pCloudAPI(let rhs)): lhs == rhs
        case (.koofrAPI(let lhs), .koofrAPI(let rhs)): lhs == rhs
        case (.archive(let lhs), .archive(let rhs)): lhs == rhs
        default: false
        }
    }

    public func hash(into hasher: inout Hasher) {
        switch self {
        case .computer: hasher.combine(0)
        case .directory(let url): hasher.combine(1); hasher.combine(Self.directoryIdentity(url))
        case .smb(let value): hasher.combine(2); hasher.combine(value)
        case .sftp(let value): hasher.combine(3); hasher.combine(value)
        case .archive(let value): hasher.combine(4); hasher.combine(value)
        case .googleDrive(let value): hasher.combine(5); hasher.combine(value)
        case .webDAV(let value): hasher.combine(6); hasher.combine(value)
        case .dropbox(let value): hasher.combine(7); hasher.combine(value)
        case .oneDrive(let value): hasher.combine(8); hasher.combine(value)
        case .seafile(let value): hasher.combine(9); hasher.combine(value)
        case .s3Bucket(let value): hasher.combine(10); hasher.combine(value)
        case .kDriveAPI(let value): hasher.combine(11); hasher.combine(value)
        case .pCloudAPI(let value): hasher.combine(12); hasher.combine(value)
        case .koofrAPI(let value): hasher.combine(13); hasher.combine(value)
        }
    }

    public var displayName: String {
        switch self {
        case .computer: "This Mac"
        case .directory(let url): url.path == "/" ? "/" : url.lastPathComponent
        case .smb(let value): value.displayHint
        case .sftp(let value): value.displayHint
        case .googleDrive(let value): value.name
        case .webDAV(let value): value.name
        case .dropbox(let value): value.name
        case .oneDrive(let value): value.name
        case .seafile(let value): value.name
        case .s3Bucket(let value): value.name
        case .kDriveAPI(let value): value.name
        case .pCloudAPI(let value): value.name
        case .koofrAPI(let value): value.name
        case .archive(let value): value.displayName
        }
    }

    public var directoryURL: URL? {
        guard case .directory(let url) = self else { return nil }
        return url
    }

    public var parent: BrowserLocation? {
        switch self {
        case .computer, .smb, .sftp, .googleDrive, .webDAV, .dropbox, .oneDrive, .seafile, .s3Bucket, .kDriveAPI, .pCloudAPI, .koofrAPI:
            return nil
        case .archive(let value):
            return value.parent.map(BrowserLocation.archive) ?? .directory(value.source.deletingLastPathComponent())
        case .directory(let url):
            // Navigation is lexical: never resolve symlinks or make filesystem reads here.
            let normalized = url.standardizedFileURL
            if normalized.path == "/" { return .computer }
            // Public mounted-volume layout on macOS. Other mount points remain navigable to '/'.
            if normalized.deletingLastPathComponent().path == "/Volumes" { return .computer }
            return .directory(normalized.deletingLastPathComponent())
        }
    }
}

public enum FileKind: String, Sendable {
    case directory, package, symbolicLink, file, other
}

/// An ephemeral no-follow observation from a native listing. A reader must
/// still validate the parent and open its own descriptor before using the item.
package struct ListedEntryIdentity: Hashable, Sendable {
    private let device: dev_t
    private let inode: ino_t
    private let birthSeconds: Int
    private let birthNanoseconds: Int

    package init(_ status: stat) {
        self.init(device: status.st_dev, inode: status.st_ino, birthSeconds: status.st_birthtimespec.tv_sec,
                  birthNanoseconds: status.st_birthtimespec.tv_nsec)
    }

    package init(device: dev_t, inode: ino_t, birthSeconds: Int, birthNanoseconds: Int) {
        self.device = device
        self.inode = inode
        self.birthSeconds = birthSeconds
        self.birthNanoseconds = birthNanoseconds
    }

    package func matches(device: dev_t, inode: ino_t, birthSeconds: Int, birthNanoseconds: Int) -> Bool {
        self.device == device && self.inode == inode && self.birthSeconds == birthSeconds
            && self.birthNanoseconds == birthNanoseconds
    }
}

public struct FileEntry: Identifiable, Hashable, Sendable {
    public var id: URL { url }
    public let url: URL
    public let name: String
    public let kind: FileKind
    public let byteCount: Int64?
    public let modifiedAt: Date?
    public let createdAt: Date?
    public let accessedAt: Date?
    public let isDataless: Bool
    public let finderTags: [String]
    public var finderTagItems: [FinderTagItem]
    package var listedIdentity: ListedEntryIdentity?
    package var listedSearchParent: ListedEntryIdentity?

    /// Lexical filename suffix for display/sorting. Directory names have no file extension.
    public var filenameExtension: String? {
        guard kind != .directory else { return nil }
        let suffix = (name as NSString).pathExtension
        return suffix.isEmpty ? nil : suffix
    }

    public init(url: URL, name: String, kind: FileKind, byteCount: Int64? = nil, modifiedAt: Date? = nil,
                createdAt: Date? = nil, accessedAt: Date? = nil, isDataless: Bool = false, finderTags: [String] = [],
                finderTagItems: [FinderTagItem]? = nil) {
        self.url = url
        self.name = name
        self.kind = kind
        self.byteCount = byteCount
        self.modifiedAt = modifiedAt
        self.createdAt = createdAt
        self.accessedAt = accessedAt
        self.isDataless = isDataless
        if let finderTagItems {
            self.finderTagItems = finderTagItems
            self.finderTags = finderTags.isEmpty ? finderTagItems.map(\.name) : finderTags
        } else {
            self.finderTags = finderTags
            self.finderTagItems = finderTags.map { FinderTagItem(name: $0) }
        }
    }

    @_spi(ApplicationOwnership)
    public var hasListedFileIdentity: Bool { kind == .file && listedIdentity != nil }

    @_spi(ApplicationOwnership)
    public var hasListedDirectoryIdentity: Bool { kind == .directory && listedIdentity != nil }

    /// Match two observed regular-file rows across a name change.
    @_spi(ApplicationOwnership)
    public func identifiesSameListedFile(as other: Self) -> Bool {
        kind == .file && identifiesSameListedItem(as: other)
    }

    /// Match native observations across an acknowledged name change.
    @_spi(ApplicationOwnership)
    public func identifiesSameListedItem(as other: Self) -> Bool {
        guard kind == other.kind, kind == .file || kind == .directory, let listedIdentity else { return false }
        return listedIdentity == other.listedIdentity
    }

    /// Attach the observation supplied by the row's native metadata reader.
    @_spi(ApplicationOwnership)
    public mutating func recordListedFileIdentity(_ status: stat) {
        guard kind == .file else { return }
        recordListedIdentity(status)
    }

    package mutating func recordListedIdentity(_ status: stat) {
        switch (kind, status.st_mode & S_IFMT) {
        case (.file, S_IFREG), (.directory, S_IFDIR): listedIdentity = ListedEntryIdentity(status)
        default: break
        }
    }

    package func matchesListedDirectory(_ status: stat) -> Bool {
        kind == .directory && status.st_mode & S_IFMT == S_IFDIR && listedIdentity == ListedEntryIdentity(status)
    }

    @_spi(ApplicationOwnership)
    public func matchesObservedFile(_ status: stat) -> Bool {
        hasListedFileIdentity && matchesListedFile(status)
    }

    /// Compare only the facts recorded by this listing. This does not replace
    /// the native checks before opening data or submitting an action.
    package func matchesListedFile(_ status: stat) -> Bool {
        guard kind == .file, status.st_mode & S_IFMT == S_IFREG,
              listedIdentity.map({ $0 == ListedEntryIdentity(status) }) ?? true,
              byteCount.map({ $0 == status.st_size }) ?? true else { return false }
        guard let modifiedAt else { return true }
        let modified = Date(timeIntervalSince1970: Double(status.st_mtimespec.tv_sec)
            + Double(status.st_mtimespec.tv_nsec) / 1_000_000_000)
        return modifiedAt == modified
    }
}

public enum SortField: String, CaseIterable, Codable, Sendable {
    case name, modified, kind, size, created, accessed, `extension`
}

public struct DirectorySort: Equatable, Codable, Sendable {
    public var field: SortField
    public var ascending: Bool
    public var foldersFirst: Bool

    public init(field: SortField = .name, ascending: Bool = true, foldersFirst: Bool = true) {
        self.field = field
        self.ascending = ascending
        self.foldersFirst = foldersFirst
    }
}

/// Filters names only, never file bodies. Missing metadata sorts last in either direction.
public func orderedEntries(_ entries: [FileEntry], sort: DirectorySort, filter: String = "") -> [FileEntry] {
    orderedEntries(entries, sort: sort, filter: filter, checkCancellation: {})
}

/// Checks cooperatively between bounded groups of filter items and comparisons.
public func orderedEntries(_ entries: [FileEntry], sort: DirectorySort, filter: String = "",
                           onlyDataless: Bool = false,
                           checkCancellation: () throws -> Void) rethrows -> [FileEntry] {
    try orderedEntries(entries, sort: sort, filter: filter, availability: onlyDataless ? .onlineOnly : .all,
                       checkCancellation: checkCancellation)
}

public func orderedEntries(_ entries: [FileEntry], sort: DirectorySort, filter: String = "",
                           availability: BrowserTab.AvailabilityFilter,
                           checkCancellation: () throws -> Void) rethrows -> [FileEntry] {
    try checkCancellation()
    let locale = Locale(identifier: "en_US_POSIX")
    func nameOrder(_ lhs: FileEntry, _ rhs: FileEntry) -> ComparisonResult {
        let natural = lhs.name.compare(rhs.name, options: [.numeric, .caseInsensitive], locale: locale)
        if natural != .orderedSame { return natural }
        if !lhs.name.utf8.elementsEqual(rhs.name.utf8) {
            return lhs.name.utf8.lexicographicallyPrecedes(rhs.name.utf8) ? .orderedAscending : .orderedDescending
        }
        let left = lhs.url.absoluteString.utf8
        let right = rhs.url.absoluteString.utf8
        if left.elementsEqual(right) { return .orderedSame }
        return left.lexicographicallyPrecedes(right) ? .orderedAscending : .orderedDescending
    }
    func compare<T: Comparable>(_ left: T, _ right: T) -> ComparisonResult {
        left == right ? .orderedSame : (left < right ? .orderedAscending : .orderedDescending)
    }
    var filterItems = 0
    let filtered = try entries.filter { entry in
        filterItems += 1
        if filterItems == 256 { try checkCancellation(); filterItems = 0 }
        if availability == .onlineOnly && !entry.isDataless { return false }
        if availability == .hideOnlineFiles && entry.kind == .file && entry.isDataless { return false }
        return filter.isEmpty || entry.name.range(of: filter, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil
    }
    try checkCancellation()
    var comparisons = 0
    let ordered = try filtered.sorted { left, right in
        comparisons += 1
        if comparisons == 256 { try checkCancellation(); comparisons = 0 }
        if sort.foldersFirst, (left.kind == .directory) != (right.kind == .directory) {
            return left.kind == .directory
        }
        var result: ComparisonResult
        switch sort.field {
        case .name: result = nameOrder(left, right)
        case .kind:
            result = compare(left.kind.rawValue, right.kind.rawValue)
            if result == .orderedSame && left.kind == .file {
                // Match the details table's extension-based kind without reading file bodies.
                let leftExtension = (left.name as NSString).pathExtension.lowercased(with: locale)
                let rightExtension = (right.name as NSString).pathExtension.lowercased(with: locale)
                result = compare(leftExtension, rightExtension)
            }
        case .size:
            if (left.byteCount == nil) != (right.byteCount == nil) { return left.byteCount != nil }
            result = compare(left.byteCount ?? 0, right.byteCount ?? 0)
        case .modified, .created, .accessed:
            let leftDate = sort.field == .created ? left.createdAt : sort.field == .accessed ? left.accessedAt : left.modifiedAt
            let rightDate = sort.field == .created ? right.createdAt : sort.field == .accessed ? right.accessedAt : right.modifiedAt
            if (leftDate == nil) != (rightDate == nil) { return leftDate != nil }
            result = compare(leftDate ?? .distantPast, rightDate ?? .distantPast)
        case .extension:
            let leftExtension = left.filenameExtension
            let rightExtension = right.filenameExtension
            if (leftExtension == nil) != (rightExtension == nil) { return leftExtension != nil }
            // Normalize once per operand, then use a lexical total order as Kind sorting does.
            // Mixed-case locale collation must not make the comparator depend on input order.
            result = compare(leftExtension?.lowercased(with: locale) ?? "",
                             rightExtension?.lowercased(with: locale) ?? "")
        }
        if result == .orderedSame { result = nameOrder(left, right) }
        return sort.ascending ? result == .orderedAscending : result == .orderedDescending
    }
    try checkCancellation()
    return ordered
}

public struct NavigationState: Equatable, Sendable {
    public var selection: Set<URL>
    public var scrollOffset: Double

    public init(selection: Set<URL> = [], scrollOffset: Double = 0) {
        self.selection = selection
        self.scrollOffset = scrollOffset
    }
}

@_spi(ApplicationOwnership)
public enum ConnectionNickname {
    public static func normalized(_ input: String?) -> String? {
        guard let input else { return nil }
        let visibleScalars = input.unicodeScalars.prefix(96).filter { !CharacterSet.controlCharacters.contains($0) }
        let name = String(String.UnicodeScalarView(visibleScalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}

public struct BrowserTab: Identifiable, Sendable {
    public enum AvailabilityFilter: Int, Sendable { case all, onlineOnly, hideOnlineFiles }
    @_spi(ApplicationOwnership)
    public enum SyncedDriveState: Equatable, Sendable {
        case browsing(WorkspaceSyncedDriveReference?, provider: MacSyncedCloudDrive)
        case restoring(WorkspaceSyncedDriveReference)
    }

    private struct Visit: Sendable {
        let id = UUID()
        var location: BrowserLocation
        var state = NavigationState()
        var sort = DirectorySort()
        var filter = ""
        var availabilityFilter: AvailabilityFilter = .all
        var presentationMode: DirectoryViewMode?
        var folderViewResolved = false
        var connectionBookmark: WorkspaceConnectionBookmark?
        var archiveState: ArchiveBrowseState?
        var cloudFolderNickname: String?
        var syncedDriveState: SyncedDriveState?
    }

    public let id: UUID
    private var visits: [Visit]
    private var index = 0
    private var displayedConnectionName: (root: BrowserLocation, name: String)?

    public init(location: BrowserLocation = .computer) {
        id = UUID()
        visits = [Visit(location: location, archiveState: location.isArchive ? .init() : nil)]
    }

    public var location: BrowserLocation { visits[index].location }
    public var displayName: String {
        if case .restoring = syncedDriveState { return "Saved Drive" }
        return visits[index].cloudFolderNickname ?? connectionName(for: location) ?? location.displayName
    }

    @_spi(ApplicationOwnership)
    public var syncedDriveState: SyncedDriveState? {
        get { visits[index].syncedDriveState }
        set { visits[index].syncedDriveState = newValue }
    }

    @_spi(ApplicationOwnership)
    public mutating func replaceSavedDrivePlaceholder(at url: URL, matching reference: WorkspaceSyncedDriveReference,
                                                      provider: MacSyncedCloudDrive) -> Bool {
        guard location == .computer, syncedDriveState == .restoring(reference), url.isFileURL else { return false }
        visits[index].location = .directory(url)
        syncedDriveState = .browsing(reference, provider: provider)
        return true
    }

    @_spi(ApplicationOwnership)
    public mutating func showSavedDrivePlaceholder() {
        guard case .browsing(let reference, _) = syncedDriveState else { return }
        visits[index].location = .computer
        visits[index].cloudFolderNickname = nil
        visits[index].state = .init()
        visits[index].filter = ""
        syncedDriveState = reference.map { .restoring($0) }
    }

    @_spi(ApplicationOwnership)
    public mutating func nameCurrentChosenCloudFolder(_ name: String?) {
        guard case .directory = location else { return }
        visits[index].cloudFolderNickname = ConnectionNickname.normalized(name)
    }

    @_spi(ApplicationOwnership)
    public func connectionName(for root: BrowserLocation) -> String? {
        guard let displayedConnectionName, displayedConnectionName.root == root else { return nil }
        return displayedConnectionName.name
    }

    @_spi(ApplicationOwnership)
    public mutating func nameCurrentConnection(_ name: String) {
        guard let name = ConnectionNickname.normalized(name) else { return }
        setConnectionDisplayName(name, for: location)
    }

    @_spi(ApplicationOwnership)
    public mutating func setConnectionDisplayName(_ name: String?, for root: BrowserLocation) {
        switch root {
        case .googleDrive, .webDAV, .dropbox, .oneDrive, .seafile, .s3Bucket, .kDriveAPI, .pCloudAPI, .koofrAPI:
            if let name = ConnectionNickname.normalized(name) { displayedConnectionName = (root, name) }
            else if displayedConnectionName?.root == root { displayedConnectionName = nil }
        default: break
        }
    }
    @_spi(ApplicationOwnership)
    public var historyEntryID: UUID { visits[index].id }
    public var archiveState: ArchiveBrowseState? {
        get { visits[index].archiveState }
        set { visits[index].archiveState = location.isArchive ? newValue : nil }
    }
    /// Only the current visit's saved description. No session or body authority.
    public var connectionBookmark: WorkspaceConnectionBookmark? {
        get { visits[index].connectionBookmark }
        set { visits[index].connectionBookmark = newValue }
    }
    public mutating func replaceDisconnectedConnection(with location: BrowserLocation, bookmark: WorkspaceConnectionBookmark?) throws {
        guard let current = connectionBookmark, current.matches(self.location),
              current.matches(location), bookmark?.matches(location) != false else {
            throw WorkspaceConnectionBookmark.Failure.invalidReference
        }
        visits = [Visit(location: location, connectionBookmark: bookmark)]; index = 0
    }
    @_spi(ApplicationOwnership)
    public mutating func replaceDisconnectedDriveLocation(_ expected: GoogleDriveFolderLocation,
        with location: GoogleDriveFolderLocation) -> Bool {
        guard self.location == .googleDrive(expected), expected.browserID != location.browserID else { return false }
        visits = [Visit(location: .googleDrive(location))]
        index = 0
        return true
    }
    @_spi(ApplicationOwnership)
    public mutating func replaceDisconnectedWebDAVLocation(_ expected: WebDAVFolderLocation,
        with location: WebDAVFolderLocation) -> Bool {
        guard self.location == .webDAV(expected), expected.provider == location.provider, location.isRoot,
              expected.connectionID != location.connectionID else { return false }
        visits = [Visit(location: .webDAV(location))]
        index = 0
        return true
    }
    @_spi(ApplicationOwnership)
    public mutating func replaceDisconnectedOneDriveLocation(_ expected: OneDriveFolderLocation,
        with location: OneDriveFolderLocation) -> Bool {
        guard self.location == .oneDrive(expected), location.isRoot,
              expected.connectionID != location.connectionID else { return false }
        visits = [Visit(location: .oneDrive(location))]
        index = 0
        return true
    }
    @_spi(ApplicationOwnership)
    public mutating func replaceDisconnectedDropboxLocation(_ expected: DropboxFolderLocation,
        with location: DropboxFolderLocation) -> Bool {
        guard self.location == .dropbox(expected), location.isRoot,
              expected.connectionID != location.connectionID else { return false }
        visits = [Visit(location: .dropbox(location))]
        index = 0
        return true
    }

    @_spi(ApplicationOwnership)
    public mutating func replaceDisconnectedS3Location(_ expected: S3BucketLocation, with location: S3BucketLocation) -> Bool {
        guard self.location == .s3Bucket(expected), location.isRoot, expected.connectionID != location.connectionID else { return false }
        visits = [Visit(location: .s3Bucket(location))]
        index = 0
        return true
    }
    @_spi(ApplicationOwnership)
    public mutating func replaceDisconnectedSeafileLocation(_ expected: SeafileLocation, with location: SeafileLocation) -> Bool {
        guard self.location == .seafile(expected), location.isRoot,
              expected.connectionID != location.connectionID else { return false }
        visits = [Visit(location: .seafile(location))]
        index = 0
        return true
    }

    @_spi(ApplicationOwnership)
    public mutating func updateSeafileFolderVersion(_ expected: SeafileLocation, to observed: SeafileLocation) -> Bool {
        guard location == .seafile(expected), expected.matchesNamedFolder(observed) else { return false }
        visits[index].location = .seafile(observed)
        return true
    }
    public var state: NavigationState {
        get { visits[index].state }
        set { visits[index].state = newValue }
    }
    public var sort: DirectorySort {
        get { visits[index].sort }
        set { visits[index].sort = newValue }
    }
    public var filter: String {
        get { visits[index].filter }
        set { visits[index].filter = newValue }
    }
    public var onlyOnlineItems: Bool {
        get { availabilityFilter == .onlineOnly }
        set { availabilityFilter = newValue ? .onlineOnly : .all }
    }
    public var availabilityFilter: AvailabilityFilter {
        get { visits[index].availabilityFilter }
        set { visits[index].availabilityFilter = location.directoryURL != nil ? newValue : .all }
    }
    public var canGoBack: Bool { index > 0 }
    public var canGoForward: Bool { index < visits.count - 1 }
    public var presentationMode: DirectoryViewMode? { visits[index].presentationMode }
    public var folderViewResolved: Bool { visits[index].folderViewResolved }
    /// A fresh visit can use saved defaults once; returning to an existing visit
    /// keeps its choice. Saved paths remain outside this navigation value.
    public mutating func resolveFolderView(mode: DirectoryViewMode? = nil, sort: DirectorySort? = nil) {
        if let mode { visits[index].presentationMode = mode }
        if let sort { visits[index].sort = sort }
        visits[index].folderViewResolved = true
    }

    public mutating func navigate(to location: BrowserLocation) {
        guard location != self.location else { return }
        let inheritedSort = sort
        visits.removeSubrange((index + 1)..<visits.count)
        visits.append(Visit(location: location, sort: inheritedSort, archiveState: location.isArchive ? .init() : nil))
        index = visits.count - 1
    }

    public mutating func goBack() { if canGoBack { index -= 1 } }
    public mutating func goForward() { if canGoForward { index += 1 } }
    public mutating func goUp() { if let parent = location.parent { navigate(to: parent) } }
}
