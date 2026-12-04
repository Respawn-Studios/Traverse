import CryptoKit
@_spi(ApplicationOwnership) @_spi(Qualification) import LocalStorage
@_spi(ApplicationOwnership) @_spi(ArchiveProduction) import ArchiveStorage
@_spi(ApplicationOwnership) import ExplorerCore
@_spi(ArchiveProduction) import FileOperations
import Foundation

/// Metadata for the selected Shared Drive. A checked file can request a
/// fresh Restore review. The report cannot access file contents or send a write.
public struct GoogleDriveSharedTrashReport: Sendable, CustomReflectable {
    struct RestoreWitness: Sendable {
        let file: GoogleDriveStoredFileRevision
        let drive: String
        let parent: String
        let page: UUID
        let session: UUID
    }

    public struct Item: Sendable {
        public let name: String
        public let isFolder: Bool
        public let byteCount: Int64?
        public let trashedAt: Date?
        public let explicitlyTrashed: Bool?
        let restore: RestoreWitness?
        public var canRestore: Bool { restore != nil }
    }

    public let driveName: String
    /// Nil when displaying all Trash reported for the drive at its root.
    public let folderName: String?
    public let items: [Item]
    public let isIncomplete: Bool
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveSelectedItem: Identifiable, Sendable {
    public enum TextRepresentation: Equatable, Sendable {
        case originalText, googleDocsMarkdown, googleSheetsCSV, googleSlidesText

        var exportMIME: String? {
            switch self {
            case .originalText: nil
            case .googleDocsMarkdown: "text/markdown"
            case .googleSheetsCSV: "text/csv"
            case .googleSlidesText: "text/plain"
            }
        }

        public var exportFilenameExtension: String? {
            switch self {
            case .originalText: nil
            case .googleDocsMarkdown: "md"
            case .googleSheetsCSV: "csv"
            case .googleSlidesText: "txt"
            }
        }
    }
    public enum WorkspaceKind: Equatable, Sendable { case document, spreadsheet, presentation, drawing, form, shortcut }
    public let id: String
    public let name: String
    public let byteCount: Int?
    public let textRepresentation: TextRepresentation?
    public let canPreviewImage: Bool
    public let isFolder: Bool
    let downloadableRevision: DriveDownloadRevision?
    let workspaceExportRevision: WorkspaceExportRevision?
    public internal(set) var modifiedAt: Date?
    public internal(set) var lastViewedAt: Date? = nil
    public internal(set) var sharedWithMeAt: Date? = nil
    public internal(set) var workspaceKind: WorkspaceKind?
    public internal(set) var canDuplicateFile = false
    public internal(set) var canDuplicateWithinSharedDrive = false
    public internal(set) var canCopyWithinSharedDrive = false
    public internal(set) var starred: Bool?
    public internal(set) var canBrowseVersions = false
    public internal(set) var driveQuotaBytes: UInt64? = nil
    public internal(set) var hasReadOnlyContent = false
    public internal(set) var folderColor: GoogleDriveFolderColor?
    var folderColorRevision: GoogleDriveFolderColorRevision?
    var renameWitness: GoogleDriveItemRevision?
    var trashWitness: GoogleDriveTrashWitness?
    var moveWitness: GoogleDriveItemRevision?
    var shortcutTarget: DriveShortcutTarget?
    var sharingVersion: String?
    public internal(set) var canRestoreFromTrash = false
    var canEnterSharedDriveFolder = false
    var folderDownloadVersion: String?
    var offersPrivateFolderCopy = false
    var offersPrivateFileCopy = false
    var offersPrivateWorkspacePaneCopy = false
    var snapshotOnly = false
    public var canViewText: Bool { textRepresentation != nil }
    public var canCompareStoredText: Bool { textRepresentation == .originalText && downloadableRevision != nil }
    public var canEditLocalCopy: Bool {
        guard !snapshotOnly else { return false }
        return switch textRepresentation {
        case .originalText, .googleDocsMarkdown, .googleSheetsCSV: true
        case .googleSlidesText, nil: false
        }
    }
    public var canDownloadFile: Bool { downloadableRevision != nil }
    public var canPreviewWorkspacePDF: Bool { workspaceExportRevision != nil }
    public var officeExport: GoogleDriveWorkspaceExport? {
        guard workspaceExportRevision != nil else { return nil }
        return switch workspaceKind {
        case .document: .word
        case .spreadsheet: .excel
        case .presentation: .powerPoint
        default: nil
        }
    }
    public var canRename: Bool { renameWitness != nil }
    public var canMoveToDriveTrash: Bool { trashWitness != nil }
    public var canMoveInMyDrive: Bool { moveWitness != nil }
    public var canFollowFolderShortcut: Bool { shortcutTarget?.isFolder == true }
    public var canShowFileShortcutTarget: Bool { shortcutTarget?.isFolder == false }
}

/// Checked metadata for one selected Drive row. It has no file body or write plan.
@_spi(ApplicationOwnership)
public struct GoogleDriveItemProperties: Sendable {
    public struct Media: Sendable {
        public struct Dimensions: Sendable {
            public let width: Int
            public let height: Int
        }
        public let dimensions: Dimensions?
        public let clockwiseQuarterTurns: Int?
        public let cameraMake: String?
        public let cameraModel: String?
        public let durationMilliseconds: Int64?

