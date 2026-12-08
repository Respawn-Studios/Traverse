import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
import FileOperations
import Foundation

/// Checked read sources accepted by OneDrive's new-file publication path.
@_spi(ApplicationOwnership)
public enum OneDriveConnectedCopy: Sendable {
    case dropbox(DropboxCopySource)
    case webDAV(WebDAVCopySource)
    case oneDrive(OneDrivePaneCopySource)
    case googleDrive(GoogleDriveOneDriveFileCopy)

    public var providerName: String {
        switch self {
        case .dropbox: "Dropbox"
        case .webDAV(let source): source.providerName
        case .oneDrive: "OneDrive"
        case .googleDrive: "Google Drive"
        }
    }

    func read(confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data {
        switch self {
        case .dropbox(let source):
            let bytes = try await source.read()
            guard bytes.count == source.byteCount else { throw DropboxFailure.changed }
            return bytes
        case .webDAV(let source):
            let bytes = try await source.read()
            guard bytes.count == source.byteCount else { throw WebDAVFailure.changed }
            return bytes
        case .oneDrive(let source):
            if source.earlier != nil {
                guard let bytes = try await source.session.checkEarlierPaneCopy(source, reading: true, confirming: current) else {
                    throw OneDriveFailure.changed
                }
                return bytes
            }
            return try await source.session.readCopySource(source.item, in: source.page,
                maximum: OneDriveUploadSelection.maximumBytes, requiringUnshared: true)
        case .googleDrive(let source):
            guard let body = try await source.check(true, current) else { throw GoogleDriveFailure.changed }
            return body
        }
    }

    func revalidate(confirming current: @escaping @MainActor @Sendable () -> Bool) async throws {
        switch self {
        case .dropbox(let source): try await source.revalidate()
        case .webDAV(let source): try await source.revalidate()
        case .oneDrive(let source):
            if source.earlier != nil {
                _ = try await source.session.checkEarlierPaneCopy(source, reading: false, confirming: current)
            } else {
                try await source.session.revalidateCopySource(source.item, in: source.page, requiringUnshared: true)
            }
        case .googleDrive(let source): _ = try await source.check(false, current)
        }
    }
}

@_spi(ApplicationOwnership)
public enum OneDriveSpecialFolder: String, CaseIterable, Sendable {
    case documents, photos, cameraRoll = "cameraroll", music