        static let fields = "imageMediaMetadata(width,height,rotation,cameraMake,cameraModel),videoMediaMetadata(width,height,durationMillis)"

        struct Observation: Decodable, Sendable {
            let width: Int?
            let height: Int?
            let rotation: Int?
            let cameraMake: String?
            let cameraModel: String?
            let duration: Int64?

            private enum Field: String, CodingKey { case width, height, rotation, cameraMake, cameraModel, durationMillis }

            init(from decoder: any Decoder) {
                let values = try? decoder.container(keyedBy: Field.self)
                width = try? values?.decode(Int.self, forKey: .width)
                height = try? values?.decode(Int.self, forKey: .height)
                rotation = try? values?.decode(Int.self, forKey: .rotation)
                cameraMake = try? values?.decode(String.self, forKey: .cameraMake)
                cameraModel = try? values?.decode(String.self, forKey: .cameraModel)
                duration = (try? values?.decode(String.self, forKey: .durationMillis)).flatMap(Int64.init)
            }

            func report(isVideo: Bool) -> Media? {
                let dimensions: Dimensions? = if let width, let height,
                    (1...1_000_000).contains(width), (1...1_000_000).contains(height) { .init(width: width, height: height) }
                    else { nil }
                let turns = isVideo ? nil : rotation.flatMap { (1...3).contains($0) ? $0 : nil }
                let make = isVideo ? nil : Self.label(cameraMake)
                let model = isVideo ? nil : Self.label(cameraModel)
                let duration = isVideo ? self.duration.flatMap { (1...2_678_400_000).contains($0) ? $0 : nil } : nil
                guard dimensions != nil || turns != nil || make != nil || model != nil || duration != nil else { return nil }
                return .init(dimensions: dimensions, clockwiseQuarterTurns: turns, cameraMake: make,
                    cameraModel: model, durationMilliseconds: duration)
            }

            private static func label(_ raw: String?) -> String? {
                guard let text = raw?.trimmingCharacters(in: .whitespaces), (1...128).contains(text.utf8.count),
                      !text.unicodeScalars.contains(where: {
                          switch $0.properties.generalCategory {
                          case .control, .format, .lineSeparator, .paragraphSeparator: true
                          default: false
                          }
                      }) else { return nil }
                return text
            }
        }
    }

    public let item: GoogleDriveSelectedItem
    public let containingFolder: [String]
    public let mediaType: String?
    public let reportedSHA256: String?
    public let createdAt: Date?
    public let ownedByAccount: Bool?
    public let canDownload: Bool?
    public let canAddChildren: Bool?
    var accountCollection: GoogleDriveAccountCollection? = nil
    public var isAccountCollection: Bool { accountCollection != nil }
    public var isSharedWithMe: Bool { accountCollection == .sharedWithMe }
    public internal(set) var sharedDriveName: String?
    public internal(set) var media: Media?
}

struct DriveDownloadRevision: Equatable, Sendable {
    let name: String, mimeType: String, version: String, sha256: String
    let byteCount: Int