    public var title: String {
        switch self {
        case .documents: "Documents"
        case .photos: "Photos"
        case .cameraRoll: "Camera Roll"
        case .music: "Music"
        }
    }
}

@_spi(ApplicationOwnership)
public struct OneDriveItem: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let name: String
    public let isFolder: Bool
    public let byteCount: Int64?
    public let modifiedAt: Date?
    public let containingPath: String?
    public var reportedChildCount: Int? { isFolder && !entry.isPending ? entry.childCount : nil }
    let folder: OneDriveFolderLocation?
    let searchParent: OneDriveFolderLocation?
    let connectionID: UUID
    let entry: OneDriveGraph.Item
    public var canDownload: Bool { searchParent == nil && entry.witness != nil }
    public var requiresDownloadStaging: Bool { searchParent == nil && entry.stagedWitness != nil }
    public var canReadText: Bool { searchParent == nil && entry.witness.map { $0.length <= OneDriveSession.maximumTextBytes } == true }
    public var canRestoreEarlierVersion: Bool {
        canRename && entry.witness.map { (0...OneDriveSession.maximumVersionRestoreBytes).contains($0.length) } == true
    }
    public var canPreviewImage: Bool {
        canDownload && CloudRasterSnapshot.supports(name, byteCount: byteCount) || previewsProviderThumbnail
    }
    public var previewsProviderThumbnail: Bool {
        requiresDownloadStaging && !entry.isPending && ArchiveImagePreview.supportsFilename(name)
    }
    public var canRename: Bool { searchParent == nil && entry.canRename }
    public var canDuplicate: Bool { searchParent == nil && entry.canDuplicateData }
    public var canCopyWithinOneDrive: Bool {
        searchParent == nil && (entry.canDuplicateData || entry.stagedCopyLength != nil)
    }
    public var canCopyToDropbox: Bool {
        searchParent == nil && entry.witness.map { $0.length <= DropboxUploadSelection.maximumBytes } == true
    }
    public var canCopyToNextcloud: Bool {
        canDuplicate && entry.witness.map { $0.length <= NextcloudUploadSource.maximumBytes } == true
    }
    public func matchesOriginalForComparison(_ original: Self) -> Bool {
        connectionID == original.connectionID && entry.id == original.entry.id
            && name.utf8.elementsEqual(original.name.utf8) && canReadText && original.canReadText
    }
    public func matchesRenamedItem(from original: OneDriveItem) -> Bool {
        guard connectionID == original.connectionID, canRename, original.canRename,
              let previous = original.entry.renameRevision else { return false }
        return entry.matchesRenamedRevision(previous)
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    init(_ item: OneDriveGraph.Item, in location: OneDriveFolderLocation, isSearchResult: Bool = false) {
        id = UUID()
        name = item.name
        isFolder = item.isFolder
        byteCount = item.isFolder ? nil : item.size
        modifiedAt = item.modifiedAt
        entry = item
        connectionID = location.connectionID
        searchParent = isSearchResult ? location : nil
        containingPath = isSearchResult ? (["OneDrive"] + location.segments.map(\.name)).joined(separator: " › ") : nil
        folder = item.isFolder && !isSearchResult ? .init(connectionID: location.connectionID,
            segments: location.segments + [.init(id: item.id, name: item.name)]) : nil
    }
}

@_spi(ApplicationOwnership)
public enum OneDriveDriveKind: String, Equatable, Sendable {
    case personal, business

    public var label: String {
        self == .business ? "OneDrive (Work / School)" : "OneDrive"
    }
}

@_spi(ApplicationOwnership)
public struct OneDrivePage: Identifiable, Sendable, CustomReflectable {
    public let id: UUID
    public let path: [OneDriveFolderLocation]
    public let items: [OneDriveItem]
    public let isIncomplete: Bool
    public let canCreateFolder: Bool
    public let reconnectIdentity: OneDriveReconnectIdentity
    public internal(set) var driveKind: OneDriveDriveKind = .personal
    public internal(set) var accountDisplayName: String? = nil
    public internal(set) var connectionNickname: String? = nil
    public internal(set) var storageAtSignIn: OneDriveStorageStatus? = nil
    public var folder: OneDriveFolderLocation { path[path.count - 1] }
    public var canOpenCurrentFolderInNewTab: Bool { folder.nameSearch == nil }
    public var canUploadFolder: Bool {
        canCreateFolder && !isIncomplete && OneDrivePublicationIntent.supportsFolderUpload(folder)
    }
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    public func canReceiveFileCopy(from source: Self) -> Bool {
        canCreateFolder && !isIncomplete && !source.isIncomplete
            && folder.nameSearch == nil && source.folder.nameSearch == nil
            && reconnectIdentity == source.reconnectIdentity && folder.connectionID != source.folder.connectionID
            && folder.segments.last?.id != source.folder.segments.last?.id
    }

    public func canReplaceTextDraft(_ original: OneDriveItem) -> Bool {
        guard canCreateFolder, !isIncomplete, folder.nameSearch == nil,
              let revision = original.entry.renameRevision, !revision.isFolder,
              let row = items.first(where: { $0.id == original.id }),
              row.canDownload, row.entry.renameRevision == revision, let length = row.entry.witness?.length
        else { return false }
        return (0...OneDriveSession.maximumTextBytes).contains(length)
    }

    public func draftReplacementCopyName(for original: OneDriveItem) -> String? {
        guard canReplaceTextDraft(original) else { return nil }
        let filename = original.name as NSString
        let suffix = filename.pathExtension.isEmpty ? "" : "." + filename.pathExtension
        let base = filename.deletingPathExtension + " Edited Copy"
        for (stem, extensionSuffix) in [(base, suffix), ("Edited Copy", ".txt")] {
            for number in 1...32 {
                let counter = number == 1 ? "" : " (\(number))"
                let name = stem + counter + extensionSuffix
                if OneDriveSession.acceptsName(name),
                   !items.contains(where: { OneDrivePublicationIntent.matches(name, $0.name) }) {
                    return name
                }
            }
        }
        return nil
    }

    public func canReceiveFileMove(_ item: OneDriveItem, from source: Self) -> Bool {
        canReceiveFileCopy(from: source) && source.canCreateFolder
            && OneDrivePublicationIntent.supportsMove(from: source.folder, to: folder)
            && source.items.contains { $0.id == item.id && !$0.isFolder && $0.canRename }
    }

    public func canReceiveFolderMove(_ item: OneDriveItem, from source: Self) -> Bool {
        guard canReceiveFileCopy(from: source), source.canCreateFolder,
              OneDrivePublicationIntent.supportsMove(from: source.folder, to: folder),
              let row = source.items.first(where: { $0.id == item.id }), row.entry.isEmptyMoveFolder,
              let child = source.folderTabSource(row)?.segments.last else { return false }
        return !folder.segments.contains { $0.id == child.id }
    }

    public func canDownloadFolder(_ item: OneDriveItem) -> Bool { folderDownloadSource(item) != nil }

    public func canDuplicateFolder(_ item: OneDriveItem) -> Bool { canUploadFolder && canDownloadFolder(item) }

    public func canCheckSharing(_ item: OneDriveItem) -> Bool { metadataSelection(item) != nil }
    public func canOpenInBrowser(_ item: OneDriveItem) -> Bool { metadataSelection(item) != nil }
    public func canCheckMediaDetails(_ item: OneDriveItem) -> Bool { metadataSelection(item)?.mediaKind != nil }
    public func canCompareChecksum(_ item: OneDriveItem) -> Bool { metadataSelection(item)?.witness != nil }

    func metadataSelection(_ item: OneDriveItem) -> OneDriveGraph.Item? {
        guard folder.nameSearch == nil, let displayed = items.first(where: { $0.id == item.id }),
              displayed.entry.metadataTag != nil, !displayed.entry.isPending else { return nil }
        return displayed.entry
    }

    public func canReceiveFolderCopy(_ item: OneDriveItem, from source: Self) -> Bool {
        guard canUploadFolder, canReceiveFileCopy(from: source),
              let selectedFolderID = source.folderDownloadSource(item)?.location.segments.last?.id else { return false }
        return !folder.segments.contains { $0.id == selectedFolderID }
    }

    public func canOpenFolderInNewTab(_ item: OneDriveItem) -> Bool { folderTabSource(item) != nil }

    public func canUploadIntoFolder(_ item: OneDriveItem) -> Bool { childUploadFolder(item) != nil }

    func childUploadFolder(_ item: OneDriveItem) -> (location: OneDriveFolderLocation, revision: OneDriveFolderRevision)? {
        guard canCreateFolder, !isIncomplete, let child = folderTabSource(item),
              OneDrivePublicationIntent.supports(child), let row = items.first(where: { $0.id == item.id }),
              !row.entry.isSharedOrPending, let revision = row.entry.folderRevision else { return nil }
        return (child, revision)
    }

    func newTabFolder(for item: OneDriveItem?) -> OneDriveFolderLocation? {
        if let item { return folderTabSource(item) }
        return canOpenCurrentFolderInNewTab ? folder : nil
    }

    func folderTabSource(_ item: OneDriveItem) -> OneDriveFolderLocation? {
        guard folder.nameSearch == nil, let child = items.first(where: { $0.id == item.id })?.folder,
              child.connectionID == folder.connectionID,
              child.segments.count == folder.segments.count + 1,
              child.segments.dropLast().elementsEqual(folder.segments) else { return nil }
        return child
    }