    var digest: Data? {
        let bytes = Array(sha256.utf8)
        guard bytes.count == 64 else { return nil }
        var result = Data(capacity: 32)
        for index in stride(from: 0, to: bytes.count, by: 2) {
            guard let byte = UInt8(String(decoding: bytes[index..<(index + 2)], as: UTF8.self), radix: 16) else { return nil }
            result.append(byte)
        }
        return result
    }
}

struct WorkspaceExportRevision: Equatable, Sendable {
    let name: String, mimeType: String, version: String
}

struct DriveShortcutTarget: Equatable, Sendable {
    let targetID: String
    let version: String
    let mimeType: String
    var isFolder: Bool { mimeType == "application/vnd.google-apps.folder" }
}

enum GoogleDriveAccountCollection: Sendable {
    case sharedWithMe, starred, recent, trash

    var title: String {
        switch self {
        case .sharedWithMe: "Shared with Me"
        case .starred: "Starred"
        case .recent: "Recently Viewed"
        case .trash: "Drive Trash"
        }
    }

    var predicate: String {
        switch self {
        case .sharedWithMe: "sharedWithMe = true and trashed = false"
        case .starred: "starred = true and trashed = false"
        case .recent: "trashed = false and mimeType != 'application/vnd.google-apps.folder' and viewedByMeTime > '1970-01-01T00:00:00Z'"
        case .trash: "'me' in owners and trashed = true"
        }
    }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveReconnectIdentity: Equatable, Sendable, CustomReflectable {
    let binding: Data
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveFolderPage: Identifiable, Sendable {
    public enum Destination: Sendable {
        case parent, child(String), currentPage, firstPage, previousPage, nextPage, namePrefix(String), clearNameSearch, starredOnly(Bool)
    }
    public let id: UUID
    public let path: [String]
    public let items: [GoogleDriveSelectedItem]
    public let number: Int
    public let canGoUp: Bool
    public let canOpenChild: Bool
    public let canAddChildren: Bool
    public var canCreateFolder: Bool { canAddChildren || canCreateSharedDriveFolder }
    public var canCreateTextFile: Bool { canAddChildren || canUploadFileToSharedDrive }
    var canAddInUnfilteredMyDriveFolder: Bool {
        showsAccountDrive && !isAccountCollection && !isSharedDriveBrowser && canAddChildren && canOpenChild
            && namePrefix == nil && !starredOnly && !isIncomplete
    }
    public var canReceiveConnectedCopy: Bool { canAddInUnfilteredMyDriveFolder }
    public func canReadSharing(of item: GoogleDriveSelectedItem) -> Bool {
        showsAccountDrive && !isAccountCollection && namePrefix == nil && !starredOnly
            && !browserPath.isEmpty && (!isSharedDriveBrowser || canGoUp)
            && items.first(where: { $0.id == item.id })?.sharingVersion != nil
    }
    public func canReadComments(on item: GoogleDriveSelectedItem) -> Bool {
        guard canReadSharing(of: item), let selected = items.first(where: { $0.id == item.id }),
              !selected.isFolder else { return false }
        return selected.workspaceKind == .document || selected.workspaceKind == .spreadsheet || selected.workspaceKind == .presentation
    }
    func canReceiveConnectedFolderCopy(withSubfolders: Bool) -> Bool {
        canReceiveConnectedCopy && !browserPath.isEmpty
            && browserPath.count + (withSubfolders ? 2 : 1) <= GoogleDriveSession.maximumFolderDepth
    }
    public internal(set) var canUploadFileToSharedDrive = false
    public let canGoToPreviousPage: Bool
    public let hasNextPage: Bool
    public let isIncomplete: Bool
    public internal(set) var namePrefix: String? = nil
    public internal(set) var starredOnly = false
    public internal(set) var browserPath: [GoogleDriveFolderLocation] = []
    public internal(set) var showsAccountDrive = false
    public internal(set) var reconnectIdentity: GoogleDriveReconnectIdentity?
    public internal(set) var isSharedDriveBrowser = false
    var sharedDriveID: String?
    var accountCollection: GoogleDriveAccountCollection? = nil
    public var isAccountCollection: Bool { accountCollection != nil }
    public var isReadOnlyCollection: Bool { isAccountCollection && !isTrash }
    public var isSharedWithMe: Bool { accountCollection == .sharedWithMe }
    public var isStarredCollection: Bool { accountCollection == .starred }
    public var isRecentCollection: Bool { accountCollection == .recent }
    public var isTrash: Bool { accountCollection == .trash }
    var canCreateSharedDriveFolder = false
    public internal(set) var accountDisplayName: String?
    public internal(set) var accountNickname: String?
    public internal(set) var accountStorage: GoogleDriveStorageSummary?

    public var canCheckAccountStorage: Bool {
        showsAccountDrive && !isAccountCollection && !isSharedDriveBrowser && namePrefix == nil && !starredOnly
    }

    public var canOpenCurrentFolderInNewTab: Bool {
        canCheckAccountStorage && browserPath.last != nil
    }

    public func allowsOpeningFolder(_ item: GoogleDriveSelectedItem) -> Bool {
        canOpenChild && item.isFolder && (!isSharedDriveBrowser || item.canEnterSharedDriveFolder)
    }

    public func allowsLocalDropIntoFolder(_ item: GoogleDriveSelectedItem) -> Bool {
        canAddInUnfilteredMyDriveFolder && allowsOpeningFolder(item) && items.contains { $0.id == item.id && $0.isFolder }
    }

    public func allowsConnectedDropIntoFolder(_ item: GoogleDriveSelectedItem) -> Bool {
        allowsLocalDropIntoFolder(item) && items.contains { $0.id == item.id && $0.folderDownloadVersion != nil }
    }

    public func allowsReceivingSharedDriveCopy(from source: Self) -> Bool {
        guard let sharedDriveID, source.sharedDriveID == sharedDriveID,
              let account = reconnectIdentity, source.reconnectIdentity == account,
              let targetLocation = browserPath.last, let sourceLocation = source.browserPath.last else { return false }
        return canUploadFileToSharedDrive && targetLocation.browserID != sourceLocation.browserID
            && source.namePrefix == nil && !source.starredOnly
    }

    public func allowsFolderDownload(_ item: GoogleDriveSelectedItem) -> Bool {
        showsAccountDrive && !isAccountCollection && !isIncomplete && namePrefix == nil && !starredOnly
            && allowsOpeningFolder(item) && item.folderDownloadVersion != nil
            && DownloadTreeManifest.localName(Data(item.name.utf8)) != nil
    }

    public func allowsFolderCopyToNextcloud(_ item: GoogleDriveSelectedItem) -> Bool {
        !isSharedDriveBrowser && allowsFolderDownload(item) && item.offersPrivateFolderCopy
    }

    public func allowsCopyToOneDrive(_ item: GoogleDriveSelectedItem) -> Bool {
        if item.isFolder { return allowsFolderCopyToNextcloud(item) }
        return allowsPrivateFileCopy(item, sizes: 1...OneDriveUploadSelection.maximumBytes)
    }

    public func allowsCopyToDropbox(_ item: GoogleDriveSelectedItem) -> Bool {
        allowsPrivateFileCopy(item, sizes: 0...DropboxUploadSelection.maximumBytes)
    }

    public func allowsCopyToNextcloud(_ item: GoogleDriveSelectedItem) -> Bool {
        allowsPrivateFileCopy(item, sizes: 1...NextcloudUploadSource.maximumBytes)
    }

    public func allowsWorkspaceOfficePaneCopy(_ item: GoogleDriveSelectedItem) -> Bool {
        showsAccountDrive && !isAccountCollection && !isSharedDriveBrowser && !isIncomplete
            && namePrefix == nil && !starredOnly && item.offersPrivateWorkspacePaneCopy && item.officeExport != nil
    }

    func allowsPrivateFileCopy(_ item: GoogleDriveSelectedItem, sizes: ClosedRange<Int>) -> Bool {
        showsAccountDrive && !isAccountCollection && !isSharedDriveBrowser && !isIncomplete
            && namePrefix == nil && !starredOnly && !item.isFolder && item.offersPrivateFileCopy
            && item.downloadableRevision.map { sizes.contains($0.byteCount) } == true
    }

    public func allowsFolderDuplicate(_ item: GoogleDriveSelectedItem) -> Bool {
        canAddInUnfilteredMyDriveFolder && allowsFolderCopyToNextcloud(item)
    }

    public func allowsReceivingMyDriveFolderCopy(_ item: GoogleDriveSelectedItem, from source: Self) -> Bool {
        guard canAddInUnfilteredMyDriveFolder, source.allowsFolderCopyToNextcloud(item),
              let account = reconnectIdentity, source.reconnectIdentity == account,
              let from = source.browserPath.last, let to = browserPath.last else { return false }
        return from.browserID != to.browserID
    }

    public func allowsReceivingFolderCopyAcrossAccounts(_ item: GoogleDriveSelectedItem, from source: Self) -> Bool {
        guard canReceiveConnectedFolderCopy(withSubfolders: false), source.allowsFolderCopyToNextcloud(item),
              let account = reconnectIdentity, let sourceAccount = source.reconnectIdentity else { return false }
        return account != sourceAccount
    }

    public func allowsChangingStar(_ item: GoogleDriveSelectedItem) -> Bool {
        if isAccountCollection { return isStarredCollection && item.starred == true }
        return !isSharedDriveBrowser && item.starred != nil
    }

    public func allowsChangingFolderColor(_ item: GoogleDriveSelectedItem) -> Bool {
        canCheckAccountStorage && !isIncomplete && item.isFolder && item.folderColorRevision != nil
            && items.contains { $0.id == item.id && $0.folderColorRevision == item.folderColorRevision }
    }

    public func allowsShowingInMyDrive(_ item: GoogleDriveSelectedItem) -> Bool {
        (isStarredCollection || isRecentCollection) && GoogleDriveSession.validNamePrefix(item.name)
    }

    #if DEBUG
    @_spi(Qualification)
    public static func generatedForPresentation() -> Self {
        .init(id: UUID(), path: ["Generated folder", "Generated child with a longer name"],
            items: [
                .init(id: "generated_folder", name: "Attachments", byteCount: nil, textRepresentation: nil,
                      canPreviewImage: false, isFolder: true, downloadableRevision: nil, workspaceExportRevision: nil),
                .init(id: "generated_doc", name: "Notes", byteCount: nil, textRepresentation: .googleDocsMarkdown,
                      canPreviewImage: false, isFolder: false, downloadableRevision: nil, workspaceExportRevision:
                        .init(name: "Notes", mimeType: "application/vnd.google-apps.document", version: "1"), workspaceKind: .document),
                .init(id: "generated_image", name: "Sample.png", byteCount: 128, textRepresentation: nil,
                      canPreviewImage: true, isFolder: false, downloadableRevision: .init(name: "Sample.png",
                        mimeType: "image/png", version: "1", sha256: String(repeating: "0", count: 64), byteCount: 128), workspaceExportRevision: nil),
                .init(id: "generated_sheet", name: "Quarterly totals", byteCount: nil, textRepresentation: .googleSheetsCSV,
                      canPreviewImage: false, isFolder: false, downloadableRevision: nil, workspaceExportRevision:
                        .init(name: "Quarterly totals", mimeType: "application/vnd.google-apps.spreadsheet", version: "1"), workspaceKind: .spreadsheet),
            ], number: 2, canGoUp: true, canOpenChild: true, canAddChildren: true, canGoToPreviousPage: true,
            hasNextPage: true, isIncomplete: true)
    }
    #endif
}

@_spi(ApplicationOwnership)
public struct GoogleDriveStorageSummary: Equatable, Sendable {
    public let usedBytes: UInt64
    public let limitBytes: UInt64?
    public let driveBytes: UInt64?
    public let trashedBytes: UInt64?
}

@_spi(ApplicationOwnership)
public struct GoogleDriveFolderNameMatch: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let isFolder: Bool
    public var containingFolder: [String] { trail.map(\.name) }

    struct Segment: Equatable, Sendable { let id: String, name: String }
    let page: UUID
    let connection: UUID
    let trail: [Segment]
    let prefix: String
}

@_spi(ApplicationOwnership)
public struct GoogleDriveFolderNameReport: Sendable {
    public let matches: [GoogleDriveFolderNameMatch]
    public let foldersChecked: Int
    public let isIncomplete: Bool
}

/// A metadata-only observation of one complete, bounded folder in the displayed Drive tree.
@_spi(ApplicationOwnership)
public struct GoogleDriveFolderDownload: Sendable, CustomReflectable {
    let pageID: UUID
    let generation: UUID
    let itemID: String
    let snapshot: GoogleDriveFolderTreeSnapshot
    public var name: String { snapshot.root.name }
    public var fileCount: Int { snapshot.manifest.files }
    public var folderCount: Int { snapshot.manifest.folders }
    public var logicalBytes: Int64 { Int64(snapshot.manifest.logicalBytes) }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveFolderCopyReview: Sendable, CustomReflectable {
    let original: GoogleDriveFolderDownload
    let destinationPage: UUID
    public let requiresDifferentName: Bool
    public var name: String { original.name }
    public var fileCount: Int { original.fileCount }
    public var logicalBytes: Int64 { original.logicalBytes }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// A checked My Drive file bound to one OneDrive destination page.
@_spi(ApplicationOwnership)
public struct GoogleDriveOneDriveFileCopy: Sendable, CustomReflectable {
    let destinationPage: UUID
    let destinationItem: UUID?
    public let name: String
    let check: @Sendable (Bool, @escaping @MainActor @Sendable () -> Bool) async throws -> Data?
    var workspaceFormat: GoogleDriveWorkspaceExport? = nil

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public struct GoogleDriveDropboxFileCopy: Sendable, CustomReflectable {
    let destinationPage: UUID
    public let name: String
    let check: @Sendable (Bool, @escaping @MainActor @Sendable () -> Bool) async throws -> Data?
    var workspaceFormat: GoogleDriveWorkspaceExport? = nil

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// A checked My Drive file or Office export bound to one Nextcloud destination page.
@_spi(ApplicationOwnership)
public struct GoogleDriveNextcloudFileCopy: Sendable, CustomReflectable {
    let destinationPage: UUID
    public let name: String
    let check: @Sendable (Bool, @escaping @MainActor @Sendable () -> Bool) async throws -> Data?
    let workspaceFormat: GoogleDriveWorkspaceExport?

    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

/// A metadata-only inventory of an eligible private My Drive folder.
@_spi(ApplicationOwnership)
public struct GoogleDriveOneDriveFolderCopy: Sendable, CustomReflectable {
    static let maximumChildFolders = 4

    struct Directory: Sendable {
        let name: String?
        let files: [CloudUploadGroup.File<Int>]
    }

    let destinationPage: UUID
    public let name: String
    let directories: [Directory]
    let check: @Sendable (Int?, ContinuousClock.Instant, @escaping @MainActor @Sendable () -> Bool) async throws -> Data?

    public var containsSubfolders: Bool { directories.count > 1 }
    public var itemNames: [String] {
        directories.flatMap { directory in
            guard let name = directory.name else { return directory.files.map(\.name) }
            return [name + "/"] + directory.files.map { name + "/" + $0.name }
        }
    }
    var itemCount: Int { directories.reduce(directories.count - 1) { $0 + $1.files.count } }
    public var byteCount: Int { directories.flatMap(\.files).reduce(0) { $0 + $1.bytes } }
    public var customMirror: Mirror { Mirror(self, children: [], displayStyle: .struct) }
}

@_spi(ApplicationOwnership)
public enum GoogleDriveConnectedCopyOutcome: Sendable {
    case file(GoogleDriveCopyOutcome)
    case folder(GoogleDriveFolderUploadOutcome)
}

struct GoogleDriveFolderTreeSnapshot: Equatable, Sendable {
    struct Folder: Equatable, Sendable {
        let trail: [GoogleDriveFolderNameMatch.Segment]
        let version: String
        var id: String { trail.last!.id }
        var name: String { trail.last!.name }
    }
    struct File: Equatable, Sendable {
        let id: String
        let parent: Folder
        let revision: DriveDownloadRevision
    }
    let manifest: DownloadTreeManifest
    let root: Folder
    let folders: [Folder]
    let files: [File]
}

@_spi(ApplicationOwnership)
public struct GoogleDriveTextSnapshot: Sendable {
    public let item: GoogleDriveSelectedItem
    public let contents: TextDocumentValue
    public internal(set) var sharedDriveName: String?
}

@_spi(ApplicationOwnership)
public struct GoogleDriveImageSnapshot: Sendable {
    public let item: GoogleDriveSelectedItem
    public let preview: ArchiveImagePreview
    public let pdf: RasterPDFSnapshot?
    let workspacePDFBytes: Data?
}

@_spi(ApplicationOwnership)
public struct GoogleDrivePublicationFolder: Sendable {
    public let location: GoogleDriveFolderLocation
    let trail: [GoogleDriveSession.FolderComponent]
    let accountBinding: Data
    let session: UUID
}

@_spi(ApplicationOwnership)
public struct GoogleDriveCopyDestination: Sendable {
    public let name: String
    let fileID: String
    let version: String
    let accountBinding: Data
    let session: UUID
    let allowsPublication: Bool
    var boundFolder: GoogleDrivePublicationFolder? = nil
    var uploadedFolder: GoogleDriveUploadedFolder? = nil
    public var folderPath: [String] { boundFolder?.trail.map(\.name) ?? [name] }
}

/// Internal authority for files in a folder created by this exact upload.
/// Neither a folder name nor a caller-supplied Drive ID can mint this value.
struct GoogleDriveUploadedFolder: Sendable {
    let publications: [GoogleDriveCopyIntent]
    let parent: GoogleDrivePublicationFolder
}

@_spi(ApplicationOwnership)
public enum GoogleDriveCopyOutcome: Sendable {
    case created(id: String, name: String, privateRecordPending: Bool)
    case needsReview(GoogleDriveCopyReview)
    case notCreatedWithPendingRecord(GoogleDriveCopyReview)
}

@_spi(ApplicationOwnership)
public enum GoogleDriveStarOutcome: Equatable, Sendable {
    case confirmed, needsRefresh
}

@_spi(ApplicationOwnership)
public struct GoogleDocsEditCapture: Sendable {
    let revision: GoogleDocsTextRevision
    let session: UUID
    let accountBinding: Data
    let page: GoogleDriveFolderPage?

    public var title: String { revision.title }
    public var text: String { revision.text }
    public var paragraphTexts: [String] { revision.paragraphTexts }
    public var canInsertText: Bool { revision.canInsertText }
    public var canReplaceParagraph: Bool { revision.canReplaceParagraph(at: 0) }
    public var canClearParagraph: Bool { revision.canClearParagraph(at: 0) }
    public func canReplaceParagraph(at index: Int) -> Bool { revision.canReplaceParagraph(at: index) }
    public func canClearParagraph(at index: Int) -> Bool { revision.canClearParagraph(at: index) }
}

@_spi(ApplicationOwnership)
public struct GoogleDocsPreparedEdit: Sendable {
    let capture: GoogleDocsEditCapture
    let edit: GoogleDocsTextRevision.Edit
    let id: UUID
}

@_spi(ApplicationOwnership)
public enum GoogleDocsEditOutcome: Equatable, Sendable {
    case verified(privateReviewPending: Bool)
    case rejected(privateReviewPending: Bool)
    case acceptedNeedsReview
    case unconfirmed
}

@_spi(ApplicationOwnership)
public struct GoogleDocsEditDismissal: Equatable, Sendable {
    let record: GoogleDocsEditRecord
    let recordIdentity: EntrySnapshot
    let session: UUID
    let pageID: UUID?
    let revision: String
    let digest: Data
}

@_spi(ApplicationOwnership)
public enum GoogleDocsColdReview: Equatable, Sendable {
    case noRecordedEdit
    case editInProgress
    case verified(privateReviewPending: Bool)
    case expectedEditPresentUnconfirmed
    case priorRevisionStillVisible
    case needsReview
    case dismissalAvailable(GoogleDocsEditDismissal)
}