    func folderDownloadSource(_ item: OneDriveItem) -> OneDriveFolderDownloadSnapshot.Folder? {
        guard folder.nameSearch == nil, !isIncomplete,
              let row = items.first(where: { $0.id == item.id }), !row.entry.isSharedOrPending,
              let child = row.folder, let revision = row.entry.folderRevision, child.connectionID == folder.connectionID,
              child.segments.count == folder.segments.count + 1,
              child.segments.dropLast().elementsEqual(folder.segments),
              DownloadTreeManifest.localName(Data(row.name.utf8)) != nil else { return nil }
        return .init(location: child, revision: revision)
    }
}

@_spi(ApplicationOwnership)
public enum OneDrivePublicationStatus: String, Equatable, Sendable {
    case published, checkedOut = "checkout"
}

@_spi(ApplicationOwnership)
public struct OneDriveSharingSummary: Equatable, Sendable {
    public let count: Int
    public let canEdit: Int
    public let canRead: Int
    public let other: Int
    public let reportedInherited: Int
    public let reportedExpirations: Int
    public let firstReportedExpiration: Date?
    public let reportedPasswordProtection: Int
    public let hasMore: Bool
    public let publication: OneDrivePublicationStatus?
}

@_spi(ApplicationOwnership)
public struct OneDriveMediaDetails: Equatable, Sendable {
    public enum Kind: String, Sendable { case image, video, audio }
    public struct Dimensions: Equatable, Sendable {
        public let width: Int
        public let height: Int
    }
    public let kind: Kind
    public let dimensions: Dimensions?
    public let durationMilliseconds: Int?
    public let framesPerSecond: Double?
    public let captureDate: Date?
    public let artist: String?
    public let album: String?
}

@_spi(ApplicationOwnership)
public struct OneDriveFolderTab: Sendable, CustomReflectable {
    public let session: OneDriveSession
    public let page: OneDrivePage
    let origin: UUID
    let selection: UUID?
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    public func matches(_ item: OneDriveItem?, from displayed: OneDrivePage) -> Bool {
        guard origin == displayed.id, selection == item?.id, let folder = displayed.newTabFolder(for: item) else { return false }
        return page.reconnectIdentity == displayed.reconnectIdentity && page.folder.connectionID != folder.connectionID
            && page.folder.segments == folder.segments && page.folder.nameSearch == nil
    }
}

@_spi(ApplicationOwnership)
public struct OneDriveFolderDownload: Sendable, CustomReflectable {
    let pageID: UUID
    let itemID: UUID
    let snapshot: OneDriveFolderDownloadSnapshot

    public var name: String { snapshot.folders[0].location.name }
    public var fileCount: Int { snapshot.manifest.files }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// An unshared flat folder reviewed for an exact destination in the same drive.
@_spi(ApplicationOwnership)
public struct OneDriveFolderPaneCopy: Sendable, CustomReflectable {
    enum Purpose: Sendable { case betweenPanes, duplicate }
    let session: OneDriveSession
    let page: OneDrivePage
    let selected: OneDriveItem
    let original: OneDriveFolderDownload
    let files: [CloudUploadGroup.File<Int>]
    let destinationPage: UUID
    let purpose: Purpose

    public var name: String { original.name }
    public var fileNames: [String] { files.map(\.name) }
    public var byteCount: Int { Int(original.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    func recheck(_ member: Int? = nil, before deadline: ContinuousClock.Instant,
                             confirming current: @escaping @MainActor @Sendable () -> Bool) async throws -> Data? {
        try await session.checkedPaneFolderSource(original, in: page, member: member, before: deadline, confirming: current)
    }
}

struct OneDriveFolderRevision: Equatable, Sendable {
    let itemTag: String
    let contentTag: String

    init?(itemTag: String?, contentTag: String?) {
        guard let itemTag, let contentTag, OneDriveContentWitness.validTag(itemTag), OneDriveContentWitness.validTag(contentTag)
        else { return nil }
        self.itemTag = itemTag
        self.contentTag = contentTag
    }
}

struct OneDriveFolderDownloadSnapshot: Sendable {
    struct Folder: Equatable, Sendable {
        let location: OneDriveFolderLocation
        let revision: OneDriveFolderRevision
    }

    struct File: Sendable {
        let entry: OneDriveGraph.Item
        let parent: Folder

        func matches(_ other: Self) -> Bool { parent == other.parent && entry.matchesVersion(other.entry) }
    }

    let manifest: DownloadTreeManifest
    let folders: [Folder]
    let files: [File]

    func matches(_ other: Self) -> Bool {
        manifest == other.manifest && folders == other.folders && files.count == other.files.count
            && zip(files, other.files).allSatisfy { $0.matches($1) }
    }
}

@_spi(ApplicationOwnership)
public struct OneDriveReconnectIdentity: Equatable, Sendable, CustomReflectable {
    let account: Data
    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }
}

/// A file offered by a separate browser of the same Personal drive.
@_spi(ApplicationOwnership)
public struct OneDrivePaneCopySource: Sendable, CustomReflectable {
    struct Earlier: Sendable {
        let version: OneDrivePriorVersion
        let head: OneDriveVersionMetadata
        let receivingPage: UUID
    }

    let session: OneDriveSession
    let page: OneDrivePage
    let item: OneDriveItem
    let earlier: Earlier?

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// One exact displayed file, read for a new Dropbox copy.
@_spi(ApplicationOwnership)
public struct OneDriveDropboxSource: Sendable, CustomReflectable {
    let session: OneDriveSession
    let page: OneDrivePage
    let item: OneDriveItem

    public var customMirror: Mirror { Mirror(self, children: [:], displayStyle: .struct) }

    func read() async throws -> Data {
        try await session.readCopySource(item, in: page, maximum: DropboxUploadSelection.maximumBytes, requiringUnshared: false)
    }
    func revalidate() async throws { try await session.revalidateCopySource(item, in: page, requiringUnshared: false) }
}

/// One exact checked OneDrive file that can leave its unshared folder as data.
@_spi(ApplicationOwnership)
public struct OneDriveNextcloudSource: Sendable, CustomReflectable {
    let session: OneDriveSession
    let page: OneDrivePage
    let item: OneDriveItem

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }

    func read() async throws -> Data {
        try await session.readCopySource(item, in: page, maximum: NextcloudUploadSource.maximumBytes, requiringUnshared: true)
    }
    func revalidate() async throws { try await session.revalidateCopySource(item, in: page, requiringUnshared: true) }
}

/// An exact OneDrive source reviewed for one writable My Drive page.
@_spi(ApplicationOwnership)
public struct OneDriveGoogleDriveCopy: Sendable, CustomReflectable {
    struct Subfolder: Sendable {
        let name: String
        let files: [CloudUploadGroup.File<Int>]
    }

    let destinationPage: UUID
    let destinationItem: String?
    public let name: String
    public let isFolder: Bool
    let files: [CloudUploadGroup.File<Int>]
    let subfolders: [Subfolder]
    let check: @Sendable (Int?, ContinuousClock.Instant, @escaping @MainActor @Sendable () -> Bool) async throws -> Data?

    public var containsSubfolders: Bool { !subfolders.isEmpty }
    var rootFiles: [CloudUploadGroup.File<Int>] {
        let nested = Set(subfolders.flatMap(\.files).map(\.source))
        return files.filter { !nested.contains($0.source) }
    }
    public var itemNames: [String] {
        rootFiles.map(\.name) + subfolders.flatMap { folder in
            [folder.name + "/"] + folder.files.map { folder.name + "/" + $0.name }
        }
    }
    public var byteCount: Int { files.reduce(0) { $0 + $1.bytes } }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct OneDriveStorageStatus: Sendable, Equatable {
    public enum State: String, Sendable { case normal, nearing, critical, exceeded }

    public let used: Int64?
    public let remaining: Int64?
    public let total: Int64?
    public let recycleBinBytes: Int64?
    public let state: State?
}

/// Session-bounded metadata browsing for a positively identified personal drive.
